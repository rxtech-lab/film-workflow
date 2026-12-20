import AppKit
import Foundation
import SwiftData
import SwiftUI
import Testing
import VideoEditorCore

@testable import film_workflow

@Suite("Sequence library preview", .serialized)
@MainActor
struct SequenceLibraryPreviewTests {
    private func makeSolidPNG(color: NSColor, name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID()).png")
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 160, pixelsHigh: 90,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        for y in 0..<90 {
            for x in 0..<160 { rep.setColor(color, atX: x, y: y) }
        }
        try #require(rep.representation(using: .png, properties: [:])).write(to: url)
        return url
    }

    @Test("Storyboard cards preserve scene timing, source changes and missing shots while skimming")
    func storyboardFilmstrip() async throws {
        let redURL = try makeSolidPNG(color: NSColor(deviceRed: 0.9, green: 0.1, blue: 0.1, alpha: 1), name: "Red")
        let blueURL = try makeSolidPNG(color: NSColor(deviceRed: 0.1, green: 0.2, blue: 0.9, alpha: 1), name: "Blue")
        defer {
            try? FileManager.default.removeItem(at: redURL)
            try? FileManager.default.removeItem(at: blueURL)
        }
        let red = ImportedAsset(name: "Red", kind: .image, originalPath: redURL.path)
        let blue = ImportedAsset(name: "Blue", kind: .image, originalPath: blueURL.path)
        let group = UUID()
        let project = try StoryboardProject(name: "Rough cut", group: group)
        let index = LibraryIndex(imported: [red, blue], storyboards: [project])
        let item = LibraryItemID(kind: .storyboard, id: project.id)
        let row = try #require(index.rows().first { $0.id == item })
        #expect(row.groupID == group && index.name(of: item) == project.name)
        #expect(index.footage(for: item).isEmpty)

        func scene(_ asset: ImportedAsset, frames: Int) -> StoryboardScene {
            var scene = StoryboardScene(title: asset.name, frames: frames)
            let take = StoryboardTake(asset: asset.id, label: asset.name)
            scene.source.takes = [take]
            scene.select(take)
            return scene
        }
        try project.edit {
            $0.fps = 24
            $0.scenes = [scene(red, frames: 48), StoryboardScene(title: "Bridge", frames: 24), scene(blue, frames: 72)]
        }
        let cell = try #require(index.footage(for: item).first)
        let source = try #require(cell.previewSource)
        #expect(cell.duration == 6 && cell.previewFPS == 24)
        #expect(!cell.isTimelineDraggable && source.canScrub && source.isTemporal)
        #expect(cell == index.footage(for: item).first)
        #expect(cell.storyboard?.slates.values.first?.first?.text == "Bridge")
        func pixel(_ time: Double) async throws -> NSColor {
            let frame = try #require(await source.thumbnail(at: time, maximumSize: CGSize(width: 228, height: 128)))
            return try #require(NSBitmapImageRep(cgImage: frame).colorAt(x: frame.width / 2, y: frame.height / 2)?.usingColorSpace(.deviceRGB))
        }
        let first = try await pixel(1.99)
        let afterSlate = try await pixel(3)
        let last = try await pixel(6)
        #expect(first.redComponent > 0.8)
        #expect(afterSlate.blueComponent > 0.8)
        #expect(last.blueComponent > 0.8)

        let state = EditorWindowState()
        state.select(red.libraryItemID)
        state.skimFootage(item, cell: cell, fraction: 0.75)
        #expect(state.librarySkim?.time == 4.5 && state.selection == red.libraryItemID)
        state.endFootageSkim()
        #expect(state.librarySkim == nil && state.viewerSelection == red.libraryItemID)

        try project.edit { $0.scenes.swapAt(0, 2) }
        #expect(index.footage(for: item).first?.previewSource != source)
        try project.edit { $0.scenes[0].frames += 24 * 60 }
        let longer = try #require(index.footage(for: item).first)
        #expect(longer.duration == 66)
        #expect(FilmstripLayout(duration: longer.duration, availableWidth: 300, isTemporal: true).rowCount == 2)
    }

    @Test("Empty sequence falls back to placeholder; populated sequence previews clips and tracks duration")
    func emptyAndPopulatedSequence() async throws {
        let redURL = try makeSolidPNG(color: NSColor(deviceRed: 0.9, green: 0.1, blue: 0.1, alpha: 1), name: "SeqRed")
        let blueURL = try makeSolidPNG(color: NSColor(deviceRed: 0.1, green: 0.2, blue: 0.9, alpha: 1), name: "SeqBlue")
        defer {
            try? FileManager.default.removeItem(at: redURL)
            try? FileManager.default.removeItem(at: blueURL)
        }

        let red = ImportedAsset(name: "Red", kind: .image, originalPath: redURL.path)
        let blue = ImportedAsset(name: "Blue", kind: .image, originalPath: blueURL.path)
        let sequence = SequenceProject(name: "Main Cut")
        let item = LibraryItemID(kind: .sequence, id: sequence.id)

        // Empty sequence has no footage cell yet.
        let emptyIndex = LibraryIndex(imported: [red, blue], sequences: [sequence])
        #expect(emptyIndex.footage(for: item).isEmpty)

        // Add two sequential clips: red [0, 10) and blue [10, 25).
        var timeline = sequence.timeline
        let videoTrackIndex = try #require(timeline.tracks.firstIndex { $0.kind == .video })
        timeline.tracks[videoTrackIndex].clips = [
            Clip(source: red.clipSource, start: 0, duration: 10),
            Clip(source: blue.clipSource, start: 10, duration: 15),
        ]
        sequence.timeline = timeline

        let index = LibraryIndex(imported: [red, blue], sequences: [sequence])
        let cell = try #require(index.footage(for: item).first)
        #expect(cell.duration == 25)
        #expect(!cell.isTimelineDraggable)
        let source = try #require(cell.previewSource)
        #expect(source.isTemporal)
        // The library supports seeking within a populated sequence.
        #expect(source.canScrub)
        #expect(source.duration == 25)

        let firstFrame = try #require(await source.thumbnail(at: 5, maximumSize: CGSize(width: 228, height: 128)))
        let secondFrame = try #require(await source.thumbnail(at: 18, maximumSize: CGSize(width: 228, height: 128)))
        let c1 = NSBitmapImageRep(cgImage: firstFrame).colorAt(x: firstFrame.width / 2, y: firstFrame.height / 2)?.usingColorSpace(.deviceRGB)
        let c2 = NSBitmapImageRep(cgImage: secondFrame).colorAt(x: secondFrame.width / 2, y: secondFrame.height / 2)?.usingColorSpace(.deviceRGB)
        #expect((c1?.redComponent ?? 0) > 0.7 && (c1?.blueComponent ?? 1) < 0.3)
        #expect((c2?.blueComponent ?? 0) > 0.7 && (c2?.redComponent ?? 1) < 0.3)

        // Extending a clip updates duration, preferred filmstrip width, and preview revision.
        var extended = sequence.timeline
        extended.tracks[videoTrackIndex].clips[1].duration = 45
        sequence.timeline = extended
        let updatedCell = try #require(index.footage(for: item).first)
        #expect(updatedCell.duration == 55)
        #expect(updatedCell.previewSource != source)
        let widthBefore = FilmstripLayout.preferredWidth(duration: cell.duration, isTemporal: true)
        let widthAfter = FilmstripLayout.preferredWidth(duration: updatedCell.duration, isTemporal: true)
        #expect(widthAfter > widthBefore)
    }

    @Test("Sequence preview updates when sequence language switches for caption and Remotion clips")
    func sequenceLanguageSwitch() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SeqLangPreview-\(UUID()).rxfilmstudio")
        defer { try? FileManager.default.removeItem(at: url) }
        let document = try ProjectDocument.create(at: url)
        let context = document.container.mainContext

        let captions = CaptionProject(name: "Subtitles")
        context.insert(captions)
        let seg = CaptionSegment(startMs: 0, endMs: 5000, text: "Hello world")
        seg.setTranslation("你好世界", language: "zh-Hans")
        seg.project = captions
        context.insert(seg)
        captions.segments = [seg]

        let remotion = RemotionProject(name: "Title Card")
        remotion.durationSeconds = 5
        remotion.compositionSource = "// en"
        remotion.upsertTranslation(languageCode: "zh-Hans", compositionSource: "// zh")
        context.insert(remotion)

        let sequence = SequenceProject(name: "Localized Cut")
        var timeline = sequence.timeline
        let videoIdx = try #require(timeline.tracks.firstIndex { $0.kind == .video })
        let captionIdx = try #require(timeline.tracks.firstIndex { $0.kind == .caption })
        timeline.tracks[videoIdx].clips = [Clip(source: remotion.clipSource, start: 0, duration: 5)]
        timeline.tracks[captionIdx].clips = [Clip(source: captions.clipSource, start: 0, duration: 5)]
        sequence.timeline = timeline
        context.insert(sequence)
        try context.save()

        let index = LibraryIndex(captions: [captions], remotions: [remotion], sequences: [sequence])
        let item = LibraryItemID(kind: .sequence, id: sequence.id)

        let originalCell = try #require(index.footage(for: item).first)
        let originalSource = try #require(originalCell.previewSource)
        #expect(originalCell.previewDirectories.contains(remotion.projectDir(for: "").standardizedFileURL))

        sequence.setActiveLanguage("zh-Hans")
        let zhCell = try #require(index.footage(for: item).first)
        let zhSource = try #require(zhCell.previewSource)
        #expect(zhSource != originalSource)
        #expect(zhCell.previewDirectories.contains(remotion.projectDir(for: "zh-Hans").standardizedFileURL))

        await document.close()
    }

    @Test("Sequence cards in LibraryGrid size dynamically to clips length and render preview pixels")
    func libraryGridDynamicLengthAndPreview() async throws {
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        let redURL = try makeSolidPNG(color: NSColor(deviceRed: 0.9, green: 0.15, blue: 0.15, alpha: 1), name: "GridSeqRed")
        defer { try? FileManager.default.removeItem(at: redURL) }

        let red = ImportedAsset(name: "Red", kind: .image, originalPath: redURL.path)

        let shortSeq = SequenceProject(name: "Short Cut")
        var shortTL = shortSeq.timeline
        shortTL.tracks[try #require(shortTL.tracks.firstIndex { $0.kind == .video })].clips = [
            Clip(source: red.clipSource, start: 0, duration: 15)
        ]
        shortSeq.timeline = shortTL

        let longSeq = SequenceProject(name: "Long Cut")
        var longTL = longSeq.timeline
        longTL.tracks[try #require(longTL.tracks.firstIndex { $0.kind == .video })].clips = [
            Clip(source: red.clipSource, start: 0, duration: 70)
        ]
        longSeq.timeline = longTL

        let index = LibraryIndex(imported: [red], sequences: [shortSeq, longSeq])
        let rows = index.rows().filter { $0.id.kind == .sequence }
        let grid = LibraryGrid(
            rows: rows,
            groups: [],
            selection: .constant(nil),
            onMove: { _, _ in }, onCreate: { _, _ in }, onImport: {}, onCreateGroup: {},
            onRenameGroup: { _ in }, onDeleteGroup: { _ in }, onRename: { _ in },
            onDelete: { _ in }, onExport: { _ in }, onShowVersions: { _, _ in },
            currentVersion: { index.footage(for: $0).first?.id },
            onSelectVersion: { _, _ in },
            dragPayload: { _ in nil },
            footage: { index.footage(for: $0).first }
        )

        let host = NSHostingView(rootView: grid)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(500))

        let elements = hostedAccessibilityDescendants(host)
        let shortCard = try #require(elements.first { $0.accessibilityIdentifier() == "library.item.\(shortSeq.id.uuidString)" })
        let longCard = try #require(elements.first { $0.accessibilityIdentifier() == "library.item.\(longSeq.id.uuidString)" })

        #expect(shortCard.accessibilityLabel()?.contains("0:15") == true)
        #expect(longCard.accessibilityLabel()?.contains("1:10") == true)
        #expect(shortCard.accessibilityFrame().width < longCard.accessibilityFrame().width)
        #expect(longCard.accessibilityFrame().height > shortCard.accessibilityFrame().height + 60,
                "Long sequence must wrap onto additional filmstrip rows")

        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        var redPixels = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                   color.redComponent > 0.7, color.greenComponent < 0.4, color.blueComponent < 0.4 {
                    redPixels += 1
                }
            }
        }
        #expect(redPixels > 2_000, "Sequence cards must render composited clip preview frames")
    }
}
