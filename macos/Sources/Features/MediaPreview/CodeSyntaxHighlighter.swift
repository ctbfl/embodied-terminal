import AppKit
import JavaScriptCore

@MainActor
enum CodeSyntaxHighlighter {
    static let blockByteLimit = 32 * 1024

    struct Block {
        let source: String
        let language: String
        let location: Int
    }

    struct Tint {
        let range: NSRange
        let color: NSColor
    }

    private static let engine = HighlightJSEngine()
    private static let palette: [CodeToken.Color: NSColor] = [
        .keyword: adaptive(light: 0xB4232B, dark: 0xFF7B72),
        .string: adaptive(light: 0x0A417A, dark: 0xA5D6FF),
        .number: adaptive(light: 0x0550AE, dark: 0x79C0FF),
        .comment: adaptive(light: 0x59636E, dark: 0x9DA7B3),
        .name: adaptive(light: 0x6639A6, dark: 0xD2A8FF),
        .type: adaptive(light: 0x873A08, dark: 0xFFA657),
    ]

    static func tints(for source: String, language: String) async -> [Tint] {
        guard source.utf8.count <= blockByteLimit else { return [] }
        return await engine.tokens(for: source, language: language).compactMap { token in
            palette[token.color].map { Tint(range: token.range, color: $0) }
        }
    }

    private static func adaptive(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255, green: CGFloat((value >> 8) & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: 1)
        }
    }
}

private struct CodeToken: Sendable {
    enum Color: Hashable, Sendable {
        case keyword, string, number, comment, name, type

        init?(_ name: Substring) {
            switch name {
            case "hljs-keyword", "hljs-operator", "hljs-selector-tag", "hljs-literal": self = .keyword
            case "hljs-string", "hljs-regexp", "hljs-template-tag": self = .string
            case "hljs-number", "hljs-symbol", "hljs-bullet": self = .number
            case "hljs-comment", "hljs-quote", "hljs-meta": self = .comment
            case "hljs-title", "hljs-attr", "hljs-property", "hljs-variable", "hljs-name": self = .name
            case "hljs-type", "hljs-built_in", "hljs-class": self = .type
            default: return nil
            }
        }
    }

    let range: NSRange
    let color: Color
}

private actor HighlightJSEngine {
    private lazy var highlighter: JSValue? = {
        guard let url = Bundle.main.url(forResource: "highlight.min", withExtension: "js"),
              let script = try? String(contentsOf: url, encoding: .utf8), let context = JSContext() else { return nil }
        context.evaluateScript(script)
        return context.objectForKeyedSubscript("hljs")
    }()

    func tokens(for source: String, language: String) -> [CodeToken] {
        guard !Task.isCancelled, let highlighter, highlighter.isObject,
              highlighter.invokeMethod("getLanguage", withArguments: [language])?.isObject == true,
              let result = highlighter.invokeMethod("highlight", withArguments: [source, ["language": language, "ignoreIllegals": true]]),
              let html = result.objectForKeyedSubscript("value")?.toString() else { return [] }

        // The library escapes source text and emits span tags. Read their ranges
        // directly so no HTML renderer or document loading is needed.
        let xml = "<code>" + html.replacingOccurrences(of: "\r", with: "&#13;") + "</code>"
        let parser = XMLParser(data: Data(xml.utf8))
        let markup = HighlightMarkup()
        parser.delegate = markup
        guard !Task.isCancelled, parser.parse(), markup.text.utf16.elementsEqual(source.utf16) else { return [] }
        return markup.tokens
    }
}

private final class HighlightMarkup: NSObject, XMLParserDelegate {
    private var colors: [CodeToken.Color?] = []
    private var offset = 0
    private(set) var text = ""
    private(set) var tokens: [CodeToken] = []

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        let color = attributeDict["class"]?.split(separator: " ").lazy.compactMap(CodeToken.Color.init).first
        colors.append(color ?? colors.last ?? nil)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        let length = string.utf16.count
        if let color = colors.last ?? nil {
            if let previous = tokens.last, previous.color == color, NSMaxRange(previous.range) == offset {
                let merged = NSRange(location: previous.range.location, length: previous.range.length + length)
                tokens[tokens.count - 1] = CodeToken(range: merged, color: color)
            } else {
                tokens.append(CodeToken(range: NSRange(location: offset, length: length), color: color))
            }
        }
        offset += length
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = colors.popLast()
    }
}
