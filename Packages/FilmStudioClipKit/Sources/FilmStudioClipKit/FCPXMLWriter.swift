import CoreMedia
import Foundation

/// One zero-based Film Studio movie, described as an event item. Omitting a
/// project and lane lets the editor choose the event or timeline drop position.
public enum FCPXMLWriter {
    static let version = "1.14"

    /// Pasteboard payload. Drag bookmarks have no containing document.
    public static func data(url: URL, name: String, metadata: MovieMetadata) throws -> Data {
        try makeData(url: url, name: name, metadata: metadata, document: nil).xml
    }

    /// Write a new, standalone fallback document without overwriting an older edit.
    /// Returns false if the volume or security policy only permits a file URL.
    @discardableResult
    public static func write(url: URL, name: String, metadata: MovieMetadata, to document: URL) throws -> Bool {
        // Create the file before requesting a document-scoped bookmark. Keep
        // its identity intact when writing the final contents.
        try Data().write(to: document, options: .withoutOverwriting)
        do {
            let result = try makeData(url: url, name: name, metadata: metadata, document: document)
            try result.xml.write(to: document)
            return result.hasBookmark
        } catch {
            try? FileManager.default.removeItem(at: document)
            throw error
        }
    }

    static func checkMedia(_ url: URL) throws {
        guard url.isFileURL, FileManager.default.isReadableFile(atPath: url.path) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSURLErrorKey: url])
        }
        let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, (values.fileSize ?? 0) > 0 else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
        }
    }

    private static func makeData(
        url: URL, name: String, metadata: MovieMetadata, document: URL?
    ) throws -> (xml: Data, hasBookmark: Bool) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try checkMedia(url)
        guard metadata.width > 0, metadata.height > 0,
              metadata.audioChannels >= 0, metadata.audioChannels == 0 || metadata.audioSampleRate > 0,
              metadata.duration >= metadata.frameDuration,
              name.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0xFFFE && $0.value != 0xFFFF })
        else { throw CocoaError(.fileWriteInvalidFileName) }

        let duration = try time(metadata.duration)
        let frame = try time(metadata.frameDuration)
        let root = XMLElement(name: "fcpxml")
        root.setAttributesWith(["version": version])
        let resources = XMLElement(name: "resources")
        root.addChild(resources)
        let format = XMLElement(name: "format")
        format.setAttributesWith([
            "id": "r1", "frameDuration": frame,
            "width": String(metadata.width), "height": String(metadata.height),
        ])
        resources.addChild(format)

        let hasAudio = metadata.audioChannels > 0
        var attributes = [
            "id": "r2", "name": name, "format": "r1", "start": "0s", "duration": duration,
            "hasVideo": "1", "hasAudio": hasAudio ? "1" : "0",
        ]
        if hasAudio {
            attributes["audioSources"] = "1"
            attributes["audioChannels"] = String(metadata.audioChannels)
            attributes["audioRate"] = String(metadata.audioSampleRate)
        }
        let asset = XMLElement(name: "asset")
        asset.setAttributesWith(attributes)
        resources.addChild(asset)
        let media = XMLElement(name: "media-rep")
        media.setAttributesWith(["kind": "original-media", "src": url.absoluteString])
        asset.addChild(media)
        let bookmark: Data?
        if let document {
            // The bookmark is optional on disk. Keep the URL for manual
            // import even if a document-scoped grant is unavailable.
            bookmark = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: document)
        } else {
            bookmark = try url.bookmarkData()
        }
        if let bookmark {
            media.addChild(XMLElement(name: "bookmark", stringValue: bookmark.base64EncodedString()))
        }

        let clip = XMLElement(name: "asset-clip")
        clip.setAttributesWith(["ref": "r2", "name": name, "format": "r1", "start": "0s", "duration": duration])
        root.addChild(clip)

        let xml = XMLDocument(rootElement: root)
        xml.version = "1.0"
        xml.characterEncoding = "UTF-8"
        let dtd = XMLDTD()
        dtd.name = "fcpxml"
        xml.dtd = dtd
        return (xml.xmlData(options: [.nodePrettyPrint, .nodeCompactEmptyElement]), bookmark != nil)
    }

    private static func time(_ time: CMTime) throws -> String {
        guard time.isNumeric, time.epoch == 0, time.value > 0, time.timescale > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return "\(time.value)/\(time.timescale)s"
    }
}
