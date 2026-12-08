# fm-rag

Ask questions about a folder of documents and get answers with sources. By default everything runs on your Mac: Core Spotlight does the retrieval and Apple's on-device foundation model writes the answer, and nothing is sent to a server. Optionally, `--model private-cloud` uses Apple's larger server model on [Private Cloud Compute](#private-cloud-compute).

```
$ fm-rag ~/Documents/handbook -q "How many vacation days do I get?"
Indexing /Users/me/Documents/handbook …
Index ready in 0.4s: 42 files (0 new, 1 changed, 0 removed, 41 unchanged, 0 unreadable), 318 passages.
Employees get 25 days of paid vacation per year. Unused days can be carried over until March 31 [1].

Sources:
  [1] policies/vacation.md, part 1
```

## Contents

- [Requirements](#requirements)
- [Installation](#installation)
- [Usage](#usage)
- [Options](#options)
- [Supported files](#supported-files)
- [Private Cloud Compute](#private-cloud-compute)
- [How it works](#how-it-works)
- [Where data is stored](#where-data-is-stored)
- [Writing good questions](#writing-good-questions)
- [Troubleshooting](#troubleshooting)
- [Limitations](#limitations)
- [Shell completion](#shell-completion)
- [Development](#development)

## Requirements

- macOS 27 or later on Apple silicon
- Apple Intelligence turned on (System Settings → Apple Intelligence & Siri), with the model downloaded
- Swift 6.2 or later (Xcode or the Command Line Tools) to build

## Installation

```sh
git clone <this repository> fm-rag-cli
cd fm-rag-cli
swift build -c release
```

The binary is `.build/release/fm-rag`. To call it from anywhere, copy it onto your `PATH`:

```sh
cp .build/release/fm-rag /usr/local/bin/
```

The binary has an Info.plist linked into it, so you can copy it anywhere and it still works. See [Why the binary carries an Info.plist](docs/ARCHITECTURE.md#why-the-binary-carries-an-infoplist).

## Usage

```sh
fm-rag <directory> [options]
```

Every run does two things:

1. **Updates the index** for `<directory>`. The first run reads every supported file. Later runs only reread files that were added, changed or deleted, so they usually take well under a second.
2. **Answers questions**, either one question given with `-q` or interactively.

### Interactive mode

```sh
fm-rag ~/Documents/handbook
```

```
Ask a question about your documents (empty line or Ctrl-D to quit).

> Who approves travel expenses?
Travel expenses are approved by your team lead; amounts above CHF 2,000 also need the CFO [1][2].

Sources:
  [1] finance/expenses.md, part 2
  [2] finance/approval-matrix.pdf, part 1

>
```

An empty line or Ctrl-D quits. Each question is answered on its own, so a follow-up like "and for trainees?" won't work. Ask the full question instead. See [Limitations](#limitations).

### One question

```sh
fm-rag ~/Documents/handbook -q "What is the backup retention period?"
```

The answer goes to stdout. Progress messages and errors go to stderr, so you can pipe or capture just the answer:

```sh
fm-rag ~/notes -q "Summarise the Q3 goals" 2>/dev/null > answer.txt
```

Errors are printed as `Error: <message>` on stderr. The exit codes are:

| Code | Meaning |
|---|---|
| `0` | Success |
| `1` | Runtime error, such as an unavailable model or no readable documents |
| `64` | Usage error, such as a missing or nonexistent directory, an unknown option or `--top-k 0`. The usage line is printed too. |

### Index only

To prepare the index without asking anything, for example in a scheduled job:

```sh
fm-rag ~/Documents/handbook --index-only
```

This works even when the language model is unavailable.

### See what was retrieved

Add `-v` to print each indexed file, the search terms taken from your question, whether the passages came from Spotlight or the local fallback, and the relevance score of each source:

```
search terms: long, database, backups, backup, kept, keep — via Spotlight, 1 passages
Database backups are kept for 30 days [1].

Sources:
  [1] sub/servers.txt, part 1  (score 1.12)
```

If an answer looks wrong, check here first whether the right passages were found.

## Options

| Option | Default | Description |
|---|---|---|
| `<directory>` | required | Folder to index and ask about. `~` is expanded. |
| `-q`, `--question <text>` | — | Answer this question and exit. Without it, fm-rag asks interactively. |
| `-m`, `--model <model>` | `on-device` | Model that writes the answers: `on-device`, or `private-cloud` for Apple's server model. See [Private Cloud Compute](#private-cloud-compute). |
| `-k`, `--top-k <n>` | `6` on-device, `15` private-cloud | Most passages to retrieve per question. Only as many as fit the model's context window are used, so with the on-device model raising it past about 6–8 rarely helps. |
| `--rebuild` | off | Delete this folder's index and build it again from scratch. |
| `--index-only` | off | Update the index, then exit without asking anything. |
| `-v`, `--verbose` | off | Show indexed files, search terms, the retrieval source and scores. |
| `-h`, `--help` | — | Show help. |

## Supported files

| Kind | Extensions | How text is read |
|---|---|---|
| Plain text and Markdown | `txt md markdown rst org adoc tex log` | Read directly; the encoding is detected, with Latin-1 as the fallback |
| Data and config | `csv tsv json yaml yml toml xml ini cfg conf` | Read directly |
| Source code | `swift py js ts tsx jsx java kt c h m mm cpp hpp cs go rs rb php sh zsh sql css scss vue svelte` | Read directly |
| PDF | `pdf` | PDFKit (text layer only, no OCR) |
| Rich documents | `rtf rtfd doc docx odt html htm webarchive` | `NSAttributedString` |
| Anything else the system types as text | — | Read directly |

These are skipped:

- Hidden files and folders, meaning anything starting with `.`
- The contents of packages such as `.app` or `.pages` bundles
- Build and dependency folders: `node_modules`, `.build`, `build`, `DerivedData`, `Pods`, `.git`, `.svn`, `venv`, `.venv`, `__pycache__`
- Files that have no text, such as scanned PDFs without a text layer. These count as "unreadable" in the index summary.

Pages, Numbers and Keynote files are packages and aren't read. Export them to PDF or Word first.

## Private Cloud Compute

```sh
fm-rag ~/Documents/handbook --model private-cloud -q "Compare the travel and expense policies"
```

`--model private-cloud` sends each question to Apple's larger server model on Private Cloud Compute (`PrivateCloudComputeLanguageModel`, macOS 27). Compared with the on-device model:

| | `on-device` | `private-cloud` |
|---|---|---|
| Where the answer is generated | On your Mac | Apple's Private Cloud Compute servers |
| What leaves your Mac | Nothing | The question and the retrieved passages (never the whole folder) |
| Context window | A few thousand tokens | Larger, reported by the service |
| Passages per question (default) | 6 | 15 |
| Needs a network connection | No | Yes |
| Limits | None | A usage quota set by Apple |
| Needs a special entitlement | No | Yes, see below |

Indexing and retrieval are identical for both models and always run locally. When the cloud model is used, fm-rag says so on stderr before it starts.

### The entitlement requirement

Apple only lets apps that hold the **managed entitlement `com.apple.developer.private-cloud-compute`** use the cloud model. Without it, as with a plain `swift build`, the request is rejected and fm-rag prints:

```
Error: This binary is not allowed to use Private Cloud Compute. Apple requires the managed entitlement …
```

To use the option you need to:

1. **Request the entitlement** for your Apple Developer team from Apple and wait for approval.
2. **Create a provisioning profile** that includes it for the bundle ID `li.kausch.fm-rag` (from `Support/Info.plist`; change it there if you use your own).
3. **Sign the binary** with your Developer ID and `Support/fm-rag.entitlements`:
   ```sh
   swift build -c release
   codesign --force --options runtime --sign "Developer ID Application: <Your Team>" \
     --entitlements Support/fm-rag.entitlements .build/release/fm-rag
   ```

Restricted entitlements are validated against a provisioning profile, and a bare command-line binary has nowhere to embed one. In practice you may have to ship fm-rag inside an app bundle (`fm-rag.app/Contents/MacOS/fm-rag` with `Contents/embedded.provisionprofile`) and run it from there. This setup hasn't been tested yet. Signing with an entitlement your team hasn't been granted makes the binary fail to launch.

### Other cloud errors

| Message | Meaning |
|---|---|
| `The Private Cloud Compute model is unavailable: deviceNotEligible / systemNotReady` | This Mac can't use it, or Apple Intelligence isn't set up yet. |
| `The Private Cloud Compute usage limit is reached; it resets …` | Your quota is used up. fm-rag checks this before starting and when a request is refused. |
| `Note: you are approaching the Private Cloud Compute usage limit.` | A warning only; the run continues. |
| `Could not reach Private Cloud Compute` | No network connection. |
| `Private Cloud Compute is temporarily unavailable` | The service is down or busy. Try again later. |

In all these cases `--model on-device` still works.

## How it works

![fm-rag architecture: the index path writes a per-folder Spotlight index and a store; the ask path searches them and asks the language model](docs/images/architecture.svg)

1. **Indexing.** Each file's text is split into passages of about 1,000 characters. Each passage overlaps the previous one by about 150 characters, so a sentence on a boundary isn't lost. Every passage goes into a private Core Spotlight index that belongs to this folder, and its text goes into a small SQLite database, the store. The store also remembers each file's date and size, so the next run reindexes only changed files.
2. **Retrieval.** The question is reduced to its content words plus their dictionary forms: "backups" also searches for "backup". Common English and German words such as "the" or "und" are dropped. Spotlight finds passages that contain any of these words, ignoring case and accents; their text is read from the store, and BM25, a standard relevance formula, ranks them. Right after indexing, when Spotlight may not have caught up yet, fm-rag searches the store directly instead.
3. **Answering.** The best passages go into the prompt, as many as fit the selected model's context window. The model is called once per question, in a new session, without tools. It is told to answer only from the passages, to cite them as `[n]`, to say so when the documents don't cover the question, and to reply in the language of the question.

![How a question is answered, in six steps from the question to the answer with sources](docs/images/ask-flow.svg)

More detail:

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): the architecture in Markdown.
- [docs/fm-rag-architecture.pdf](docs/fm-rag-architecture.pdf): the full architecture document with diagrams (LaTeX source: [docs/fm-rag-architecture.tex](docs/fm-rag-architecture.tex)).

## Where data is stored

Each folder gets its own index, identified by a short hash of its absolute path:

| What | Where |
|---|---|
| Spotlight index | Core Spotlight index named `fm-rag-<hash>`, written under the tool's bundle identifier `li.kausch.fm-rag` |
| Local store: indexed files (dates and sizes) and passage text, in an SQLite database | `~/Library/Application Support/fm-rag/<hash>.sqlite` (plus `-wal` and `-shm` files) |

Your documents are never modified.

Earlier versions kept the store in `<hash>.json` files. They are no longer read; fm-rag indexes each folder once more, and you can delete the old `.json` files.

The index follows the folder's path. If you move or rename the folder, fm-rag treats it as a new folder and indexes it again. The old index stays behind until you clean it up.

**To reset a folder**, run `fm-rag <directory> --rebuild`.

**To remove all fm-rag data**, first empty the Spotlight index of each folder you still have: delete or move its documents, then run `fm-rag <directory> --index-only`, which removes the entries for files that are gone. Then delete `~/Library/Application Support/fm-rag/`. fm-rag has no command that deletes an index outright yet.

## Writing good questions

Retrieval is keyword-based, so the words in your question have to appear in the documents.

- **Use the documents' terms.** If the policy says "annual leave", ask about "annual leave", not "PTO".
- **Ask in the documents' language.** A German question finds German text. It won't find the English translation of the same words.
- **Be specific.** "What's the retention period for production database backups?" works better than "Tell me about backups".
- **Ask one thing at a time.** The model sees only a few passages per question, so a broad "summarise everything" gets a partial answer.
- **Restate the context.** Each question stands alone, so "and staging?" needs to be "How long are staging backups kept?".

## Troubleshooting

**"The on-device foundation model is unavailable: …"**
- `deviceNotEligible`: this Mac can't run Apple Intelligence.
- `appleIntelligenceNotEnabled`: turn it on in System Settings → Apple Intelligence & Siri.
- `modelNotReady`: the model is still downloading. Try again later.

`--index-only` works in all of these cases.

**"No readable documents found"**
None of the files had text that could be read. Check that the files have [supported extensions](#supported-files), aren't hidden, and aren't scanned PDFs.

**The answer says the documents don't cover something they do cover**
Run the same question with `-v`:
- If the right file isn't in the sources, rephrase the question with words that appear in that file.
- If it's there but you see `via local fallback`, Spotlight hadn't finished indexing yet. The answer still came from your documents. The next run uses Spotlight.

**The answer is wrong even though the right source is listed**
The on-device model is small and sometimes misreads or mixes up passages. Read the cited passage to confirm, and treat answers as pointers to the sources, not as the final word.

**A changed file isn't picked up**
Changes are detected by modification date and size. Tools that keep both the same, such as some sync clients, can hide a change. Run `--rebuild`.

**Indexing errors from Core Spotlight**
Make sure you're running a binary built from this package. A binary built without the linked `Support/Info.plist` has no bundle identifier, and Core Spotlight refuses it.

## Limitations

- **No conversation memory.** Each question starts a new model session, because the on-device context window (a few thousand tokens) fills up quickly with passages.
- **Keyword retrieval only.** Synonyms and paraphrases don't match. There are no embeddings and no semantic search.
- **Small context.** Only a handful of passages reach the model, so questions that need the whole corpus, like "list every project mentioned", get incomplete answers.
- **No OCR.** Images and scanned PDFs are skipped.
- **One folder per run.** To search several folders, put them under a common parent folder.
- **The model can be wrong.** It sometimes attributes a fact to the wrong context. Check the cited sources.

## Shell completion

ArgumentParser can generate completion scripts. For zsh:

```sh
mkdir -p ~/.zsh/completion
fm-rag --generate-completion-script zsh > ~/.zsh/completion/_fm-rag
# in ~/.zshrc, before compinit:  fpath=(~/.zsh/completion $fpath)
```

`bash` and `fish` work the same way. The `<directory>` argument completes folder names.

## Development

```sh
swift build                                   # debug build
.build/debug/fm-rag ./SomeFolder -v           # run
swift build -c release                        # optimised build
swift test                                    # unit tests (Swift Testing)
```

The only dependency is [swift-argument-parser](https://github.com/apple/swift-argument-parser), which handles parsing, `--help` and shell completion. The first `swift build` fetches it, and `Package.resolved` pins the version. The code is in `Sources/fm-rag/`, one folder per layer:

| File | Responsibility |
|---|---|
| `FMRag.swift` | `@main` command: options (ArgumentParser), validation, the index-then-ask flow, interactive mode |
| **`indexing/`** | **Index path: folder → passages in Spotlight and the store** |
| `FileWalker.swift` | Lists the readable documents in the folder |
| `Extractor.swift` | Reads text from each supported file type |
| `Chunker.swift` | Splits text into overlapping passages with `NLTokenizer` (paragraphs, sentences, words) |
| `Indexer.swift` | Detects changes, keeps the Spotlight index and the store in sync |
| **`ask/`** | **Ask path: question → passages → answer** |
| `Retriever.swift` | Extracts search terms, queries Spotlight, ranks with BM25 |
| `Answerer.swift` | Fits passages into the context window, prompts the model, streams the answer |
| **`model/`** | **Where passages live** |
| `SpotlightIndex.swift` | Adds, deletes and queries the folder's Core Spotlight index |
| `Store.swift` | Indexed files (dates and sizes) and passage text per folder, in SQLite |
| **`util/`** | **Helpers without fm-rag knowledge** |
| `SQLiteDatabase.swift` | Small wrapper around the system SQLite library, used by `Store` |
| `Console.swift` | `log` to stderr and `CLIError` |

Every type and method has a short doc comment; Xcode shows them in Quick Help (⌥-click).

Tests live in `Tests/fm-ragTests/` (Swift Testing):

- `ChunkerTests.swift` checks passage size, verbatim slices, order and progress, paragraph, sentence and word boundaries (Markdown lists, Windows line endings, abbreviations such as "Dr." and German "z. B.", Japanese text without spaces), hard cuts, overlap and custom parameters.
- `ExtractorTests.swift` checks which extensions are supported (including `UTType` fallbacks and case), UTF-8, UTF-16 and Latin-1 text, trimming, empty and missing files, Word, OpenDocument, RTF and HTML documents, PDFs with and without a text layer, and mislabelled files.
- `FileWalkerTests.swift` checks filtering, nested and relative paths, sort order, special characters in names, hidden files, skipped build folders, packages, and root paths with a trailing slash, `..` or a symlink.
- `StoreTests.swift` checks the folder ID (pinned value, format, equivalent paths, symlinks), the database location, opening, reopening and foreign or corrupt databases, file records with exact dates, atomic replace, removal, passage lookup by ID (including batches over SQLite's parameter limit), average length, text round trips and the fallback term search. It uses in-memory databases or a temporary directory, never Application Support.
- `SQLiteDatabaseTests.swift` checks binding and reading every value type, statement reuse, scalars, commit and rollback, SQL injection safety and error messages.

If `swift test` fails with *"plugin for module 'TestingMacros' not found"*, the Command Line Tools toolchain is selected. Run the tests with Xcode's toolchain instead: `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test`, or switch for good with `sudo xcode-select -s /Applications/Xcode.app`.

[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) covers the design decisions, data formats and extension points.
