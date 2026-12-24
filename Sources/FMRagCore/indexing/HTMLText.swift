import Foundation

/// Turns HTML and Safari web archives into plain text without AppKit or WebKit.
///
/// ## Overview
///
/// On the Mac, `NSAttributedString` reads HTML. On iOS it uses WebKit, which only works on the
/// main thread and may load images from the network. Indexing runs off the main thread and
/// must never use the network, so ``Extractor`` uses this type on iOS instead.
///
/// It is a small scanner, not an HTML parser: it drops tags, comments, scripts, styles and the
/// title, starts a new line at block elements, collapses white space outside `pre`, and
/// decodes character references. It never fails; broken HTML gives slightly untidy text,
/// which is good enough to search and cite.
///
/// The code is compiled on both platforms so that the tests can run on the Mac.
enum HTMLText {
    /// The text of an HTML file.
    ///
    /// - Parameters:
    ///   - data: The file's bytes.
    ///   - encodingName: The encoding's IANA name if it is known from elsewhere. Otherwise the
    ///     byte order mark, UTF-8 and the page's own `charset` are tried in this order.
    static func text(from data: Data, encodingName: String? = nil) -> String {
        text(from: decode(data, encodingName: encodingName))
    }

    /// The text of a `.webarchive` file's main page, or `nil` if it has none.
    static func webarchive(_ data: Data) -> String? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let page = plist["WebMainResource"] as? [String: Any],
              let content = page["WebResourceData"] as? Data else { return nil }
        let encodingName = page["WebResourceTextEncodingName"] as? String
        if page["WebResourceMIMEType"] as? String == "text/plain" { return decode(content, encodingName: encodingName) }
        return text(from: content, encodingName: encodingName)
    }

    /// The text of `html`, one line per block element.
    static func text(from html: String) -> String {
        var scanner = Scanner(html)
        return scanner.run()
    }

    // MARK: - Encoding

    private static func decode(_ data: Data, encodingName: String?) -> String {
        if let encodingName, let encoding = encoding(named: encodingName),
           let text = String(data: data, encoding: encoding) { return text }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]),
           let text = String(data: data, encoding: .utf16) { return text }
        if let text = String(data: data, encoding: .utf8) { return text }
        // The page declares its encoding near the start, in ASCII.
        let start = String(decoding: data.prefix(2048), as: UTF8.self)
        if let match = start.firstMatch(of: /(?i)charset\s*=\s*["']?([A-Za-z0-9_:.\-]+)/),
           let encoding = encoding(named: String(match.1)),
           let text = String(data: data, encoding: encoding) { return text }
        // Latin-1 accepts any bytes.
        return String(data: data, encoding: .isoLatin1) ?? ""
    }

    private static func encoding(named name: String) -> String.Encoding? {
        let encoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard encoding != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
    }

    // MARK: - Tables

    /// Elements that start and end a line.
    private static let blocks: Set<String> = [
        "address", "article", "aside", "blockquote", "body", "caption", "dd", "details", "div", "dl", "dt",
        "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header",
        "hr", "li", "main", "nav", "ol", "p", "pre", "section", "summary", "table", "tr", "ul",
    ]
    /// Elements whose content isn't part of the page's text.
    private static let hidden: Set<String> = ["script", "style", "title", "template", "noscript", "svg"]

    /// The names of U+00A0 to U+00FF, in order.
    private static let latin1Names = """
        nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr deg plusmn sup2 sup3 \
        acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 iquest Agrave Aacute Acirc Atilde Auml \
        Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute Icirc Iuml ETH Ntilde Ograve Oacute Ocirc Otilde \
        Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig agrave aacute acirc atilde auml aring aelig \
        ccedil egrave eacute ecirc euml igrave iacute icirc iuml eth ntilde ograve oacute ocirc otilde ouml divide \
        oslash ugrave uacute ucirc uuml yacute thorn yuml
        """

    /// Named character references: the basic ones, Latin-1 and common typography. Others stay
    /// in the text as written.
    private static let references: [String: UInt32] = {
        var table: [String: UInt32] = [
            "amp": 0x26, "lt": 0x3C, "gt": 0x3E, "quot": 0x22, "apos": 0x27,
            "OElig": 0x152, "oelig": 0x153, "Scaron": 0x160, "scaron": 0x161, "Yuml": 0x178,
            "ensp": 0x2002, "emsp": 0x2003, "thinsp": 0x2009, "ndash": 0x2013, "mdash": 0x2014,
            "lsquo": 0x2018, "rsquo": 0x2019, "sbquo": 0x201A, "ldquo": 0x201C, "rdquo": 0x201D, "bdquo": 0x201E,
            "dagger": 0x2020, "bull": 0x2022, "hellip": 0x2026, "permil": 0x2030, "lsaquo": 0x2039,
            "rsaquo": 0x203A, "euro": 0x20AC, "trade": 0x2122, "larr": 0x2190, "rarr": 0x2192,
            "minus": 0x2212, "asymp": 0x2248, "ne": 0x2260, "le": 0x2264, "ge": 0x2265, "check": 0x2713,
        ]
        for (index, name) in latin1Names.split(separator: " ").enumerated() {
            table[String(name)] = 0xA0 + UInt32(index)
        }
        return table
    }()

    // MARK: - Scanning

    /// Walks once over the UTF-8 bytes of a page and collects its text.
    ///
    /// ## Overview
    ///
    /// Everything HTML treats as syntax is ASCII, and no byte of a multi-byte UTF-8 character
    /// is, so bytes can be compared directly.
    private struct Scanner {
        private let input: [UInt8]
        private var position = 0
        private var output: [UInt8] = []
        /// How many `pre` elements the position is inside of; white space is kept there.
        private var preDepth = 0

        init(_ html: String) {
            input = Array(html.utf8)
            output.reserveCapacity(input.count / 2)
        }

        mutating func run() -> String {
            while position < input.count {
                switch input[position] {
                case UInt8(ascii: "<"): readMarkup()
                case UInt8(ascii: "&"): readReference()
                case let byte: append(byte); position += 1
                }
            }
            return String(decoding: output, as: UTF8.self)
        }

        /// Adds one byte of text; outside `pre`, white space becomes one space.
        private mutating func append(_ byte: UInt8) {
            guard preDepth == 0, Self.isSpace(byte) else { output.append(byte); return }
            if let last = output.last, !Self.isSpace(last) { output.append(UInt8(ascii: " ")) }
        }

        private mutating func startLine() {
            if output.last == UInt8(ascii: " ") { output.removeLast() }
            if let last = output.last, last != UInt8(ascii: "\n") { output.append(UInt8(ascii: "\n")) }
        }

        /// Reads a tag, comment or declaration at `<`. A `<` that starts none is text.
        private mutating func readMarkup() {
            if matches("<!--", at: position) {
                position = find("-->", from: position + 4).map { $0 + 3 } ?? input.count
                return
            }
            guard position + 1 < input.count else { append(input[position]); position += 1; return }
            let next = input[position + 1]
            let isClosing = next == UInt8(ascii: "/")
            guard isClosing || next == UInt8(ascii: "!") || next == UInt8(ascii: "?") || Self.isLetter(next) else {
                append(input[position])
                position += 1
                return
            }

            let nameStart = position + (isClosing ? 2 : 1)
            var nameEnd = nameStart
            while nameEnd < input.count, Self.isLetter(input[nameEnd]) || Self.isDigit(input[nameEnd]) { nameEnd += 1 }
            let name = String(decoding: input[nameStart..<nameEnd], as: UTF8.self).lowercased()
            position = endOfTag(from: nameEnd)

            if !isClosing, HTMLText.hidden.contains(name) {
                let isEmpty = position >= 2 && input[position - 2] == UInt8(ascii: "/")   // <svg … />
                if isEmpty && name == "svg" { return }
                guard let end = find("</" + name, from: position) else { position = input.count; return }
                position = endOfTag(from: end)
                return
            }
            if HTMLText.blocks.contains(name) { startLine() }
            switch name {
            case "br": output.append(UInt8(ascii: "\n"))
            case "td" where isClosing, "th" where isClosing: output.append(UInt8(ascii: "\t"))
            case "pre": preDepth = isClosing ? max(0, preDepth - 1) : preDepth + 1
            default: break
            }
        }

        /// The position after the `>` that ends a tag; a `>` in a quoted attribute doesn't.
        private func endOfTag(from start: Int) -> Int {
            var quote: UInt8?
            var index = start
            while index < input.count {
                let byte = input[index]
                if let open = quote {
                    if byte == open { quote = nil }
                } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                    // A quote only opens a value after "="; elsewhere it is a typo.
                    if index > start, input[index - 1] == UInt8(ascii: "=") || Self.isSpace(input[index - 1]) { quote = byte }
                } else if byte == UInt8(ascii: ">") {
                    return index + 1
                }
                index += 1
            }
            return input.count
        }

        /// Decodes a character reference such as `&amp;`, `&#8211;` or `&#x2013;` at `&`.
        private mutating func readReference() {
            let limit = min(position + 12, input.count)
            guard let end = input[position..<limit].firstIndex(of: UInt8(ascii: ";")) else {
                append(input[position])
                position += 1
                return
            }
            let name = String(decoding: input[position + 1..<end], as: UTF8.self)
            let code: UInt32?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                code = UInt32(name.dropFirst(2), radix: 16)
            } else if name.hasPrefix("#") {
                code = UInt32(name.dropFirst())
            } else {
                code = HTMLText.references[name]
            }
            guard let code, code != 0, let scalar = Unicode.Scalar(code) else {
                append(input[position])
                position += 1
                return
            }
            position = end + 1
            // A soft hyphen would split the word in the full-text index.
            if code == 0xAD { return }
            if code < 0x80 { append(UInt8(code)) } else { output.append(contentsOf: String(Character(scalar)).utf8) }
        }

        // MARK: Bytes

        /// Whether the ASCII `text` is at `index`, ignoring case.
        private func matches(_ text: String, at index: Int) -> Bool {
            let wanted = text.utf8
            guard index + wanted.count <= input.count else { return false }
            return zip(input[index...], wanted).allSatisfy { Self.lowercased($0) == Self.lowercased($1) }
        }

        /// The first position from `start` on where the ASCII `text` is, ignoring case.
        private func find(_ text: String, from start: Int) -> Int? {
            guard let first = text.utf8.first else { return nil }
            var index = start
            while index < input.count {
                if input[index] == first, matches(text, at: index) { return index }
                index += 1
            }
            return nil
        }

        private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }
        private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
        private static func isLetter(_ byte: UInt8) -> Bool { (0x61...0x7A).contains(lowercased(byte)) }
        private static func lowercased(_ byte: UInt8) -> UInt8 { (0x41...0x5A).contains(byte) ? byte + 0x20 : byte }
    }
}
