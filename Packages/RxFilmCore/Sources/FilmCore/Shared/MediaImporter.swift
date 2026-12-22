import ImageIO
import AVFoundation
import Foundation
import SwiftData

/// Turns a file into an `ImportedAsset`: the copy into `Media/Imported`, the
/// duration/size probe and the poster frame. The import sheet, the MCP
/// `footage_import` tool and the marketplace all go through here so an asset
/// looks the same however it arrived.
@MainActor
enum MediaImporter {
    #if os(macOS)
    /// Stage the entire selection before inserting any rows. A failed import
    /// can then retry without duplicating previously linked scenes.
    static func prepare(url: URL, kind: ImportedAssetKind, name: String, groupID: UUID?,
                        storage: ProjectStorage, copy: Bool, securityScoped: Bool = false) async throws -> ImportedAsset {
        let asset = ImportedAsset(name: name, kind: url.isBlenderProject ? .video : kind, originalPath: url.path)
        asset.groupID = groupID
        if url.isBlenderProject {
            try asset.linkBlenderSource(url)
            return asset
        }
        if copy {
            asset.relativePath = try storage.copyFile(from: url, kind: .imported, fallbackExtension: kind == .image ? "png" : "mp4")
        } else if securityScoped, let bookmark = try? url.bookmarkData(options: [.withSecurityScope]) {
            asset.bookmarkData = bookmark
            asset.bookmarkIsSecurityScoped = true
        } else {
            asset.bookmarkData = try url.bookmarkData()
        }
        await probe(asset, mediaURL: asset.relativePath.map(storage.absoluteURL(for:)) ?? url, kind: kind, storage: storage)
        return asset
    }

    static func importCopy(url: URL, kind: ImportedAssetKind, name: String, groupID: UUID?, storage: ProjectStorage, context: ModelContext) async throws -> ImportedAsset {
        let asset = try await prepare(url: url, kind: kind, name: name, groupID: groupID, storage: storage, copy: true)
        context.insert(asset)
        return asset
    }

    #endif

    /// Fills in dimensions, duration and the poster frame from the media itself.
    static func probe(_ asset: ImportedAsset, mediaURL: URL, kind: ImportedAssetKind, storage: ProjectStorage) async {
        switch kind {
        case .video:
            if let probed = await VideoThumbnailer.probe(url: mediaURL) {
                asset.width = probed.width; asset.height = probed.height; asset.durationSeconds = probed.duration
            }
            asset.thumbnailFilePath = await VideoThumbnailer.generate(for: mediaURL, storage: storage)
        case .audio:
            let seconds = CMTimeGetSeconds(AVURLAsset(url: mediaURL).duration)
            asset.durationSeconds = seconds.isFinite ? seconds : 0
        case .image:
            if let source = CGImageSourceCreateWithURL(mediaURL as CFURL, nil),
               let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                let rotated = (info[kCGImagePropertyOrientation] as? Int ?? 1) > 4
                asset.width = info[rotated ? kCGImagePropertyPixelHeight : kCGImagePropertyPixelWidth] as? Int ?? 0
                asset.height = info[rotated ? kCGImagePropertyPixelWidth : kCGImagePropertyPixelHeight] as? Int ?? 0
            }
        }
    }
}
