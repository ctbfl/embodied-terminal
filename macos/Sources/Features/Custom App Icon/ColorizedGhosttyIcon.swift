import Cocoa

struct ColorizedGhosttyIcon {
    /// The colors that make up the gradient of the screen.
    let screenColors: [NSColor]

    /// The color of the ghost.
    let ghostColor: NSColor

    /// The frame type to use
    let frame: Ghostty.MacOSIconFrame

    /// Make a custom colorized ghostty icon.
    func makeImage(in bundle: Bundle) -> NSImage? {
        guard let screenMask = bundle.image(forResource: "CustomIconScreenMask"),
              let robot = bundle.image(forResource: "CustomIconGhost") else { return nil }

        let baseName = switch frame {
        case .aluminum: "CustomIconBaseAluminum"
        case .beige: "CustomIconBaseBeige"
        case .chrome: "CustomIconBaseChrome"
        case .plastic: "CustomIconBasePlastic"
        }
        guard let base = bundle.image(forResource: baseName) else { return nil }

        guard let screen = screenMask.gradient(colors: screenColors),
              let tintedRobot = robot.tint(color: ghostColor) else { return nil }

        return .combine(images: [base, screen, tintedRobot], blendingModes: [.normal, .normal, .normal])
    }
}

// MARK: Codable

extension ColorizedGhosttyIcon: Codable {
    private enum CodingKeys: String, CodingKey {
        case version
        case screenColors
        case ghostColor
        case frame

        static let currentVersion: Int = 1
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        // If no version exists then this is the legacy v0 format.
        let version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 0
        guard version == 0 || version == CodingKeys.currentVersion else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Unsupported ColorizedGhosttyIcon version: \(version)"
                )
            )
        }

        let screenColorHexes = try container.decode([String].self, forKey: .screenColors)
        let screenColors = screenColorHexes.compactMap(NSColor.init(hex:))
        let ghostColorHex = try container.decode(String.self, forKey: .ghostColor)
        guard let ghostColor = NSColor(hex: ghostColorHex) else {
            throw DecodingError.dataCorruptedError(
                forKey: .ghostColor,
                in: container,
                debugDescription: "Failed to decode ghost color from \(ghostColorHex)"
            )
        }
        let frame = try container.decode(Ghostty.MacOSIconFrame.self, forKey: .frame)
        self.init(screenColors: screenColors, ghostColor: ghostColor, frame: frame)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(CodingKeys.currentVersion, forKey: .version)
        try container.encode(screenColors.compactMap(\.hexString), forKey: .screenColors)
        try container.encode(ghostColor.hexString, forKey: .ghostColor)
        try container.encode(frame, forKey: .frame)
    }

}

// MARK: Equatable

extension ColorizedGhosttyIcon: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.frame == rhs.frame &&
            lhs.screenColors.compactMap(\.hexString) == rhs.screenColors.compactMap(\.hexString) &&
            lhs.ghostColor.hexString == rhs.ghostColor.hexString
    }
}
