# Architecture

This document explains how fm-rag is built and why. It is meant for anyone changing the code. For usage, see the [README](../README.md).

## Overview

fm-rag is a retrieval-augmented generation (RAG) pipeline that uses only Apple system frameworks:

| Stage | Framework | Type |
|---|---|---|
| Text extraction | PDFKit, AppKit (`NSAttributedString`), Foundation | `TextExtractor` |
| Passage splitting | NaturalLanguage (sentence tokenizer) | `Chunker` |
| Index | Core Spotlight (`CSSearchableIndex`, `CSSearchQuery`) | `SpotlightIndex` |
| Change tracking, passage text | Foundation (JSON), CryptoKit (path hash) | `Store` |
| Query understanding, ranking | NaturalLanguage (lemmas, word tokenizer) | `Retriever` |
| Generation | FoundationModels (`LanguageModelSession` with `SystemLanguageModel` or `PrivateCloudComputeLanguageModel`) | `Answerer` |

Data flow of one run:

```
FMRag.swift (@main AsyncParsableCommand)
  │
  ├─ parse + validate()                    ArgumentParser; directory exists, --top-k > 0
  ├─ Answerer.checkAvailability            fail early if the model can't run
  │
  ├─ Indexer.run ──────────────────────────────────────────────────────────┐
  │    enumerateFiles ─► for each file:                                     │
  │      unchanged (date + size)? ─► skip                                   │
  │      TextExtractor.extract ─► Chunker.chunk ─► SpotlightIndex.add       │
  │      record in Store                                                     │
  │    files gone since last run ─► SpotlightIndex.delete, remove from Store │
  │    Store.save ◄─────────────────────────────────────────────────────────┘
  │
  └─ for each question:
       Retriever.retrieve
         terms(in:) ─► SpotlightIndex.search ─► (empty? use every passage in Store) ─► rank (BM25)
       Answerer.answer
         fit (tokenCount) ─► prompt ─► streamResponse ─► stdout
       print sources
```

## Design decisions

### Spotlight as a candidate filter, BM25 for ranking

`CSSearchQuery` returns matches without a relevance order. fm-rag therefore uses Spotlight only to narrow the corpus to passages that contain at least one search term, capped at 200 candidates (`Retriever.candidateLimit`). It then ranks those candidates itself with Okapi BM25 (`k1 = 1.2`, `b = 0.75`).

- **Prefix matching on both sides.** The Spotlight query uses `"term*"cdw`: prefix match, ignoring case (`c`) and diacritics (`d`), on word boundaries (`w`). BM25 counts a token as a hit when it starts with the term. "index" therefore matches "indexing", and "zurcher" matches "Zürcher".
- **Document frequency comes from the candidate set**, not the whole corpus. This is cheap and good enough, because the candidates are exactly the passages that contain the terms.
- **Average length comes from the whole store**, so length normalisation stays stable from one query to the next.
- **The file path is scored along with the passage text**, so a question naming a file ("what's in the vacation policy?") favours `vacation.md`.

### Local fallback

Core Spotlight indexes in the background. A query sent right after `indexSearchableItems` returns can come back empty. When the Spotlight result is empty, or contains no IDs the store knows, the retriever ranks every passage in the store instead. Verbose mode reports which path was taken (`via Spotlight` or `via local fallback`). With a very large corpus the fallback is slower but still correct.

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

### Passage size

`Chunker` aims for passages of about 1,000 characters, roughly 250–350 tokens, with about 150 characters of overlap:

1. Split on blank lines (paragraphs).
2. Split paragraphs longer than the target into sentences (`NLTokenizer(unit: .sentence)`). A "sentence" still longer than the target, such as minified text, is cut at the target length.
3. Pack pieces into passages until the next piece would exceed the target.
4. Start the next passage with the last ~150 characters of the previous one, trimmed to start on a word.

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
- the store file: `~/Library/Application Support/fm-rag/<id>.json`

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

### Store (`<id>.json`)

