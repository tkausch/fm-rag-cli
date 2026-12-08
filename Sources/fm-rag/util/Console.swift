import Foundation

/// Writes a progress or error line to stderr, so stdout carries only answers.
func log(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

/// An error meant for the person at the terminal.
///
/// Thrown from ``FMRag/run()``, its ``description`` is printed to standard error as
/// `Error: <description>` by ArgumentParser, after which the process exits with status 1. Use it for problems the user
/// can fix at run time: an unavailable model, no readable documents. Problems with the
/// arguments themselves belong in ``FMRag/validate()`` as `ValidationError`s instead.
/// Write the message as a complete sentence that says what is wrong and, if possible, what
/// to do about it. Errors from system frameworks are printed with their own description.
struct CLIError: Error, CustomStringConvertible {
    /// The message shown after `Error: `.
    let description: String

    /// Creates the error with the message to show.
    init(_ description: String) { self.description = description }
}
