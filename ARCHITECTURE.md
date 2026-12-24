# Architecture

This document explains how fm-rag is built and why. It is meant for anyone changing the code. For usage, see the [README](README.md). A longer version with diagrams is [fm-rag-architecture.pdf](paper/fm-rag-architecture.pdf).

## Overview

fm-rag is a retrieval-augmented generation (RAG) pipeline that uses only Apple system frameworks:

![fm-rag architecture: the index path writes a per-folder store; the ask path searches it and asks the language model](img/architecture.svg)

| Stage | Framework | Type |
|---|---|---|
| File discovery | Foundation (`FileManager`) | `FileWalker` |
| Text extraction | PDFKit, AppKit (`NSAttributedString`), Foundation; on iOS also Compression | `Extractor`; on iOS also `OfficeText`, `HTMLText` |
| Passage splitting | NaturalLanguage (`NLTokenizer`: paragraphs, sentences, words) | `Chunker` |
| Index sync (changed files only) | Foundation | `Indexer` |
| Indexed files, passage text, full-text search and ranking | SQLite (`libsqlite3`, FTS5 with BM25) | `Store`, `SQLiteDatabase` |
| Query understanding | NaturalLanguage (`NLTagger` lexical classes) | `Retriever` |
| Generation | FoundationModels (`LanguageModelSession` with `SystemLanguageModel` or `PrivateCloudComputeLanguageModel`) | `Answerer` |

### Targets

The package has three targets, and the Xcode project in `AppStore/` adds the iPhone app. All of the pipeline above lives in the library; the front ends are thin.

| Target | Kind | Contents | Depends on |
|---|---|---|---|
| `FMRagCore` | library | `Sources/FMRagCore/`: everything in the table above, plus `FMRagError` | system frameworks only |
| `FMRagCLI` | executable, product `fm-rag` | `Sources/FMRagCLI/FMRag.swift`: options, validation, printing to stdout/stderr | `FMRagCore`, swift-argument-parser |
| `FMRagApp` | executable, product `FMRagApp` | `Sources/FMRagApp/`: a SwiftUI window (`ContentView`) over `AppModel`, which runs the same steps as the CLI | `FMRagCore`, SwiftUI |
| `FMRagPhone` | iOS app, target of `AppStore/FMRagMac.xcodeproj` | `Sources/FMRagPhone/`: the iPhone's views (`PhoneView`), compiled together with `Sources/FMRagApp/Shared/` | `FMRagCore`, SwiftUI |

`FMRagCore` never prints answers and knows nothing about the command line: `Answerer.answer` returns the passages it used and an `AsyncThrowingStream` of the text, and each front end shows it its own way. The core's public API is what the front ends need: `Store`, `Indexer`, `Retriever`, `Answerer` and `FMRagError`. `FileWalker`, `Extractor`, `Chunker` and `SQLiteDatabase` stay internal, and the tests reach them with `@testable import FMRagCore`.

All front ends open the same store, in the folder's `.fm-rag/`, so a folder indexed by one is up to date for the other.

Data flow of one run:

```
FMRagCLI/FMRag.swift (@main AsyncParsableCommand; FMRagApp's AppModel runs the same steps)
  │
  ├─ parse + validate()                    ArgumentParser; directory exists, --top-k > 0
  ├─ Answerer.checkAvailability            fail early if the model can't run
  │
  ├─ Indexer.run ──────────────────────────────────────────────┐
  │    FileWalker.files ─► for each file:                        │
  │      unchanged (date + size)? ─► skip                        │
  │      Extractor.extract ─► Chunker.chunk                      │
  │      Store.replaceFile (one transaction per file;            │
  │                         triggers update chunks_fts)          │
  │    files gone since last run ─► Store.removeFile             │
  │    Report ◄──────────────────────────────────────────────────┘
  │
  └─ for each question:
       Retriever.retrieve
         keywords(in:) ─► Store.search (FTS5 MATCH "a"* OR "b"*, ORDER BY rank)
       Answerer.answer
         fit (tokenCount) ─► prompt ─► Answer.text ─► stdout / window
       print sources
```

