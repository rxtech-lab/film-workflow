import CoreText
import Foundation

/// Blender's built-in font only covers Latin, Greek and Cyrillic. Other scripts
/// render as missing glyphs, so text objects borrow a system font that covers them.
nonisolated enum BlenderTextFont {
    /// A readable font file for `text`, or nil when the built-in font suffices.
    static func path(for text: String, language: String = "") -> String? {
        guard let start = text.unicodeScalars.firstIndex(where: { !builtIn($0) }) else { return nil }
        let rest = String(text.unicodeScalars[start...]) as NSString
        let base = CTFontCreateWithName("Helvetica Neue" as CFString, 12, nil)
        let range = CFRange(location: 0, length: rest.length)
        let font = language.isEmpty
            ? CTFontCreateForString(base, rest, range)
            : CTFontCreateForStringWithLanguage(base, rest, range, language as CFString)
        guard let url = CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL,
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        return url.path
    }

    /// Fonts for every text in `texts`, keyed like the input.
    static func paths(for texts: [String: String], language: String = "") -> [String: String] {
        texts.compactMapValues { path(for: $0, language: language) }
    }

    private static func builtIn(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0..<0x0530, 0x1E00..<0x2070, 0x20A0..<0x20C0, 0x2100..<0x2200: true
        default: CharacterSet.whitespacesAndNewlines.contains(scalar)
        }
    }
}
