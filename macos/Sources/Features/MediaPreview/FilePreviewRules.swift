import Foundation
import UniformTypeIdentifiers

enum FilePreviewRenderer: String, Hashable, Sendable {
    case hidden, text, markdown, image, video, audio, pdf

    var title: String {
        switch self {
        case .hidden: "Do Not Preview"
        case .text: "Plain Text"
        case .markdown: "Rendered Markdown"
        case .image, .video, .audio: "Multimedia Preview"
        case .pdf: "Document Preview"
        }
    }

    var byteLimit: Int? {
        switch self {
        case .hidden: 0
        case .text: 1024 * 1024
        case .markdown: 4 * 1024 * 1024
        case .image, .audio, .pdf: 100 * 1024 * 1024
        case .video: nil
        }
    }
}

/// Maps file extensions to installed renderers and stores user choices separately.
struct FilePreviewRules: Equatable, Sendable {
    private struct Format {
        let defaultRenderer: FilePreviewRenderer
        let renderers: [FilePreviewRenderer]
    }

    private static let builtInFormats: [String: Format] = {
        let groups: [(Format, [String])] = [
            (.init(defaultRenderer: .image, renderers: [.hidden, .image]), ["png", "jpg", "jpeg", "gif", "webp", "heic", "tif", "tiff", "bmp"]),
            (.init(defaultRenderer: .video, renderers: [.hidden, .video]), ["mp4", "mov", "m4v"]),
            (.init(defaultRenderer: .audio, renderers: [.hidden, .audio]), ["mp3", "wav", "m4a", "aiff"]),
            (.init(defaultRenderer: .pdf, renderers: [.hidden, .pdf]), ["pdf"]),
            (.init(defaultRenderer: .markdown, renderers: [.text, .markdown]), ["md", "markdown"]),
            (.init(defaultRenderer: .text, renderers: [.hidden, .text]), [
                "c", "conf", "cpp", "css", "csv", "go", "h", "html", "js", "json", "log", "mdx", "py", "rs", "sh", "sql",
                "svelte", "swift", "toml", "ts", "tsx", "txt", "vue", "xml", "yaml", "yml", "zig",
            ]),
        ]
        return Dictionary(uniqueKeysWithValues: groups.flatMap { format, extensions in extensions.map { ($0, format) } })
    }()
    private static let textFilenames: Set<String> = ["readme", "makefile", "dockerfile", "license", "changelog", ".gitignore"]

    private(set) var stored: [String: String] = [:]

    init(stored: [String: String] = [:]) {
        for (ext, rawRenderer) in stored {
            guard let ext = Self.normalizedExtension(ext), let renderer = FilePreviewRenderer(rawValue: rawRenderer),
                  Self.format(for: ext).renderers.contains(renderer) else { continue }
            self.stored[ext] = renderer.rawValue
        }
    }

    var extensions: [String] {
        Set(Self.builtInFormats.keys).union(stored.keys).sorted()
    }

    static func normalizedExtension(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ext = trimmed.hasPrefix(".") ? String(trimmed.dropFirst()) : trimmed
        guard ext.range(of: #"^[a-z0-9][a-z0-9+_-]{0,31}$"#, options: .regularExpression) != nil else { return nil }
        return ext
    }

    func renderers(for ext: String) -> [FilePreviewRenderer] { Self.format(for: ext).renderers }

    func renderer(for ext: String) -> FilePreviewRenderer {
        stored[ext].flatMap(FilePreviewRenderer.init(rawValue:)) ?? Self.format(for: ext).defaultRenderer
    }

    func renderer(forPath path: String) -> FilePreviewRenderer? {
        let filename = (path as NSString).lastPathComponent.lowercased()
        if Self.textFilenames.contains(filename) { return .text }
        guard let ext = Self.normalizedExtension((filename as NSString).pathExtension) else { return nil }
        let renderer = renderer(for: ext)
        return renderer == .hidden && stored[ext] == nil ? nil : renderer
    }

    mutating func addExtension(_ input: String) {
        guard let ext = Self.normalizedExtension(input), !extensions.contains(ext) else { return }
        stored[ext] = renderer(for: ext).rawValue
    }

    mutating func setRenderer(_ renderer: FilePreviewRenderer, for ext: String) {
        guard let ext = Self.normalizedExtension(ext), renderers(for: ext).contains(renderer) else { return }
        if Self.builtInFormats[ext]?.defaultRenderer == renderer {
            stored.removeValue(forKey: ext)
        } else {
            stored[ext] = renderer.rawValue
        }
    }

    private static func format(for ext: String) -> Format {
        if let format = builtInFormats[ext] { return format }
        let renderer: FilePreviewRenderer = UTType(filenameExtension: ext)?.conforms(to: .text) == true ? .text : .hidden
        return Format(defaultRenderer: renderer, renderers: [.hidden, .text])
    }
}
