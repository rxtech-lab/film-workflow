import AppKit
import CoreMedia
import Testing
@testable import FilmStudioClipKit

struct FCPXMLWriterTests {
    private static let dtdPath = "/Applications/Final Cut Pro.app/Contents/Frameworks/Interchange.framework/Resources/FCPXMLv1_14.dtd"
    private let name = "Film & <Title> “你好” \"v2\""
    private let movie: URL

    init() throws {
        // Transfer tests exercise the file promise and serialization after validation.
        movie = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID()) – גרפיקה & #1.mov")
        try Data([1]).write(to: movie, options: .withoutOverwriting)
    }

    private func metadata(audio: Bool = true, timescale: Int32 = 30000) -> MovieMetadata {
        MovieMetadata(
            width: 1920, height: 1080, frameDuration: CMTime(value: 1001, timescale: timescale),
            duration: CMTime(value: 120120, timescale: timescale), hasAlpha: !audio,
            audioChannels: audio ? 2 : 0, audioSampleRate: audio ? 48000 : 0, codec: audio ? "avc1" : "ap4h"
        )
    }

    @Test(arguments: [Int32(24000), 30000, 60000])
    func timingAndEscaping(timescale: Int32) throws {
        defer { try? FileManager.default.removeItem(at: movie) }
        let data = try FCPXMLWriter.data(url: movie, name: name, metadata: metadata(timescale: timescale))
        let xml = try XMLDocument(data: data)
        func value(_ path: String) throws -> String? { try xml.nodes(forXPath: path).first?.stringValue }
        #expect(xml.dtd?.name == "fcpxml")
        #expect(try value("/fcpxml/@version") == "1.14")
        #expect(try value("//format/@width") == "1920")
        #expect(try value("//format/@height") == "1080")
        #expect(try value("//format/@frameDuration") == "1001/\(timescale)s")
        #expect(try value("//asset/@duration") == "120120/\(timescale)s")
        #expect(try value("/fcpxml/asset-clip/@duration") == "120120/\(timescale)s")
        #expect(try value("/fcpxml/asset-clip/@ref") == "r2")
        #expect(try value("//asset/@id") == "r2")
        #expect(try value("//asset/@name") == name)
        #expect(try value("//asset-clip/@name") == name)
        #expect(try value("//asset/@audioSources") == "1")
        #expect(try value("//asset/@audioChannels") == "2")
        #expect(try value("//asset/@audioRate") == "48000")
        #expect(try value("//media-rep/@src") == movie.absoluteString)
        try verifyBookmark(in: xml, movie: movie)
    }

    private func verifyBookmark(in document: XMLDocument, movie: URL) throws {
        let text = try #require(try document.nodes(forXPath: "//media-rep/bookmark").first?.stringValue)
        let bookmark = try #require(Data(base64Encoded: text))
        var stale = false
        let resolved = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale)
        #expect(resolved.resolvingSymlinksInPath() == movie.resolvingSymlinksInPath())
        #expect(!stale)
    }

    @MainActor
    private func readPromise(for url: URL, metadata: MovieMetadata) throws -> XMLDocument {
        let item = try FinalCutDragProvider.item(url: url, name: name, metadata: metadata) {
            Issue.record("Unexpected drag error: \($0)")
        }
        let type = NSPasteboard.PasteboardType("com.apple.finalcutpro.xml")
        #expect(item.types == [type])
        // Request the promise through AppKit without touching the user's clipboard.
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try #require(board.writeObjects([item]))
        return try XMLDocument(data: #require(board.data(forType: type)))
    }

    @Test @MainActor func dragPromise() throws {
        defer { try? FileManager.default.removeItem(at: movie) }
        let document = try readPromise(for: movie, metadata: metadata(audio: false))
        #expect(try document.nodes(forXPath: "//asset[@hasAudio='0']").count == 1)
        #expect(try document.nodes(forXPath: "//asset/@audioRate | //asset/@audioChannels").isEmpty)
    }

    @Test func offlineOrEmptyMediaIsRejected() throws {
        defer { try? FileManager.default.removeItem(at: movie) }
        func attempt() throws -> NSPasteboardItem {
            try FinalCutDragProvider.item(url: movie, name: name, metadata: metadata()) { _ in }
        }
        let promise = try attempt()
        try FileManager.default.removeItem(at: movie)
        #expect(promise.data(forType: FinalCutDragProvider.type) == nil)
        #expect(throws: Error.self) { try attempt() }
        try Data().write(to: movie)
        #expect(throws: Error.self) { try attempt() }
    }

    @Test func standaloneDocumentProtectsEarlierVersion() throws {
        let file = movie.appendingPathExtension("fcpxml")
        defer {
            try? FileManager.default.removeItem(at: movie)
            try? FileManager.default.removeItem(at: file)
        }
        let scoped = try FCPXMLWriter.write(url: movie, name: name, metadata: metadata(), to: file)
        let original = try Data(contentsOf: file)
        let document = try XMLDocument(data: original)
        #expect(try document.nodes(forXPath: "//media-rep/@src").first?.stringValue == movie.absoluteString)
        #expect(try document.nodes(forXPath: "//bookmark").count == (scoped ? 1 : 0))
        #expect(throws: Error.self) {
            try FCPXMLWriter.write(url: movie, name: "Other", metadata: metadata(), to: file)
        }
        #expect(try Data(contentsOf: file) == original)
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: dtdPath), "Requires Final Cut Pro 12.4 DTD"),
          arguments: [false, true])
    func installedAppleDTD(audio: Bool) throws {
        defer { try? FileManager.default.removeItem(at: movie) }
        let data = try FCPXMLWriter.data(url: movie, name: name, metadata: metadata(audio: audio))
        try validate(XMLDocument(data: data))
    }

    private func validate(_ document: XMLDocument) throws {
        #expect(document.dtd?.name == "fcpxml")
        #expect(document.rootElement()?.attribute(forName: "version")?.stringValue == "1.14")
        let dtd = try XMLDTD(contentsOf: URL(fileURLWithPath: Self.dtdPath))
        dtd.name = "fcpxml"
        document.dtd = dtd
        try document.validate()
    }

    // Set FILM_STUDIO_FIXTURES to a published folder containing one MP4 and one MOV.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FILM_STUDIO_FIXTURES"] != nil,
                   "Requires a published pair and Final Cut Pro's 1.14 DTD"),
          arguments: ValidationRun.Clip.allCases)
    @MainActor func publishedTransfer(clip: ValidationRun.Clip) async throws {
        let file = movie.appendingPathExtension("fcpxml")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: movie)
        }
        let path = try #require(ProcessInfo.processInfo.environment["FILM_STUDIO_FIXTURES"])
        let files = try FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        ).filter { $0.pathExtension.lowercased() == (clip.transparent ? "mov" : "mp4") }
        try #require(files.count == 1)
        let url = files[0]
        let metadata = try await PublishedMovieValidator.inspect(url)
        try clip.verify(metadata)
        let drag = try readPromise(for: url, metadata: metadata)
        try verifyBookmark(in: drag, movie: url)

        try FCPXMLWriter.write(url: url, name: name, metadata: metadata, to: file)
        for document in [drag, try XMLDocument(contentsOf: file)] {
            try validate(document)
            func value(_ path: String) throws -> String? { try document.nodes(forXPath: path).first?.stringValue }
            let frame = metadata.frameDuration, duration = metadata.duration
            #expect(try value("//media-rep/@src") == url.absoluteString)
            #expect(try value("//format/@frameDuration") == "\(frame.value)/\(frame.timescale)s")
            #expect(try value("//asset-clip/@duration") == "\(duration.value)/\(duration.timescale)s")
            #expect(try value("//asset/@hasAudio") == (clip.transparent ? "0" : "1"))
            #expect(try value("//asset/@audioRate") == (clip.transparent ? nil : "48000"))
            #expect(try value("//asset/@audioChannels") == (clip.transparent ? nil : "2"))
        }
    }
}
