# CLAUDE.md

Guidance for coding agents working in this repository. For what the tool does, see [README.md](README.md); for how and why it is built this way, see [ARCHITECTURE.md](ARCHITECTURE.md). Read the architecture document before changing retrieval, the store or the prompt.

## Project in one paragraph

`fm-rag` is a Swift command-line tool, a small SwiftUI app for macOS 27+ and an iPhone app for iOS 27+ that answer questions about a folder of documents with cited sources. It indexes passages into a per-folder SQLite store with an FTS5 full-text index, finds and ranks the passages with FTS5's BM25, and asks Apple's Foundation Models (on-device by default, Private Cloud Compute with `--model private-cloud`). It uses only Apple system frameworks plus swift-argument-parser (CLI only).

## Build and test

```sh
swift build
swift test
swift build --product fm-rag   # CLI only; works with the Command Line Tools alone
swift run FMRagApp             # start the app
swift build -c release         # binary at .build/release/fm-rag

# iPhone app (needs Xcode with the iOS platform); not built by `swift build`
xcodebuild -project AppStore/FMRagMac.xcodeproj -scheme FMRagPhone \
    -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

- The app (SwiftUI macros) and the tests (Swift Testing macros) need Xcode's toolchain. With only the Command Line Tools selected, prefix commands with `DEVELOPER_DIR=<path to Xcode.app>/Contents/Developer`; Xcode may be installed under a versioned name such as `Xcode-27-2.app`.
- Requires macOS 27+, Apple silicon, Swift 6.2+. Answering questions also needs Apple Intelligence turned on; `--index-only` does not.
- Run `swift build` (all targets) and `swift test` before declaring a change done, and the iPhone build when `FMRagCore`, `Sources/FMRagApp/Shared` or `Sources/FMRagPhone` changed. The build should stay free of warnings.
- Quick manual check: `swift run fm-rag <folder> -v -q "<question>"`. Add `--index-only` to exercise indexing without the model.

## Layout

Three package targets: `FMRagCore` (library), `FMRagCLI` (executable product `fm-rag`), `FMRagApp` (executable product `FMRagApp`). The iPhone app, `FMRagPhone`, is a target of the Xcode project in `AppStore/` only.

```
Sources/FMRagCore/           the whole pipeline; no UI, no command line, no printing of answers
  indexing/                  FileWalker → Extractor → Chunker, orchestrated by Indexer;
                             OfficeText, HTMLText: Word, OpenDocument and HTML on iOS
  model/                     Store (SQLite: files, passages, FTS5 full-text search)
  ask/                       Retriever (keywords, store search), Answerer (Foundation Models)
  util/                      SQLiteDatabase (thin libsqlite3 wrapper), Console (stderr log, FMRagError),
                             ZipArchive (reads .docx and .odt for OfficeText)
Sources/FMRagCLI/FMRag.swift @main AsyncParsableCommand: options, validate(), run(), printing
Sources/FMRagApp/            @main SwiftUI App and ContentView for the Mac
  Shared/                    compiled into both apps: AppModel (state + pipeline calls), LastFolder,
                             AnswerText, Components; keep AppKit and UIKit out of it
Sources/FMRagPhone/          @main SwiftUI App, PhoneView and app icon for the iPhone
AppStore/project.yml         XcodeGen spec for FMRagMac and FMRagPhone; after changing it, or adding
                             or removing a file in either app, run `xcodegen generate` and commit the project