```json
{
  "root": "/Users/me/Documents/handbook",
  "files": {
    "policies/vacation.md": {
      "modified": 786543210.0,
      "size": 412,
      "chunkIDs": ["3fa1…:policies/vacation.md#0"]
    }
  },
  "chunks": {
    "3fa1…:policies/vacation.md#0": {
      "path": "policies/vacation.md",
      "ordinal": 0,
      "text": "# Vacation policy\n\nEmployees at Acme get 25 days…"
    }
  }
}
```

- `modified` uses `JSONEncoder`'s default date encoding: seconds since 1 January 2001.
- A file counts as unchanged when both `modified` and `size` match. Otherwise all of its old passages are deleted from Spotlight and the store before the new ones are added.
- If `root` doesn't match the folder, which only happens on a hash collision, or the JSON can't be decoded, the store starts empty. Spotlight entries left over from before then stay until `--rebuild`.

## Error handling

| Situation | Behaviour |
|---|---|
| Bad arguments, missing or nonexistent folder, `--top-k` < 1 | ArgumentParser prints `Error: …` and the usage line, exit code 64 |
| No readable documents | `CLIError`, printed as `Error: …`, exit code 1 |
| Model unavailable | `CLIError`, exit code 1 before indexing, unless `--index-only` |
| A file can't be read or has no text | Counted as unreadable, skipped, indexing continues |
| Spotlight indexing call fails | Error propagates, run stops with exit code 1, store not saved |
| Spotlight query fails | Treated as an empty result, so the local fallback runs |
| Generation fails (for example a guardrail violation, context overflow, or a Private Cloud Compute network, quota or entitlement error) | `Error: …` on stderr. With `-q` the exit code is 1; in interactive mode the next question still works. |

## Command-line interface

`FMRag` is an `AsyncParsableCommand` from swift-argument-parser and the program's `@main` entry point. Its properties declare the interface (`@Argument directory`, `@Option question`, `@Option topK`, `@Flag rebuild`, `indexOnly`, `verbose`), and their `help:` strings produce `--help`. Argument problems are reported from `validate()` as `ValidationError`, which ArgumentParser turns into exit code 64 with a usage line. Run-time problems are thrown from `run()`, usually as `CLIError`, and exit with code 1.

The directory argument is converted to a standardised file URL by a `transform` closure, which also expands `~`, so a path passed in quotes works the same as an unquoted one. `completion: .directory` makes generated shell completion scripts offer folder names.

The package also uses `unsafeFlags` (see [Why the binary carries an Info.plist](#why-the-binary-carries-an-infoplist)). SwiftPM only allows those in root packages, which is fine for an executable, and has no effect on the ArgumentParser dependency.

## Extension points

**Support another file type.** Add the extension to `TextExtractor.textExtensions` if it's plain text, or add a branch in `TextExtractor.extract` that returns its text. Nothing else needs changing.

**Change passage size.** Set `Chunker.targetSize` and `overlap`. Run with `--rebuild` afterwards, because existing passages aren't re-split.

**Semantic retrieval.** Replace or supplement `SpotlightIndex.search` with vector search, for example `NLContextualEmbedding` over each passage, with the vectors kept in the store, and merge the candidates before BM25. Alternatively, the macOS 27 SDK's `SpotlightSearchTool` (`_CoreSpotlight_FoundationModels`) can be given to a `LanguageModelSession` as a tool, so the model writes its own Spotlight queries. That trades the predictable pipeline for agentic, multi-step search.

**Follow-up questions.** Before retrieval, ask the model to rewrite the new question as a standalone question using the previous question and answer, then run the normal pipeline on the rewritten question.

**Query expansion.** Ask the model for synonyms of the search terms with a `@Generable` struct and add them to the terms. This helps when the user's words differ from the documents'.

**Add an option.** Add an `@Option` or `@Flag` property to `FMRag` with a `help:` text, check it in `validate()` if needed, and update the README's options table.

**Delete an index.** Add a `--forget` flag that calls `SpotlightIndex.deleteAll()` and removes the store file.