## How the model is called

All model access is in `Answerer`. The model is called once per question, through Foundation Models, with no tools and no structured output: plain text in, streamed text out.

![How a question is answered, in six steps from the question to the answer with sources](img/ask-flow.svg)

1. **Choose the model.** `Answerer(backend:)` holds `SystemLanguageModel.default`, and creates `PrivateCloudComputeLanguageModel()` only for `--model private-cloud`. See [Two model backends](#two-model-backends).
2. **Check availability.** `FMRag.run()` calls `checkAvailability()` before indexing, so an unusable model fails the run early, unless `--index-only`. The app calls it before each question, because the model can be switched in the window.
3. **Retrieve.** `Retriever.retrieve` returns up to top-k passages from the store's full-text search, best first, and the keywords it searched for. Both front ends always show those keywords and the number of passages found, the CLI on stderr and the app above the answer, so a poor answer can be traced to the search. See [Full-text search in the store](#full-text-search-in-the-store).
4. **Fit.** `Answerer.fit` keeps as many of them as fit the context window. See [Fitting the context window](#fitting-the-context-window).
5. **Prompt and stream.** `Answerer.prompt` numbers the passages, and a new `LanguageModelSession(model:instructions:)` streams the answer with `streamResponse(to:)`. `answer` returns it as `Answer.text`, whose elements each hold the full text so far: the CLI prints only the new part, the app replaces the text it shows. Generation starts when the stream is iterated and stops when iteration ends. See [Prompt](#prompt) and [One session per question](#one-session-per-question).
6. **Sources.** `Answer.sources` holds the passages that reached the prompt. Once the stream has finished, `Answer.cited(in:)` keeps those the answer cites as `[n]`, `[n, m]` or `[n-m]`, each with its prompt number. `FMRag.ask` prints them and the app lists them, each with its passage text as one plain paragraph (`Citation.plainText`), so every `[n]` matches a listed source and every listed source is cited. An answer that cites nothing lists no sources; `--verbose` reports how many passages were in the prompt.

## Design decisions

### Full-text search in the store

`Retriever.retrieve` takes the question's keywords (`Retriever.keywords(in:)`: nouns, names, adjectives and numbers, case and diacritics folded, stop words removed, at most 8; verbs are left out because a rare verb form pulls in unrelated passages) and calls `Store.search(_:limit:)`. That runs one SQLite FTS5 query over `chunks_fts`:

```sql
SELECT c.id, c.path, c.ordinal, c.text
FROM (SELECT rowid, rank FROM chunks_fts WHERE chunks_fts MATCH ? ORDER BY rank LIMIT ?) AS f
JOIN chunks AS c ON c.id = f.rowid
ORDER BY f.rank
```

- **Match expression.** `Store.matchExpression(for:)` quotes each keyword as a prefix term and joins them with `OR`: `"turm"* OR "babel"*`. Quoting makes FTS5 syntax characters plain text. The prefix lets "backup" find "backups".
- **Ranking.** `rank` is FTS5's BM25. Rare keywords weigh more than common ones, and passages containing more of the keywords score higher, so a passage with every keyword usually comes first. One keyword that no passage contains doesn't hide the others. The retriever keeps this order, and `Answerer.fit` fills the prompt in it.
- **Tokenizer.** `unicode61 remove_diacritics 2`: Unicode word boundaries, case-insensitive, diacritics ignored, no stemming.
- **Ready at once.** The index is written in the same transaction as the passages, so a question right after indexing sees them. There is no background indexer that can lag or lose the index.
- **Measured** (macOS 27.2): "Was geschah mit dem Turm zu Babel?" (`test1/bible.pdf`, 5,301 passages) finds Genesis 11 first. "How does the min cut algorithm work?" (`test2/mincut11.pdf`) fills all six slots.
- **Still lexical.** An English question doesn't find German text, and "PTO" doesn't find "annual leave". See [Semantic retrieval](#extension-points).

#### Why Spotlight was removed

Until December 2026 a per-folder Core Spotlight index (`CSSearchableIndex(name:)`, ranked `CSUserQuery`) found and ranked the passages, and the store only mapped its IDs to text. It was replaced because it often didn't return the right passages:

- A user query requires every word (AND). One keyword missing from the passage hid it, which needed a retry with one keyword left out at a time (`relaxedKeywordSets`). `OR` was accepted but gave no meaningful order.
- Spotlight indexes in the background, so a question right after indexing could find nothing.
- Spotlight could drop a named index on its own; the indexer had to detect that and write every passage again.
- The ranking couldn't be inspected, tuned or tested.

FTS5 is part of the system `libsqlite3`, so the change adds no dependency. Spotlight items written by earlier versions are not removed by the current one.

### Fitting the context window

The on-device model has a small context window, a few thousand tokens. `SystemLanguageModel.contextSize` returns it at runtime. `Answerer.fit` adds passages in rank order and measures the whole prompt with `SystemLanguageModel.tokenCount(for:)` each time. It stops before the prompt exceeds `contextSize - 900`, which leaves room for the instructions and the answer. If `tokenCount` throws, it estimates tokens as characters ÷ 3.

That is why `--top-k` is an upper bound, and why the "Sources" list can be shorter than `k`: only passages that reached the prompt can be listed, so every listed source is one the model actually saw. Of those, only the ones the answer cites are listed.

### Two model backends

`Answerer.Backend` selects the generator, chosen with `--model`:

- **`.onDevice`** uses `SystemLanguageModel.default`. Its context size is a synchronous property, and `tokenCount(for:)` measures prompts exactly.
- **`.privateCloud`** uses `PrivateCloudComputeLanguageModel()`, which is only created when it's selected. Its `contextSize` is fetched asynchronously from the service; if that fails, fm-rag assumes 8,192 tokens. The cloud model has no local token counter, so `fit` measures prompts with the on-device tokenizer, or characters ÷ 3 when that's unavailable. That's an approximation, which the 900-token reserve absorbs.

Both go through the same `LanguageModelSession` initialiser (`init(model: some LanguageModel, instructions:)`), so the prompt, instructions and streaming code are shared. Backend-specific behaviour is limited to three things:

| Concern | On-device | Private Cloud Compute |
|---|---|---|
| `checkAvailability()` | `availability` | `availability`, then `quotaUsage` (fails when the limit is reached, warns when it's close) |
| Default `--top-k` | 6 | 15 (`Backend.defaultTopK`) |
| Error mapping in `answer` | — | `PrivateCloudComputeLanguageModel.Error` (`networkFailure`, `quotaLimitReached`, `serviceUnavailable`) and the missing-entitlement error become `FMRagError`s with a hint |

The missing entitlement doesn't have its own error case. It surfaces as a `LanguageModelError` whose underlying errors contain `ModelManagerServices.ModelManagerError` code 1046, and `Answerer.isMissingEntitlement` searches the underlying-error chain for it. See the README for the entitlement and signing requirements; `Support/fm-rag.entitlements` holds the entitlement.

**Privacy boundary.** Indexing, the store and retrieval never use the network. With `.privateCloud`, only the prompt for one question goes to Apple: the instructions, the selected passages and the question. `FMRag.run()` prints a notice on stderr before the first question, and the app shows one under the question field while the cloud model is selected.

### One session per question

A `LanguageModelSession` keeps its transcript, and with about 4,000 tokens of passages per question a second question would overflow the window. Each question therefore gets a new session. Supporting follow-up questions would need either summarising earlier turns into the instructions or rewriting the follow-up into a standalone question first. See [Extension points](#extension-points).

### Prompt

Instructions (`Answerer.instructions`):

> You answer the user's question using only the numbered context passages you are given. Answer exactly the question asked; do not summarize passages that are not relevant to it. The answer may be spread over several passages: combine what they say. Cite the passages you used like [1] or [2]. Only if no passage helps answer the question, say that the documents do not cover it. Answer in the language of the question. Be concise.

Prompt body (`Answerer.prompt`):

```
Question: <question>

Context passages:
[1] (relative/path.md)
<passage text>

[2] (other/file.pdf)
<passage text>

Answer this question from the passages above: <question>
```

The question comes before and after the passages. With it only at the end, the on-device model often lost it behind several thousand tokens of passage text and summarized the first passage instead ("Who is Thomas Kausch?" got a description of the min-cut paper that names him). The instructions also say that an answer can be spread over passages, and that "the documents do not cover it" is only for when no passage helps; before, the model declined whenever no single passage answered the question.

When retrieval finds nothing, the context reads `(none found)` and the model answers that the documents don't cover the question, rather than answering from general knowledge.

### No model-driven Spotlight search

The macOS 27 SDK's `SpotlightSearchTool` (`_CoreSpotlight_FoundationModels`) can be given to a `LanguageModelSession`, so the model writes its own Spotlight queries. This was tried and rejected for fm-rag:

- It returns whole files or snippets, not passages sized for the small on-device context window.
- The search isn't limited to the folder's own index and domain.
- Results depend on what the model asks for rather than on a fixed, repeatable query.
- Passages arrive over several tool calls, so the `[n]` citations no longer map cleanly to a source list.
- Every tool round trip adds latency and makes answers less repeatable.

The fixed pipeline controls exactly what the model sees. To widen recall, extend the keywords instead (see [Query expansion](#extension-points)). Spotlight is no longer used at all; see [Why Spotlight was removed](#why-spotlight-was-removed).

### Passage size

`Chunker` aims for passages of about 1,500 characters, roughly 375–525 tokens, with about 150 characters of overlap:

All boundaries come from `NLTokenizer`, so passages start and end on a paragraph, sentence or word in any supported language:

1. Split the text into units no longer than the target, going down only as far as needed: paragraphs (`NLTokenizer(unit: .paragraph)`), then sentences (`.sentence`) for a paragraph that is too long, then words (`.word`) for a sentence that is still too long. A single "word" longer than the target, such as a base64 blob, is cut at the target length. Each unit runs to the start of the next, so punctuation and line breaks are kept. The tokenizers are set to the text's dominant language (`NLLanguageRecognizer`), so they know its abbreviations; without it, German "z. B." is split into two sentences.
2. Pack units into passages until the next unit would exceed the target. A passage is the original text it covers, trimmed.
3. Start the next passage at the first sentence that begins in the last ~150 characters of the previous one. If no sentence starts there, start at the first word there.

At this size, about 4–7 passages fit the context window. That balances precision, since small passages are focused, against coherence, since each passage still reads as complete text.

### Why the binary carries an Info.plist

An executable built by SwiftPM has no bundle identifier. `Package.swift` passes linker flags (`embedInfoPlist`) to both `FMRagCLI` and `FMRagApp` that embed `Support/Info.plist` into the binary's `__TEXT,__info_plist` section:

```swift
.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT",
              "-Xlinker", "__info_plist", "-Xlinker", "Support/Info.plist"])
```

`Bundle.main` then reports `CFBundleIdentifier = li.kausch.fm-rag` in both. It was added because Core Spotlight rejects callers without one. fm-rag no longer uses Core Spotlight, but the flags stay: the signed binary with the Private Cloud Compute entitlement has only been tested with them. The flags are `unsafeFlags`, which SwiftPM only accepts in a root package. They are set only on the executables, so the `FMRagCore` library has none and another package could depend on it.

### iPhone app

The iPhone app is a separate target with its own views, because the Mac's window, Finder and drag-and-drop code has no counterpart there. What isn't specific to a platform is in `Sources/FMRagApp/Shared/` and compiled into both apps: `AppModel`, `LastFolder`, the answer text with its citation links, and small components. It is a shared folder rather than a library so that nothing has to be `public` for the Xcode project's sake.

SwiftPM can't build an iOS app bundle, so the target is defined in `AppStore/project.yml` (XcodeGen) next to the Mac App Store app. `Package.swift` lists iOS only so that `FMRagCore` can be linked.

Three things differ from the Mac:

- **Folder access.** An iOS app may only read a folder outside its container through a security-scoped URL from the folder picker. `AppModel` holds access for as long as the folder is open, and `LastFolder` saves a bookmark, because a path gives no access after a relaunch.
- **Text extraction.** On iOS, `NSAttributedString` doesn't read Word or OpenDocument files, and it reads HTML through WebKit, on the main thread only and with network access. `OfficeText` (over `ZipArchive`) and `HTMLText` read these formats instead. They are compiled on the Mac too, where the tests compare them with documents written by AppKit, but the Mac keeps using `NSAttributedString`. The old binary `.doc` format isn't supported on iOS.
- **Interruptions.** iOS suspends an app soon after it leaves the screen. The app keeps the screen on while indexing. If it is interrupted anyway, files already committed stay indexed, and the next run continues with the rest.

A folder in iCloud Drive can be used from the Mac and the iPhone, but not at the same time: iCloud syncs the index as an ordinary file and doesn't merge changes. If an index is damaged that way, delete `.fm-rag` and index again.

### One index per folder

The store lives in the folder it describes: `<folder>/.fm-rag/index.sqlite` (`Store.location(for:)`). Every path in it is relative to the folder and nothing records the folder's absolute path, so the index stays valid when the folder is moved, renamed, copied or opened through a symlink. Separate folders never see each other's passages, and `--rebuild` on one folder leaves the others alone.

Opening a store creates `.fm-rag/` with a `.gitignore` containing `*`, so the index never shows up in git. `FileWalker` skips `.fm-rag`. fm-rag needs write access to the folder: if `.fm-rag` can't be created, `Store(for:)` throws an `FMRagError`; there is no fallback location.

Earlier versions kept the stores in `~/Library/Application Support/fm-rag/<hash>.sqlite`, named after a hash of the folder's path, so moving a folder lost its index. With the store in the folder there is no central list of indexes, so `--remove-all` was dropped: deleting `.fm-rag` removes a folder's index.

## Data formats

### Store (`<id>.sqlite`)

One SQLite database per folder, accessed through `SQLiteDatabase`, a small wrapper around the system `libsqlite3` (no package dependency):

```sql
files  (path TEXT PRIMARY KEY, modified REAL NOT NULL, size INTEGER NOT NULL)
chunks (id INTEGER PRIMARY KEY,                            -- rowid of the full-text index
        path TEXT NOT NULL REFERENCES files(path) ON DELETE CASCADE,
        ordinal INTEGER NOT NULL, text TEXT NOT NULL,
        UNIQUE (path, ordinal))                             -- a passage is its file and position
chunks_fts USING fts5(text, content = 'chunks',            -- index only; text read from chunks
                      content_rowid = 'id',
                      tokenize = 'unicode61 remove_diacritics 2')
TRIGGER chunks_fts_insert AFTER INSERT ON chunks           -- indexes new.text under new.id
TRIGGER chunks_fts_delete AFTER DELETE ON chunks           -- FTS5 'delete' with old.text; also on cascade
```

- `modified` is seconds since 1 January 2001 as an 8-byte float, so it reads back as the identical `Date`.
- A file counts as unchanged when both `modified` and `size` match. Otherwise `Store.replaceFile` swaps the file's rows in one transaction, and the triggers update `chunks_fts` in the same transaction.
- A passage is identified by `(path, ordinal)`, which is unique; the constraint's index also reads a file's passages in order. `id` is a number SQLite assigns on insert. It is only the link to the full-text index, valid within one database, and a file indexed again gets new numbers. `Retriever.Hit.id` carries it, but the front ends show path and part.
- `chunks_fts` is an external-content FTS5 table: it stores only the word index and reads the text from `chunks`, so the text is stored once. FTS5 refers to rows by integer rowid, so `chunks.id` is an explicit `INTEGER PRIMARY KEY`; an implicit rowid could be renumbered by `VACUUM`, an explicit one never is. On the 5,301 passages of `test1/bible.pdf` the database is 8.6 MB, against 16.7 MB with a copied text and a text passage ID.
- Because the index doesn't hold the text, `chunks` must only change through its triggers: the delete trigger passes the old text to FTS5's `'delete'` command so it can remove the right words. `INSERT INTO chunks_fts(chunks_fts) VALUES('integrity-check')` verifies the index against `chunks`; a test runs it.
- Databases from earlier development versions (a text passage ID, or a full-text table with its own copy of the text) are not migrated. Delete the folder's `.fm-rag` and index again.
- Nothing is loaded up front. Opening a store reads no passages; a question reads only the top-k passages the search returns. Memory use doesn't grow with the folder.
- The database runs in WAL mode with `synchronous = NORMAL`; `-wal` and `-shm` files sit next to it.
- Earlier versions kept a JSON file (`<id>.json`). It isn't read or migrated; each folder is indexed again once, and the old file can be deleted.

### How the store uses SQLite

`Store` speaks in files and passages; all SQL is in `Store.swift`. `SQLiteDatabase` (`util/`) only knows SQLite: it opens the connection, binds values to `?` placeholders, steps through rows and wraps work in `BEGIN IMMEDIATE` … `COMMIT` (or `ROLLBACK` when the block throws). Every statement is prepared once and cached by its SQL text, so the insert that runs once per passage is parsed only once.

| `Store` method | SQL | Called by |
|---|---|---|
| `init(for:)` | creates `.fm-rag` if needed, then `Store.schema` (pragmas, `CREATE TABLE IF NOT EXISTS`, FTS5 table, triggers) | `FMRag.run` |
| `fileEntry(for:)` | `SELECT modified, size FROM files WHERE path = ?` | `Indexer` |
| `filePaths()` | `SELECT path FROM files ORDER BY path` | `Indexer` (removed files) |
| `replaceFile(_:modified:size:passages:)` | one transaction: delete the file row, insert it again, insert each passage text with its position as `ordinal` | `Indexer` |
| `removeFile(_:)` | `DELETE FROM files WHERE path = ?` (passages follow through `ON DELETE CASCADE`) | `Indexer` |
| `removeAll()` | `DELETE FROM chunks; DELETE FROM files` | `Indexer` with `--rebuild` |
| `search(_:limit:)` | FTS5 `MATCH ?` on `chunks_fts`, `ORDER BY rank` (BM25), joined to `chunks` | `Retriever` |
| `chunks(of:)` | `SELECT ordinal, text FROM chunks WHERE path = ? ORDER BY ordinal` | tests |
| `fileCount`, `chunkCount` | `SELECT COUNT(*)` | `FMRag` (summary line) |

All values are bound, never pasted into the SQL (the FTS5 match expression too), so file names and passage text can contain any character. A `Store` is used by one task at a time (indexing, then questions); the connection is opened with `SQLITE_OPEN_FULLMUTEX` as a safety net.

### Why SQLite instead of JSON

The first store was one JSON file per folder, decoded completely on every run and rewritten completely at the end. Measured with 20 passages of about 1,000 characters per file:

| Files | JSON size | JSON load + save per run | SQLite size | SQLite open |
|---|---|---|---|---|
| 1,000 | 24 MB | 0.15 s | 30 MB | < 1 ms |
| 10,000 | 242 MB | 1.8 s, about 350 MB in memory | 294 MB | 1 ms, no passages in memory |

SQLite is slightly larger on disk (the index on `path`), but startup cost and memory no longer depend on the size of the folder, and an interrupted run keeps every file it finished.

## Error handling

| Situation | Behaviour |
|---|---|
| Bad arguments, missing or nonexistent folder, `--top-k` < 1 | ArgumentParser prints `Error: …` and the usage line, exit code 64 |
| Folder not writable (`.fm-rag` can't be created) | `FMRagError` naming the folder, exit code 1 |
| No readable documents | `FMRagError`, printed as `Error: …`, exit code 1 |
| Model unavailable | `FMRagError`, exit code 1 before indexing, unless `--index-only` |
| A file can't be read or has no text | Counted as unreadable, skipped, indexing continues |
| Store write fails while indexing | Error propagates, run stops with exit code 1; files finished before the error stay recorded, the rest are retried next run |
| Search fails | Treated as an empty result: no passages, and the model says the documents don't cover the question |
| Generation fails (for example a guardrail violation, context overflow, or a Private Cloud Compute network, quota or entitlement error) | `Error: …` on stderr. With `-q` the exit code is 1; in interactive mode the next question still works. |

## Command-line interface

`FMRag` is an `AsyncParsableCommand` from swift-argument-parser and the program's `@main` entry point. Its properties declare the interface (`@Argument directory`, `@Option question`, `@Option model`, `@Option topK`, `@Flag rebuild`, `indexOnly`, `verbose`); their `help:` strings produce `--help`. `validate()` checks that the directory exists. Argument problems are reported from `validate()` as `ValidationError`, which ArgumentParser turns into exit code 64 with a usage line. Run-time problems are thrown from `run()`, usually as `FMRagError`, and exit with code 1.

The directory argument is converted to a standardised file URL by a `transform` closure, which also expands `~`, so a path passed in quotes works the same as an unquoted one. `completion: .directory` makes generated shell completion scripts offer folder names.

The `FMRagCLI` target also uses `unsafeFlags` (see [Why the binary carries an Info.plist](#why-the-binary-carries-an-infoplist)). They have no effect on the ArgumentParser dependency.

## Extension points

**Exclude more folders.** `FileWalker.skippedDirectories` lists the folder names that are never entered. A per-folder ignore file would be read there.

**Support another file type.** Add the extension to `Extractor.textExtensions` if it's plain text, or add a branch in `Extractor.extract` that returns its text. Source code is excluded on purpose (`Extractor.codeExtensions`, and any `UTType` conforming to `.sourceCode`): code passages crowd out the prose that explains it. Nothing else needs changing.

**Change passage size.** Set `Chunker.targetSize` and `overlap`. Run with `--rebuild` afterwards, because existing passages aren't re-split.

**Semantic retrieval.** FTS5 matches words, not meaning. Passage vectors (for example from `NLContextualEmbedding`) could be stored as BLOBs next to `chunks` and searched by cosine similarity, then merged with the FTS5 order by reciprocal rank fusion. Letting the model run its own searches was considered and rejected; see [No model-driven Spotlight search](#no-model-driven-spotlight-search).

**Follow-up questions.** Before retrieval, ask the model to rewrite the new question as a standalone question using the previous question and answer, then run the normal pipeline on the rewritten question.

**Query expansion.** Ask the model for synonyms of the keywords with a `@Generable` struct and add them to the search terms. This helps when the user's words differ from the documents'.

**Add an option.** Add an `@Option` or `@Flag` property to `FMRag` with a `help:` text, check it in `validate()` if needed, and update the README's options table.

**Delete one folder's index.** Today the user deletes `.fm-rag`. A `--forget` flag could do it: delete `Store.location(for:)` and its `-wal` and `-shm` files with no store open.