Support/Info.plist           embedded into both executables so they have a bundle ID
Support/fm-rag.entitlements  Private Cloud Compute entitlement
Support/AppIcon.icns         app icon, built from img/app-icon.svg by scripts/make-icon.sh
Tests/FMRagCoreTests/        Swift Testing (`import Testing`, `@Suite`, `@Test`), `@testable import FMRagCore`
examples/handbook/           HR policies of a fictional company, used for the README demo (img/demo.gif)
ARCHITECTURE.md              how and why fm-rag is built this way
paper/                       LaTeX architecture paper + PDF
img/                         SVG banner and diagrams
.github/workflows/ci.yml     CI: swift build, swift test and the iPhone build on the xcode-27 runner (macOS 27)
.github/workflows/release.yml on any tag push: test, run scripts/package-release.sh, publish a GitHub release
scripts/package-release.sh   builds dist/: fm-rag tarball and FMRagApp.app zip (tool inside), ad-hoc signed
```

## Rules

**Keep the design decisions.** These were tried and decided; don't reverse them without being asked:

- Retrieval is a fixed pipeline. Do **not** introduce `SpotlightSearchTool` or other model-driven search; widen recall through `Retriever.keywords(in:)` instead.
- Retrieval is one FTS5 search in `Store.search(_:limit:)`: keywords joined with `OR`, ordered by BM25, and the retriever keeps that order. Spotlight was removed on purpose ([ARCHITECTURE.md, "Why Spotlight was removed"](ARCHITECTURE.md#why-spotlight-was-removed)); don't bring it back. A second search path, such as vector search, needs a decision about how its order is merged with BM25.
- One `LanguageModelSession` per question.
- The store lives in the indexed folder, `<folder>/.fm-rag/index.sqlite`, with paths relative to the folder, so the index survives moving the folder. Don't record absolute paths in it, and don't add a central store directory or a fallback location.
- Every `[n]` citation must match a printed source: `Answerer.answer` returns exactly the passages that reached the prompt.
- No new package dependencies. SQLite is accessed through `SQLiteDatabase` over the system `libsqlite3`.

**Code boundaries.**

- Pipeline logic goes in `FMRagCore`, never in a front end. If the CLI and the app would both need it, it belongs in the core. The core doesn't print answers or know about command-line flags; it returns values and streams (`Answerer.Answer`), and the front ends present them.
- Only what a front end needs is `public`. Keep `FileWalker`, `Extractor`, `Chunker` and `SQLiteDatabase` internal. Public types that cross into the app's `@MainActor` code must be `Sendable`.

- All SQL lives in `Store.swift`; `SQLiteDatabase` knows SQLite, not files or passages. Always bind values with `?`, never interpolate into SQL.
- All model access lives in `Answerer`. Backend-specific behaviour stays inside `Answerer.Backend` handling.
- Indexing, the store and retrieval never use the network. Only `--model private-cloud` sends anything off the device, and the notices must stay: on stderr in `FMRag.makeAnswerer()`, and under the question field in the apps' `ContentView` and `PhoneView`.
- CLI: answers go to stdout; progress, verbose output and errors go to stderr (`log(...)`). One exception: while indexing, `Spinner` prints `Indexing … ...` with growing dots on stdout, but only when stdout is a terminal and without `--verbose`. Exit codes: `0` success, `1` runtime error (`FMRagError`), `64` usage error (`ValidationError` from `validate()`).
- Don't remove the `embedInfoPlist` linker settings in `Package.swift`, and keep them off `FMRagCore`. They were added for Core Spotlight; they stay because the Private Cloud Compute entitlement has only been tested with a bundle ID.
- `AppModel` is `@MainActor @Observable`; long work (indexing, retrieval, generation) runs in the core's nonisolated async functions, not on the main actor.

**Style.**

- Swift 6 strict concurrency, async/await. Wrap callback APIs in async methods.
- Every type has a DocC comment with an Overview and the reasoning behind non-obvious choices; public-ish methods have `///` comments with `- Throws:` / `- Returns:` where relevant. Keep this standard in new code.
- Keep comments and docs in plain English, short sentences, no marketing tone.

**Tests.**

- Use Swift Testing, not XCTest. Tests that touch disk create a fresh temporary folder and remove it; an on-disk store lives in that folder's `.fm-rag`. Never write to a real documents folder (`examples/` included).
- The language model isn't unit-tested (system service). `Chunker`, `Extractor`, `FileWalker`, `Store` (including `search(_:limit:)`), `SQLiteDatabase` and `Retriever` have tests; new logic there should come with tests.

## Common changes

| Change | Where | Also update |
|---|---|---|
| New CLI option | `@Option`/`@Flag` on `FMRag`, check in `validate()` | README options table; consider the app too |
| New app feature | `AppModel` for state and core calls, `ContentView` (Mac) and `PhoneView` (iPhone) for UI | README if user-visible |
| New file type | `Extractor.textExtensions` or a branch in `Extractor.extract`; check that it works on iOS | README "Your formats" |
| Skip more folders | `FileWalker.skippedDirectories` | — |
| Passage size | `Chunker.targetSize`, `overlap` | [ARCHITECTURE.md, "Passage size"](ARCHITECTURE.md#passage-size); needs `--rebuild` |
| Store schema | `Store.schema` and its methods | [ARCHITECTURE.md, "Store"](ARCHITECTURE.md#store-idsqlite); consider existing databases |
| Prompt or instructions | `Answerer.instructions`, `Answerer.prompt` | [ARCHITECTURE.md, "Prompt"](ARCHITECTURE.md#prompt) |

When behaviour described in [ARCHITECTURE.md](ARCHITECTURE.md) changes, update it in the same change. `paper/fm-rag-architecture.tex` is the long form; flag to the user when it is out of date rather than regenerating the PDF unasked.

## Git

- Work on `main` unless asked otherwise; there is no remote configured.
- Commit only when asked. Subjects are short and imperative, optionally prefixed with the area (`README: …`, `Store: …`).
- Never commit `.build/`, `.swiftpm/` or `.DS_Store`.
