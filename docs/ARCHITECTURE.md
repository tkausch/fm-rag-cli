# Architecture

This document explains how fm-rag is built and why. It is meant for anyone changing the code. For usage, see the [README](../README.md). A longer version with diagrams is [fm-rag-architecture.pdf](fm-rag-architecture.pdf).

## Overview

fm-rag is a retrieval-augmented generation (RAG) pipeline that uses only Apple system frameworks:

![fm-rag architecture: the index path writes a per-folder Spotlight index and a store; the ask path searches them and asks the language model](images/architecture.svg)

| Stage | Framework | Type |
|---|---|---|
| File discovery | Foundation (`FileManager`) | `FileWalker` |
| Text extraction | PDFKit, AppKit (`NSAttributedString`), Foundation | `Extractor` |
| Passage splitting | NaturalLanguage (`NLTokenizer`: paragraphs, sentences, words) | `Chunker` |
| Index sync (changed files only) | Foundation | `Indexer` |
| Index | Core Spotlight (`CSSearchableIndex`, `CSSearchQuery`) | `SpotlightIndex` |
| Indexed files and passage text | SQLite (`libsqlite3`), CryptoKit (path hash) | `Store`, `SQLiteDatabase` |
| Query understanding, ranking | NaturalLanguage (lemmas, word tokenizer) | `Retriever` |
| Generation | FoundationModels (`LanguageModelSession` with `SystemLanguageModel` or `PrivateCloudComputeLanguageModel`) | `Answerer` |

Data flow of one run:

```
FMRag.swift (@main AsyncParsableCommand)
  │
  ├─ parse + validate()                    ArgumentParser; directory exists, --top-k > 0
  ├─ Answerer.checkAvailability            fail early if the model can't run
  │
  ├─ Indexer.run ─────────────────────────────────────────────────┐
  │    FileWalker.files ─► for each file:                                   │
  │      unchanged (date + size)? ─► skip                                   │
  │      Extractor.extract ─► Chunker.chunk ─► SpotlightIndex.add          │
  │      Store.replaceFile (one transaction per file)                       │
  │    files gone since last run ─► SpotlightIndex.delete, Store.removeFile │
  │    Report ◄─────────────────────────────────────────────────────────────┘
  │
  └─ for each question:
       Retriever.retrieve
         terms(in:) ─► SpotlightIndex.search ─► Store.chunks(ids:)
           (empty? Store.chunks(matchingAnyOf:)) ─► rank (BM25)
       Answerer.answer
         fit (tokenCount) ─► prompt ─► streamResponse ─► stdout
       print sources
```

## How the model is called

All model access is in `Answerer`. The model is called once per question, through Foundation Models, with no tools and no structured output: plain text in, streamed text out.

![How a question is answered, in six steps from the question to the answer with sources](images/ask-flow.svg)

