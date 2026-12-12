import Foundation

/// A downloaded Markdown file lives in a scratch folder. References belong to
/// the original document, including when they point to an absolute remote path.
enum MarkdownMediaSource: Hashable, Sendable {
    case local(URL)
    case remote(SSHFileTransfer.Source, String)
    case web(URL)
    case embedded(URL)

    static func resolve(_ url: URL, in origin: MarkdownPreviewDocument.Origin?) -> Self? {
        let scheme = url.scheme?.lowercased()
        guard url.user == nil, url.password == nil else { return nil }
        if scheme == "https" || scheme == "http" {
            guard let host = url.host, !host.isEmpty else { return nil }
            return .web(url)
        }
        if scheme == "data" {
            guard url.absoluteString.prefix(11).lowercased() == "data:image/" else { return nil }
            return .embedded(url)
        }
        guard scheme == nil || scheme == "file", let origin,
              url.host == nil || url.host == "" || (scheme == "file" && url.host?.lowercased() == "localhost"),
              url.port == nil, !url.absoluteString.hasPrefix("//"),
              let path = url.path(percentEncoded: true).removingPercentEncoding,
              !path.isEmpty, !path.hasPrefix("//"), !path.hasSuffix("/"), path.utf8.count <= 4096,
              path.rangeOfCharacter(from: .controlCharacters) == nil,
              scheme == nil || path.hasPrefix("/") else { return nil }
        switch origin {
        case let .local(document):
            let name = path.hasPrefix("~/") ? (path as NSString).expandingTildeInPath : path
            return .local(URL(fileURLWithPath: name, relativeTo: document.deletingLastPathComponent()).absoluteURL)
        case let .remote(source, document):
            if path.hasPrefix("/") || path.hasPrefix("~/") { return .remote(source, path) }
            let directory = (document as NSString).deletingLastPathComponent
            let joined = (directory as NSString).appendingPathComponent(path)
            guard joined.hasPrefix("/"), joined.utf8.count <= 4096 else { return nil }
            return .remote(source, joined)
        }
    }
}

/// Normalizes the forms Foundation would otherwise split into several HTML
/// runs or flatten to a link (losing the poster). Ordinary MP4 links and
/// image-style embeds go through Foundation's normal link and image attributes.
struct MarkdownVideoReference: Sendable {
    let url: URL
    let poster: URL?

    static func isMP4(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() != "data",
              let path = url.path(percentEncoded: true).removingPercentEncoding else { return false }
        return path.lowercased().hasSuffix(".mp4")
    }

    private static let elements = try? NSRegularExpression(pattern: #"""
    (?isx)
      <video\b[^<>]{0,8192}>(?:(?:(?!<video\b).){0,8192}?</video\s*>)?
    | <a\s[^<>]{1,8192}>\s*<img\s[^<>]{1,8192}>\s*</a\s*>
    | \[!\[[^\]\n]*\]\(([^)\n]+)\)\]\(([^)\n]+)\)
    """#)
    private static let attributes = try? NSRegularExpression(
        pattern: #"(?i)\s(src|poster|href)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#)
    private static let sources = try? NSRegularExpression(pattern: #"(?i)<source\b[^<>]*>"#)

    private static func attribute(_ key: String, in tag: String) -> URL? {
        guard let attributes else { return nil }
        let ns = tag as NSString
        for match in attributes.matches(in: tag, range: NSRange(location: 0, length: ns.length)) {
            guard ns.substring(with: match.range(at: 1)).lowercased() == key else { continue }
            for index in 2...4 where match.range(at: index).location != NSNotFound {
                let value = ns.substring(with: match.range(at: index)).replacingOccurrences(of: "&amp;", with: "&")
                return URL(string: value)
            }
        }
        return nil
    }

    private static func parse(_ match: NSTextCheckingResult, in text: NSString) -> Self? {
        if match.range(at: 1).location != NSNotFound {
            guard let url = URL(string: text.substring(with: match.range(at: 2))), isMP4(url) else { return nil }
            return Self(url: url, poster: URL(string: text.substring(with: match.range(at: 1))))
        }
        let element = text.substring(with: match.range)
        if element.prefix(2).lowercased() == "<a" {
            guard let url = attribute("href", in: element), isMP4(url) else { return nil }
            return Self(url: url, poster: attribute("src", in: element))
        }
        let tag = String(element.prefix(while: { $0 != ">" }))
        var candidates = [attribute("src", in: tag)].compactMap { $0 }
        guard let sources else { return nil }
        let ns = element as NSString
        for child in sources.matches(in: element, range: NSRange(location: 0, length: ns.length)) {
            if let url = attribute("src", in: ns.substring(with: child.range)) { candidates.append(url) }
        }
        guard let url = candidates.first(where: isMP4) ?? candidates.first else { return nil }
        return Self(url: url, poster: attribute("poster", in: tag))
    }

    static func normalize(_ source: String, into videos: inout [URL: Self]) throws -> String {
        // Most reports have no HTML or linked posters. Avoid a second
        // Markdown parse or a localized string search on that path.
        let html = source.utf8.contains(UInt8(ascii: "<"))
        let poster = source.utf8.contains(UInt8(ascii: "!")) && source.contains("[![")
        guard html || poster else { return source }
        guard let elements else { return source }
        let text = source as NSString
        let matches = elements.matches(in: source, range: NSRange(location: 0, length: text.length))
        guard !matches.isEmpty else { return source }
        let parsed = try AttributedString(markdown: source, options: .init(interpretedSyntax: .full, appliesSourcePositionAttributes: true))
        let code = parsed.runs.compactMap { run -> NSRange? in
            let isCode: Bool
            if case .codeBlock = run.presentationIntent?.components.first?.kind {
                isCode = true
            } else {
                isCode = run.inlinePresentationIntent?.contains(.code) == true
            }
            guard isCode, let position = run.markdownSourcePosition, let range = Range(position, in: source) else { return nil }
            return NSRange(range, in: source)
        }
        var result = ""
        var cursor = 0
        var codeIndex = 0
        let key = UUID().uuidString
        for match in matches {
            try Task.checkCancellation()
            let start = match.range.location
            while codeIndex < code.count, NSMaxRange(code[codeIndex]) <= start { codeIndex += 1 }
            if codeIndex < code.count, NSIntersectionRange(code[codeIndex], match.range).length > 0 { continue }
            if start > 0, text.character(at: start - 1) == 92 { continue }
            let line = text.lineRange(for: NSRange(location: start, length: 0))
            if text.character(at: line.location) == 9 ||
                (start - line.location >= 4 && text.substring(with: NSRange(location: line.location, length: 4)) == "    ") {
                continue
            }
            guard let reference = parse(match, in: text),
                  let token = URL(string: "embodied-video://\(key)/\(videos.count)") else { continue }
            videos[token] = reference
            result += text.substring(with: NSRange(location: cursor, length: start - cursor))
            result += "![Video](\(token.absoluteString))"
            cursor = NSMaxRange(match.range)
        }
        return result + text.substring(from: cursor)
    }
}
