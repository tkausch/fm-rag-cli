<p align="center"><img src="img/banner.svg" alt="fm-rag — Private, cited answers from your documents on macOS" width="100%"></p>

[![CI](https://github.com/tkausch/fm-rag-cli/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/tkausch/fm-rag-cli/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/tag/tkausch/fm-rag-cli?label=release)](https://github.com/tkausch/fm-rag-cli/tags)
![Swift 6.2](https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white)
![macOS 27+](https://img.shields.io/badge/macOS-27%2B-000000?logo=apple&logoColor=white)
[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)

Ask questions about a folder of documents and get answers with sources, on your Mac, using Apple's Foundation Models.

Building a RAG (retrieval-augmented generation) setup usually means uploading your documents to a cloud service, creating embeddings there and paying for a subscription or API usage. fm-rag makes that step unnecessary: start `fm-rag`, give it the path to your project documentation, and ask.

- **Your documents stay on your Mac.** Nothing is uploaded; the index is built locally.
- **No subscription, no API key.** Answers come from Apple's on-device foundation model, which is part of macOS.
- **No extra search infrastructure.** SQLite's full-text search, built into macOS, does the information retrieval.

For example, questions about the HR policies of a fictional company, [`examples/handbook`](examples/handbook), answered on-device:

<p align="center"><img src="img/demo.gif" alt="fm-rag answering questions about vacation days and sick leave from an HR handbook, with cited sources" width="100%"></p>

## Features

- **Cited answers.** Every answer marks its sources as `[1]`, `[2]` and lists only the cited ones, with file, part and the passage text.
- **Zero setup.** One command and a folder path; the index is built on the first run.
- **Fast reruns.** Only new, changed and deleted files are reindexed, usually in under a second.
- **Your formats.** Markdown, plain text, PDF, Word, RTF, OpenDocument and HTML. Source code files are skipped.
- **Clean passages.** Text is split at paragraph and sentence boundaries, in any language.
- **Keyword search.** A per-folder SQLite full-text index finds the passages and ranks them by BM25. A passage doesn't need every word of the question, and new files are searchable as soon as indexing finishes.
- **Large document collections.** Tested with 10,000 files: the store opens in about 1 ms, finding the passages for a question takes about 0.03 s, and memory stays small because passages live in SQLite and are read on demand.
- **Scriptable.** `-q` prints just the answer to stdout; without it, ask interactively.
- **Optional larger model.** `--model private-cloud` uses Apple's Private Cloud Compute (requires an entitlement from Apple).

## Requirements

- macOS 27 or later on Apple silicon; for the iPhone app, iOS 27 or later
- Apple Intelligence turned on, with the model downloaded
- Swift 6.2 or later to build

## Installation

Each [release](https://github.com/tkausch/fm-rag-cli/releases) has a prebuilt binary for Apple silicon, `fm-rag-<tag>-macos-arm64.tar.gz`:

```sh
tar -xzf fm-rag-*-macos-arm64.tar.gz
xattr -d com.apple.quarantine fm-rag-*-macos-arm64/fm-rag   # downloaded binaries are quarantined
cp fm-rag-*-macos-arm64/fm-rag /usr/local/bin/
```

The release also has the macOS app, `FMRagApp-<tag>-macos-arm64.zip`. Unzip it and move `FMRagApp.app` to `/Applications`. The command-line tool is inside the app; to use that copy, link it into your PATH:

```sh
ln -s /Applications/FMRagApp.app/Contents/MacOS/fm-rag /usr/local/bin/fm-rag
```

The prebuilt files are ad-hoc signed, so macOS warns that it can't verify the developer the first time you open the app. Allow it in System Settings → Privacy & Security → Open Anyway, or run `xattr -dr com.apple.quarantine /Applications/FMRagApp.app`.

The prebuilt binary is ad-hoc signed and has no Private Cloud Compute entitlement, so it supports the on-device model only. For `--model private-cloud`, build from source and sign with your own entitled identity.

To build from source:

```sh
git clone https://github.com/tkausch/fm-rag-cli.git
cd fm-rag-cli
swift build -c release
cp .build/release/fm-rag /usr/local/bin/
```

There is also a small macOS app over the same index: choose or drop a folder, ask, click a citation to jump to its source, and open the source file. Build and start it with Xcode's toolchain (SwiftUI's macros aren't in the Command Line Tools):

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift run FMRagApp
```

### iPhone app

`FMRagPhone` does the same on an iPhone with iOS 27 and Apple Intelligence: choose a folder in Files, ask, tap a citation to jump to its source, and tap the source to read the document. The folder can be on the iPhone or in iCloud Drive, and is reopened at the next launch. Its index is kept in the folder, as on the Mac, so a folder in iCloud Drive that was indexed on one device is updated on the other rather than indexed from scratch.

SwiftPM can't build iPhone apps, so it is a target of the Xcode project. Open `AppStore/FMRagMac.xcodeproj`, choose the `FMRagPhone` scheme and your iPhone, set your team under Signing & Capabilities, and run.

The iPhone app reads the same formats as the Mac except old binary Word files (`.doc`); save those as `.docx`.

## Usage

```sh
fm-rag ~/Documents/handbook                       # ask interactively (empty line quits)
fm-rag ~/Documents/handbook -q "Who approves travel expenses?"
fm-rag ~/Documents/handbook --index-only          # only update the index
fm-rag ~/Documents/handbook -v -q "…"             # also show indexed files and citation count
```

| Option | Description |
|---|---|
| `-q`, `--question <text>` | Answer one question and exit |
| `-m`, `--model <model>` | `on-device` (default) or `private-cloud` |
| `-k`, `--top-k <n>` | Most passages per question (default 6 on-device, 15 private-cloud) |
| `--rebuild` | Rebuild the folder's index from scratch |
| `--index-only` | Update the index, then exit |
| `-v`, `--verbose` | Show indexed files and how many passages the answer cited |

Answers go to stdout, progress and errors to stderr. Exit codes: `0` success, `1` runtime error, `64` usage error.

**Tip:** search is keyword-based, so use the words your documents use. The keywords searched for are shown before each answer (on stderr in the CLI).

## Data

Your documents are never modified; fm-rag only adds a hidden `.fm-rag/` folder to the folder you ask about. It holds the folder's index: one SQLite database with the passages and their full-text index. The index moves with the folder, so moving or renaming the folder doesn't trigger a reindex. `.fm-rag/` contains a `.gitignore`, so git ignores it. fm-rag needs write access to the folder; in a read-only folder it stops with an error.

To start over, run with `--rebuild`. To remove a folder's index, delete its `.fm-rag` folder. Earlier versions kept indexes in `~/Library/Application Support/fm-rag`; you can delete that folder. Versions before December 2026 also wrote passages to Core Spotlight; the current version doesn't remove those entries.

## Development

```sh
swift build     # if it fails with "SwiftUIMacros" or "TestingMacros not found", prefix DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test
```

The package has three targets, and the iPhone app is a target of the Xcode project in `AppStore/`. The package's targets are: `FMRagCore` (the library: indexing, store, retrieval, answering), `FMRagCLI` (the `fm-rag` command) and `FMRagApp` (the SwiftUI app). `swift build --product fm-rag` builds only the command and works with the Command Line Tools alone.

The architecture is described in [ARCHITECTURE.md](ARCHITECTURE.md), and at more length in [paper/fm-rag-architecture.pdf](paper/fm-rag-architecture.pdf) (source: [paper/fm-rag-architecture.tex](paper/fm-rag-architecture.tex)).

## Author and license

Written by Thomas Kausch. Licensed under the [GNU General Public License v3.0](LICENSE).