1. **Choose the model.** `Answerer(backend:)` holds `SystemLanguageModel.default`, and creates `PrivateCloudComputeLanguageModel()` only for `--model private-cloud`. See [Two model backends](#two-model-backends).
2. **Check availability.** `FMRag.run()` calls `checkAvailability()` before indexing, so an unusable model fails the run early, unless `--index-only`.
3. **Retrieve.** `Retriever.retrieve` returns up to top-k ranked passages. See [Spotlight as a candidate filter](#spotlight-as-a-candidate-filter-bm25-for-ranking).
4. **Fit.** `Answerer.fit` keeps as many of them as fit the context window. See [Fitting the context window](#fitting-the-context-window).
5. **Prompt and stream.** `Answerer.prompt` numbers the passages, and a new `LanguageModelSession(model:instructions:)` streams the answer with `streamResponse(to:)`. Each snapshot holds the full text so far; only the new part is printed. See [Prompt](#prompt) and [One session per question](#one-session-per-question).
6. **Sources.** `answer` returns the passages that reached the prompt, and `FMRag.ask` prints them, so every `[n]` matches a listed source.

## Design decisions

### Spotlight as a candidate filter, BM25 for ranking

`CSSearchQuery` returns matches without a relevance order. fm-rag therefore uses Spotlight only to narrow the corpus to passages that contain at least one search term, capped at 200 candidates (`Retriever.spotlightLimit`). It then ranks those candidates itself with Okapi BM25 (`k1 = 1.2`, `b = 0.75`).

- **Prefix matching on both sides.** The Spotlight query uses `"term*"cdw`: prefix match, ignoring case (`c`) and diacritics (`d`), on word boundaries (`w`). BM25 counts a token as a hit when it starts with the term. "index" therefore matches "indexing", and "zurcher" matches "Zürcher".
- **Document frequency comes from the candidate set**, not the whole corpus. This is cheap and good enough, because the candidates are exactly the passages that contain the terms.
- **Average length comes from the whole store** (`SELECT AVG(length)`), so length normalisation stays stable from one query to the next.
- **The file path is scored along with the passage text**, so a question naming a file ("what's in the vacation policy?") favours `vacation.md`.

### Local fallback

Core Spotlight indexes in the background. A query sent right after `indexSearchableItems` returns can come back empty. When the Spotlight result is empty, or contains no IDs the store knows, the retriever falls back to `Store.chunks(matchingAnyOf:)`: it reads the stored passages one at a time, keeps those whose text or path contains a search term (ignoring case and diacritics) and ranks them. Verbose mode reports which path was taken (`via Spotlight` or `via local fallback`). Memory stays small, but the time grows with the corpus: about 1.8 s per 1,000 files of 20 passages (measured in a debug build), so roughly 18 s at 10,000 files.

### Search terms instead of the raw question

`Retriever.terms(in:)` tags the question with `NLTagger` (`.lemma` scheme). For each word it keeps both the surface form and the lemma, so "backups" yields "backups" and "backup". It folds case and diacritics, drops words shorter than 3 characters, and removes a small English and German stop-word list. Sending these terms to Spotlight, joined with OR, gives far better recall than the full question, which would require phrase matches.

### Fitting the context window

The on-device model has a small context window, a few thousand tokens. `SystemLanguageModel.contextSize` returns it at runtime. `Answerer.fit` adds passages in rank order and measures the whole prompt with `SystemLanguageModel.tokenCount(for:)` each time. It stops before the prompt exceeds `contextSize - 900`, which leaves room for the instructions and the answer. If `tokenCount` throws, it estimates tokens as characters ÷ 3.

That is why `--top-k` is an upper bound, and why the "Sources" list can be shorter than `k`: only the passages that reached the prompt are listed, so every listed source is one the model actually saw.

### Two model backends

`Answerer.Backend` selects the generator, chosen with `--model`:

- **`.onDevice`** uses `SystemLanguageModel.default`. Its context size is a synchronous property, and `tokenCount(for:)` measures prompts exactly.
- **`.privateCloud`** uses `PrivateCloudComputeLanguageModel()`, which is only created when it's selected. Its `contextSize` is fetched asynchronously from the service; if that fails, fm-rag assumes 8,192 tokens. The cloud model has no local token counter, so `fit` measures prompts with the on-device tokenizer, or characters ÷ 3 when that's unavailable. That's an approximation, which the 900-token reserve absorbs.

Both go through the same `LanguageModelSession` initialiser (`init(model: some LanguageModel, instructions:)`), so the prompt, instructions and streaming code are shared. Backend-specific behaviour is limited to three things:

| Concern | On-device | Private Cloud Compute |
|---|---|---|
| `checkAvailability()` | `availability` | `availability`, then `quotaUsage` (fails when the limit is reached, warns when it's close) |
| Default `--top-k` | 6 | 15 (`Backend.defaultTopK`) |
| Error mapping in `answer` | — | `PrivateCloudComputeLanguageModel.Error` (`networkFailure`, `quotaLimitReached`, `serviceUnavailable`) and the missing-entitlement error become `CLIError`s with a hint |

The missing entitlement doesn't have its own error case. It surfaces as a `LanguageModelError` whose underlying errors contain `ModelManagerServices.ModelManagerError` code 1046, and `Answerer.isMissingEntitlement` searches the underlying-error chain for it. See the README for the entitlement and signing requirements; `Support/fm-rag.entitlements` holds the entitlement.

**Privacy boundary.** Indexing, the store and retrieval never use the network. With `.privateCloud`, only the prompt for one question goes to Apple: the instructions, the selected passages and the question. `FMRag.run()` prints a notice on stderr before the first question.

### One session per question

A `LanguageModelSession` keeps its transcript, and with about 4,000 tokens of passages per question a second question would overflow the window. Each question therefore gets a new session. Supporting follow-up questions would need either summarising earlier turns into the instructions or rewriting the follow-up into a standalone question first. See [Extension points](#extension-points).

### Prompt

Instructions (`Answerer.instructions`):

> You answer questions using only the numbered context passages you are given. Cite the passages you used like [1] or [2]. If the passages do not contain the answer, say that the documents do not cover it. Answer in the language of the question. Be concise.

Prompt body (`Answerer.prompt`):

```
Context passages:
[1] (relative/path.md)
<passage text>

[2] (other/file.pdf)
<passage text>

Question: <question>
```

When retrieval finds nothing, the context reads `(none found)` and the model answers that the documents don't cover the question, rather than answering from general knowledge.

### No model-driven Spotlight search

The macOS 27 SDK's `SpotlightSearchTool` (`_CoreSpotlight_FoundationModels`) can be given to a `LanguageModelSession`, so the model writes its own Spotlight queries. This was tried and rejected for fm-rag:

- It returns whole files or snippets, not passages sized for the small on-device context window.
- The search isn't limited to the folder's own index and domain.
- There is no BM25 ranking or local fallback, so results depend on what the model asks for and on Spotlight's indexing state.
- Passages arrive over several tool calls, so the `[n]` citations no longer map cleanly to a source list.
- Every tool round trip adds latency and makes answers less repeatable.

The fixed pipeline controls exactly what the model sees. To widen recall, extend the search terms instead (see [Query expansion](#extension-points)).

### Passage size

`Chunker` aims for passages of about 1,000 characters, roughly 250–350 tokens, with about 150 characters of overlap:

All boundaries come from `NLTokenizer`, so passages start and end on a paragraph, sentence or word in any supported language:

1. Split the text into units no longer than the target, going down only as far as needed: paragraphs (`NLTokenizer(unit: .paragraph)`), then sentences (`.sentence`) for a paragraph that is too long, then words (`.word`) for a sentence that is still too long. A single "word" longer than the target, such as a base64 blob, is cut at the target length. Each unit runs to the start of the next, so punctuation and line breaks are kept. The tokenizers are set to the text's dominant language (`NLLanguageRecognizer`), so they know its abbreviations; without it, German "z. B." is split into two sentences.
2. Pack units into passages until the next unit would exceed the target. A passage is the original text it covers, trimmed.
3. Start the next passage at the first sentence that begins in the last ~150 characters of the previous one. If no sentence starts there, start at the first word there.

At this size, about 6–10 passages fit the context window. That balances precision, since small passages are focused, against coherence, since each passage still reads as complete text.

### Why the binary carries an Info.plist

`CSSearchableIndex` attributes items to the caller's bundle identifier. A plain command-line binary has none, and Core Spotlight rejects its requests. `Package.swift` passes linker flags that embed `Support/Info.plist` into the binary's `__TEXT,__info_plist` section:

```swift
.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT",
              "-Xlinker", "__info_plist", "-Xlinker", "Support/Info.plist"])
```

`Bundle.main` then reports `CFBundleIdentifier = li.kausch.fm-rag`. Because these are `unsafeFlags`, the package can't be used as a dependency of another package. That doesn't matter for an executable.

### One index per folder

`Store.id(for:)` is the first 8 bytes of the SHA-256 of the folder's standardised absolute path, as 16 hex characters. It names three things:

- the Core Spotlight index: `CSSearchableIndex(name: "fm-rag-<id>")`
- the `domainIdentifier` of every item, which every query also filters on
- the store database: `~/Library/Application Support/fm-rag/<id>.sqlite`

Separate folders never see each other's passages, and `--rebuild` on one folder (`deleteAllSearchableItems` on its named index) leaves the others alone.

## Data formats

### Spotlight items

One `CSSearchableItem` per passage:

| Field | Value |
|---|---|
| `uniqueIdentifier` | `<id>:<relative path>#<passage index>`, e.g. `3fa1…:docs/setup.md#2` |
| `domainIdentifier` | `<id>` |
| `attributeSet.contentType` | `UTType.text` |
| `title` | relative path |
| `displayName` | `<relative path> #<passage index + 1>` |
| `textContent` | passage text, which is what gets searched |
| `contentURL` | file URL of the source document |

Queries only fetch the `title` attribute. The passage text is read from the store, because Core Spotlight doesn't reliably return `textContent` to queries.

### Store (`<id>.sqlite`)

One SQLite database per folder, accessed through `SQLiteDatabase`, a small wrapper around the system `libsqlite3` (no package dependency):

```sql
meta   (key TEXT PRIMARY KEY, value TEXT NOT NULL)          -- 'root' → folder path
files  (path TEXT PRIMARY KEY, modified REAL NOT NULL, size INTEGER NOT NULL)
chunks (id TEXT PRIMARY KEY,                                -- 3fa1…:policies/vacation.md#0
        path TEXT NOT NULL REFERENCES files(path) ON DELETE CASCADE,
        ordinal INTEGER NOT NULL, text TEXT NOT NULL,
        length INTEGER NOT NULL)                            -- characters, for BM25
INDEX chunks_by_path ON chunks(path, ordinal)
```

- `modified` is seconds since 1 January 2001 as an 8-byte float, so it reads back as the identical `Date`.
- A file counts as unchanged when both `modified` and `size` match. Otherwise its old passages are deleted from Spotlight, the new ones are added, and `Store.replaceFile` swaps the file's rows in one transaction.
- Nothing is loaded up front. Opening a store reads no passages; a question reads only Spotlight's candidates (`WHERE id IN (…)`); the average length is one aggregate query. Memory use doesn't grow with the folder.
- The database runs in WAL mode with `synchronous = NORMAL`; `-wal` and `-shm` files sit next to it.
- If the recorded `root` doesn't match the folder, which only happens on a hash collision, the database is emptied. Spotlight entries left over from before then stay until `--rebuild`.
- Earlier versions kept a JSON file (`<id>.json`). It isn't read or migrated; each folder is indexed again once, and the old file can be deleted.

### How the store uses SQLite

`Store` speaks in files and passages; all SQL is in `Store.swift`. `SQLiteDatabase` (`util/`) only knows SQLite: it opens the connection, binds values to `?` placeholders, steps through rows and wraps work in `BEGIN IMMEDIATE` … `COMMIT` (or `ROLLBACK` when the block throws). Every statement is prepared once and cached by its SQL text, so the insert that runs once per passage is parsed only once.

| `Store` method | SQL | Called by |
|---|---|---|
| `init(for:in:)` | `Store.schema` (pragmas, `CREATE TABLE IF NOT EXISTS`), then checks `meta.root` | `FMRag.run` |
| `fileEntry(for:)` | `SELECT modified, size FROM files WHERE path = ?` and the file's chunk IDs | `Indexer` |
| `filePaths()` | `SELECT path FROM files ORDER BY path` | `Indexer` (removed files) |
| `replaceFile(_:modified:size:chunks:)` | one transaction: delete the file row, insert it again, insert each passage | `Indexer` |
| `removeFile(_:)` | `DELETE FROM files WHERE path = ?` (passages follow through `ON DELETE CASCADE`) | `Indexer` |
| `removeAll()` | `DELETE FROM chunks; DELETE FROM files` | `Indexer` with `--rebuild` |
| `chunks(ids:)` | `SELECT … FROM chunks WHERE id IN (?, …)`, in batches of 500, returned in the order of the IDs | `Retriever` |
| `chunks(matchingAnyOf:)` | reads all passages one row at a time and keeps those containing a term | `Retriever` (local fallback) |
| `averageLength` | `SELECT AVG(length) FROM chunks` | `Retriever` (BM25) |
| `fileCount`, `chunkCount` | `SELECT COUNT(*)` | `FMRag` (summary line) |

All values are bound, never pasted into the SQL, so file names and passage text can contain any character. A `Store` is used by one task at a time (indexing, then questions); the connection is opened with `SQLITE_OPEN_FULLMUTEX` as a safety net.

### Why SQLite instead of JSON

The first store was one JSON file per folder, decoded completely on every run and rewritten completely at the end. Measured with 20 passages of about 1,000 characters per file:

| Files | JSON size | JSON load + save per run | SQLite size | SQLite open |
|---|---|---|---|---|
| 1,000 | 24 MB | 0.15 s | 30 MB | < 1 ms |
| 10,000 | 242 MB | 1.8 s, about 350 MB in memory | 294 MB | 1 ms, no passages in memory |

SQLite is slightly larger on disk (the index on `path` and the `length` column), but startup cost and memory no longer depend on the size of the folder, and an interrupted run keeps every file it finished.

## Error handling

| Situation | Behaviour |
|---|---|
| Bad arguments, missing or nonexistent folder, `--top-k` < 1 | ArgumentParser prints `Error: …` and the usage line, exit code 64 |
| No readable documents | `CLIError`, printed as `Error: …`, exit code 1 |
| Model unavailable | `CLIError`, exit code 1 before indexing, unless `--index-only` |
| A file can't be read or has no text | Counted as unreadable, skipped, indexing continues |
| Spotlight indexing call fails | Error propagates, run stops with exit code 1; files finished before the error stay recorded, the rest are retried next run |
| Spotlight query fails | Treated as an empty result, so the local fallback runs |
| Generation fails (for example a guardrail violation, context overflow, or a Private Cloud Compute network, quota or entitlement error) | `Error: …` on stderr. With `-q` the exit code is 1; in interactive mode the next question still works. |

## Command-line interface

`FMRag` is an `AsyncParsableCommand` from swift-argument-parser and the program's `@main` entry point. Its properties declare the interface (`@Argument directory`, `@Option question`, `@Option model`, `@Option topK`, `@Flag rebuild`, `indexOnly`, `verbose`), and their `help:` strings produce `--help`. Argument problems are reported from `validate()` as `ValidationError`, which ArgumentParser turns into exit code 64 with a usage line. Run-time problems are thrown from `run()`, usually as `CLIError`, and exit with code 1.

The directory argument is converted to a standardised file URL by a `transform` closure, which also expands `~`, so a path passed in quotes works the same as an unquoted one. `completion: .directory` makes generated shell completion scripts offer folder names.

The package also uses `unsafeFlags` (see [Why the binary carries an Info.plist](#why-the-binary-carries-an-infoplist)). SwiftPM only allows those in root packages, which is fine for an executable, and has no effect on the ArgumentParser dependency.

## Extension points

**Exclude more folders.** `FileWalker.skippedDirectories` lists the folder names that are never entered. A per-folder ignore file would be read there.

**Support another file type.** Add the extension to `Extractor.textExtensions` if it's plain text, or add a branch in `Extractor.extract` that returns its text. Nothing else needs changing.

**Change passage size.** Set `Chunker.targetSize` and `overlap`. Run with `--rebuild` afterwards, because existing passages aren't re-split.

**Semantic retrieval.** Replace or supplement `SpotlightIndex.search` with vector search, for example `NLContextualEmbedding` over each passage, with the vectors kept in the store, and merge the candidates before BM25. Letting the model run its own Spotlight searches was considered and rejected; see [No model-driven Spotlight search](#no-model-driven-spotlight-search).

**Follow-up questions.** Before retrieval, ask the model to rewrite the new question as a standalone question using the previous question and answer, then run the normal pipeline on the rewritten question.

**Query expansion.** Ask the model for synonyms of the search terms with a `@Generable` struct and add them to the terms. This helps when the user's words differ from the documents'.

**Add an option.** Add an `@Option` or `@Flag` property to `FMRag` with a `help:` text, check it in `validate()` if needed, and update the README's options table.

**Delete an index.** Add a `--forget` flag that calls `SpotlightIndex.deleteAll()` and removes the store database (with its `-wal` and `-shm` files).
