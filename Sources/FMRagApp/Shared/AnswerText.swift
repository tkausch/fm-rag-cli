import SwiftUI

/// Turns the model's answer into styled text with clickable citations.
///
/// ## Overview
///
/// The model often writes inline Markdown such as `**bold**`, so the text is parsed as inline
/// Markdown, keeping its line breaks. While the answer streams in, unfinished Markdown fails
/// to parse or shows its marks; both are fine because the next snapshot replaces it.
///
/// Every citation such as `[2]` or `[1, 3]` becomes a ``CitationLink`` to its first number,
/// drawn in the accent colour. The pattern matches the one `Answerer` uses to find citations.
enum AnswerText {
    static func attributed(_ answer: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var text = (try? AttributedString(markdown: answer, options: options)) ?? AttributedString(answer)
        let plain = String(text.characters)
        for match in plain.matches(of: /\[\s*(\d+)(?:\s*[,;\-–]\s*\d+)*\s*\]/) {
            guard let range = Range(match.range, in: text), let number = Int(match.1) else { continue }
            text[range].link = CitationLink.url(for: number)
            text[range].foregroundColor = .accentColor
            text[range].font = .body.weight(.semibold)
        }
        return text
    }
}

/// The internal URLs that citations in the answer link to.
///
/// ## Overview
///
/// Each app's main view handles these in its `openURL` action, so they never leave the app.
enum CitationLink {
    private static let scheme = "fmrag-citation"

    static func url(for number: Int) -> URL? {
        URL(string: "\(scheme):\(number)")
    }

    /// The citation number in `url`, or `nil` if it isn't a citation link.
    static func number(in url: URL) -> Int? {
        guard url.scheme == scheme else { return nil }
        return Int(url.absoluteString.dropFirst(scheme.count + 1))
    }
}
