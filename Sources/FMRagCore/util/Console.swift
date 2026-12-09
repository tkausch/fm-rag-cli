import Foundation

/// Writes a progress or diagnostic line to stderr, so stdout carries only answers.
func log(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

/// An error meant for the person using fm-rag, in the command line or the app.
///
/// ## Overview
///
/// Use it for problems the user can fix at run time: an unavailable model, no readable
/// documents, a Private Cloud Compute quota. The CLI prints its ``description`` as
/// `Error: <description>` and exits with status 1; the app shows it in its window.
/// Write the message as a complete sentence that says what is wrong and, if possible, what
/// to do about it. Errors from system frameworks are shown with their own description.
public struct FMRagError: Error, CustomStringConvertible, LocalizedError {
    /// The message shown to the user.
    public let description: String

    /// The same message, so `localizedDescription` and SwiftUI alerts show it too.
    public var errorDescription: String? { description }

    /// Creates the error with the message to show.
    public init(_ description: String) { self.description = description }
}
