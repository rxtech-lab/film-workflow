import AppKit

extension SetupClipProject {
    /// Inline the symbols so the setup player never changes the editor's public asset directory.
    static func iconsJSON() throws -> String {
        let ink = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1)
        let blue = NSColor(srgbRed: 0, green: 0.48, blue: 1, alpha: 1)
        let green = NSColor(srgbRed: 0.2, green: 0.72, blue: 0.35, alpha: 1)
        let icons: [String: (String, NSColor)] = [
            "agent": ("sparkles", ink), "agent-blue": ("sparkles", blue), "agent-white": ("sparkles", .white),
            "claude": ("asterisk", ink), "codex": ("chevron.left.forwardslash.chevron.right", ink),
            "play": ("play.fill", ink), "pause": ("pause.fill", ink), "export": ("square.and.arrow.up", ink),
            "moon": ("moon.stars.fill", ink), "moon-blue": ("moon.stars.fill", blue),
            "birthday": ("birthday.cake.fill", ink), "pet": ("pawprint.fill", ink), "hello": ("hand.wave.fill", ink),
            "check": ("checkmark.circle.fill", green), "person": ("person.crop.circle.fill", ink),
            "camera": ("video.fill", ink), "camera-white": ("video.fill", .white),
            "microphone": ("mic.fill", ink), "microphone-white": ("mic.fill", .white),
        ]
        let sources = try icons.mapValues { try symbolSource(name: $0.0, color: $0.1) }
        return String(decoding: try JSONEncoder().encode(sources), as: UTF8.self)
    }

    private static func symbolSource(name: String, color: NSColor) throws -> String {
        let configuration = NSImage.SymbolConfiguration(pointSize: 120, weight: .medium)
            .applying(.init(paletteColors: name.contains("circle") ? [.white, color] : [color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration),
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 200, bitsPerSample: 8,
                                          samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                          colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: bitmap)
        else { throw MotionSwiftEngine.Failure("Missing setup symbol \(name)") }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        let scale = 184 / max(image.size.width, image.size.height)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        image.draw(in: NSRect(x: (200 - size.width) / 2, y: (200 - size.height) / 2, width: size.width, height: size.height))
        context.flushGraphics()
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw MotionSwiftEngine.Failure("Could not draw setup symbol \(name)")
        }
        return "data:image/png;base64," + png.base64EncodedString()
    }
}
