import Foundation

/// A progress line on stdout that grows by one dot while the CLI is busy, such as while
/// indexing: `Indexing ~/Documents …....`
///
/// ## Overview
///
/// ``start(_:)`` prints the message and then adds a dot every half second. ``stop()`` ends
/// the line, so the next output starts on a line of its own.
///
/// It returns `nil` when stdout is not a terminal (piped or redirected). Stdout otherwise
/// carries only answers, so a pipe such as `fm-rag … -q "…" > answer.txt` stays clean; the
/// caller logs a plain line on stderr instead. Nothing else may write to the terminal while it
/// runs, or the lines interleave; the CLI therefore doesn't use it with `--verbose`, where the
/// indexer logs each file.
///
/// The dots are written in a detached task, so they keep coming while the indexer works on
/// other threads of the cooperative pool. They are written unbuffered, so each appears at once.
struct Spinner {
    private let task: Task<Void, Never>

    private init(task: Task<Void, Never>) { self.task = task }

    /// Prints the message and starts adding dots, if stdout is a terminal.
    ///
    /// - Returns: The running progress line, or `nil` when stdout is not a terminal.
    static func start(_ message: String) -> Spinner? {
        guard isatty(STDOUT_FILENO) == 1 else { return nil }
        let task = Task.detached {
            writeStdout(message)
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled { writeStdout(".") }
            }
            writeStdout("\n")
        }
        return Spinner(task: task)
    }

    /// Stops adding dots and waits until the line is ended.
    func stop() async {
        task.cancel()
        await task.value
    }
}

/// Writes text to stdout immediately, without a newline.
private func writeStdout(_ text: String) {
    FileHandle.standardOutput.write(Data(text.utf8))
}
