<p align="center"><img src="docs/images/banner.svg" alt="fm-rag — Private, cited answers from your documents on macOS" width="100%"></p>

# fm-rag

Ask questions about a folder of documents and get answers with sources, on your Mac, using Apple's Foundation Models.

Building a RAG (retrieval-augmented generation) setup usually means uploading your documents to a cloud service, creating embeddings there and paying for a subscription or API usage. fm-rag makes that step unnecessary: start `fm-rag`, give it the path to your project documentation, and ask.

- **Your documents stay on your Mac.** Nothing is uploaded; the index is built locally.
- **No subscription, no API key.** Answers come from Apple's on-device foundation model, which is part of macOS.
- **No extra search infrastructure.** Spotlight, built into macOS, does the information retrieval.

For example:

```
$ fm-rag ~/Documents/handbook -q "How many vacation days do I get?"
Indexing /Users/me/Documents/handbook …
Index ready in 0.4s: 42 files (0 new, 1 changed, 0 removed, 41 unchanged, 0 unreadable), 318 passages.
Employees get 25 days of paid vacation per year. Unused days can be carried over until March 31 [1].

Sources:
  [1] policies/vacation.md, part 1
```

## Features

- **Cited answers.** Every answer marks its sources as `[1]`, `[2]` and lists file and part.
- **Zero setup.** One command and a folder path; the index is built on the first run.
- **Fast reruns.** Only new, changed and deleted files are reindexed, usually in under a second.
- **Your formats.** Markdown, plain text, code, PDF, Word, RTF, OpenDocument and HTML.
- **Clean passages.** Text is split at paragraph and sentence boundaries, in any language.
- **Spotlight + BM25.** Spotlight finds the candidates, BM25 ranks them.
- **Large document collections.** Tested with 10,000 documents or code files: the store opens in about 1 ms, finding the passages for a question takes about 0.03 s, and memory stays small because passages live in SQLite and are read on demand.
- **Scriptable.** `-q` prints just the answer to stdout; without it, ask interactively.
- **Optional larger model.** `--model private-cloud` uses Apple's Private Cloud Compute (requires an entitlement from Apple).

## Requirements

- macOS 27 or later on Apple silicon
- Apple Intelligence turned on, with the model downloaded
- Swift 6.2 or later to build

## Installation

```sh
git clone https://github.com/tkausch/fm-rag-cli.git
cd fm-rag-cli
swift build -c release
cp .build/release/fm-rag /usr/local/bin/
```

## Usage

```sh
fm-rag ~/Documents/handbook                       # ask interactively (empty line quits)
fm-rag ~/Documents/handbook -q "Who approves travel expenses?"
fm-rag ~/Documents/handbook --index-only          # only update the index
fm-rag ~/Documents/handbook -v -q "…"             # show search terms and scores
```

| Option | Description |
|---|---|
| `-q`, `--question <text>` | Answer one question and exit |
| `-m`, `--model <model>` | `on-device` (default) or `private-cloud` |
| `-k`, `--top-k <n>` | Most passages per question (default 6 on-device, 15 private-cloud) |
| `--rebuild` | Rebuild the folder's index from scratch |
| `--index-only` | Update the index, then exit |
| `-v`, `--verbose` | Show indexed files, search terms and scores |

Answers go to stdout, progress and errors to stderr. Exit codes: `0` success, `1` runtime error, `64` usage error.

**Tip:** search is keyword-based, so use the words your documents use.

## Data

Your documents are never modified. Per folder, fm-rag keeps a Core Spotlight index and a store at `~/Library/Application Support/fm-rag/<hash>.sqlite`. To start over, run with `--rebuild`.

## Development

```sh
swift build
swift test      # if it fails with "TestingMacros not found": DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

The architecture is described in [docs/fm-rag-architecture.pdf](docs/fm-rag-architecture.pdf) (source: [docs/fm-rag-architecture.tex](docs/fm-rag-architecture.tex)).

## Author and license

Written by Thomas Kausch. Licensed under the [GNU General Public License v3.0](LICENSE).
