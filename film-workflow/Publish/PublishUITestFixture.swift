#if DEBUG
import AppKit
import SwiftData
import VideoEditorCore

/// A film with two sequences, one of them in three languages, for walking
/// through the export and publish pages. Use with `-socialSampleData`.
@MainActor
enum PublishUITestFixture {
    static func openIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains("-uiTesting"),
              let path = ProcessInfo.processInfo.environment["RXFILM_PUBLISH_UI_TEST_ROOT"] else { return }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let url = root.appendingPathComponent("Publish UI Test.rxfilmstudio")
        do {
            let controller = ProjectDocumentController.shared
            if !FileManager.default.fileExists(atPath: url.path) { try make(at: url, media: root) }
            controller.requestOpen(url)
        } catch {
            try? error.localizedDescription.write(to: root.appendingPathComponent("fixture-error.txt"), atomically: true, encoding: .utf8)
        }
    }

    @discardableResult
    static func make(at url: URL, media root: URL) throws -> ProjectDocument {
        let document = try ProjectDocumentController.shared.createDocument(at: url)
        let context = document.container.mainContext
        let shots: [(String, NSColor)] = [("Harbour", .systemBlue), ("Boats", .systemTeal), ("Market", .systemOrange), ("Night", .systemPurple)]
        var sources: [ClipSource] = []
        for (name, color) in shots {
            let file = root.appendingPathComponent("\(name).png")
            try png(name, color).write(to: file)
            let asset = ImportedAsset(name: name, kind: .image, originalPath: file.path)
            asset.relativePath = try document.storage.copyFile(from: file, kind: .imported, fallbackExtension: "png")
            context.insert(asset)
            sources.append(asset.clipSource)
        }
        let main = SequenceProject(name: "A Day at the Harbour")
        main.sourceLanguage = "en"
        main.languages = ["fr", "zh-Hans"]
        let teaser = SequenceProject(name: "Teaser")
        teaser.updatedAt = Date().addingTimeInterval(-3_600)
        for (sequence, clips) in [(main, sources), (teaser, Array(sources.suffix(2)))] {
            var timeline = sequence.timeline
            guard let track = timeline.tracks.first(where: { $0.kind == .video }) else { continue }
            for (index, source) in clips.enumerated() {
                try TimelineEditor.insert(&timeline, clip: Clip(source: source, start: Double(index) * 3, duration: 3), on: track.id)
            }
            sequence.timeline = timeline
            context.insert(sequence)
        }
        try context.save()
        document.save()
        document.focusTimeline(sequenceID: main.id, time: 0)
        return document
    }

    private static func png(_ name: String, _ color: NSColor) throws -> Data {
        let size = NSSize(width: 1280, height: 720)
        let image = NSImage(size: size)
        image.lockFocus()
        NSGradient(starting: color, ending: color.blended(withFraction: 0.6, of: .black) ?? color)?.draw(in: NSRect(origin: .zero, size: size), angle: -60)
        name.draw(at: NSPoint(x: 80, y: 80), withAttributes: [.font: NSFont.systemFont(ofSize: 120, weight: .bold), .foregroundColor: NSColor.white])
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        return png
    }
}
#endif
