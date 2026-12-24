import Foundation
import Testing
@testable import FMRagCore

/// Tests the reader iOS uses for web pages.
@Suite("HTMLText")
struct HTMLTextTests {
    @Test("Tags, title, scripts, styles and comments are left out; blocks are lines")
    func page() {
        let html = """
            <!DOCTYPE html><html><head><title>T</title><style>p > b { color: red }</style>
            <script>if (a < b) { document.write("<p>no</p>") }</script></head>
            <body><h1>Backups</h1><!-- <p>hidden</p> --><p class="a>b">Kept for
              <b>30</b> days.</p><ul><li>daily<li>weekly</ul></body></html>
            """
        #expect(HTMLText.text(from: html).trimmingCharacters(in: .whitespacesAndNewlines)
                == "Backups\nKept for 30 days.\ndaily\nweekly")
    }

    @Test("Text as it is written in the page", arguments: [
        ("a &amp; b &lt;c&gt; &quot;d&quot;", "a & b <c> \"d\""),
        ("Gr&uuml;sse &Eacute; &yuml; &euro;5 &#8211; &#x2713;", "Grüsse É ÿ €5 – ✓"),
        ("AT&T, R&D; &unknown; &#xFFFFFFF;", "AT&T, R&D; &unknown; &#xFFFFFFF;"),
        ("3 < 5 and a<br>b", "3 < 5 and a\nb"),
        ("Bei&shy;spiel 日本語", "Beispiel 日本語"),
        ("<pre>a\n  b</pre>", "a\n  b\n"),
        ("<table><tr><td>a</td><td>b</td></tr><tr><td>c</td></tr></table>", "a\tb\t\nc\t\n"),
        ("<IMG alt='x > y'>text", "text"),
        ("open <b", "open "),
        ("text<", "text<"),
        ("", ""),
    ])
    func fragments(_ html: String, _ text: String) {
        #expect(HTMLText.text(from: html) == text)
    }

    @Test("The encoding is detected, declared in the page or given")
    func encodings() throws {
        let html = "<meta charset=\"windows-1252\"><p>Zoë – 5 €</p>"
        let windows = try #require(html.data(using: .windowsCP1252))
        #expect(HTMLText.text(from: windows) == "Zoë – 5 €\n")
        #expect(HTMLText.text(from: Data("<p>Zoë</p>".utf8)) == "Zoë\n")
        #expect(HTMLText.text(from: try #require("<p>Zoë</p>".data(using: .utf16))) == "Zoë\n")
        #expect(HTMLText.text(from: try #require("<p>Zoë</p>".data(using: .isoLatin1))) == "Zoë\n")
        let greek = try #require("<p>Γειά</p>".data(using: String.Encoding(rawValue:
            CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.isoLatinGreek.rawValue)))))
        #expect(HTMLText.text(from: greek, encodingName: "iso-8859-7") == "Γειά\n")
    }

    @Test("A web archive gives the text of its main page")
    func webarchive() throws {
        let page: [String: Any] = ["WebMainResource": [
            "WebResourceData": Data("<h1>Backups</h1>daily".utf8),
            "WebResourceMIMEType": "text/html", "WebResourceTextEncodingName": "UTF-8",
        ]]
        let data = try PropertyListSerialization.data(fromPropertyList: page, format: .binary, options: 0)
        #expect(HTMLText.webarchive(data) == "Backups\ndaily")
        #expect(HTMLText.webarchive(Data("no archive".utf8)) == nil)
    }
}
