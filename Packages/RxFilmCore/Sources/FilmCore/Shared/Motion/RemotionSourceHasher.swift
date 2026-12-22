import CryptoKit
import Foundation
import SwiftData

/// Fingerprints everything that decides what a Remotion render looks like.
///
/// Source files are hashed by content. Assets under `public/` are large, so
/// they contribute path, size and modification time instead. Logs, bundler
/// caches and the `node_modules` symlink are skipped: they change without
/// changing the picture.
nonisolated enum RemotionSourceHasher {
    private static let skippedNames: Set<String> = ["node_modules", ".remotion", ".agent-stills", "dist", "build", ".DS_Store"]

    static func hash(projectDir: URL, width: Int, height: Int, fps: Int, sharedPublic: URL? = nil) throws -> String {
        var hasher = SHA256()
        hasher.update(data: Data("settings:\(width)x\(height)@\(fps)\n".utf8))
        try addFiles(in: projectDir, to: &hasher)
        // A translation's public/ is a symlink, skipped by the project walk.
        // Read the known shared directory explicitly, never an arbitrary link.
        if let sharedPublic {
            hasher.update(data: Data("shared-public\n".utf8))
            try addFiles(in: sharedPublic, to: &hasher)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func addFiles(in projectDir: URL, to hasher: inout SHA256) throws {
        for relative in try sortedFiles(under: projectDir, root: projectDir) where !relative.hasSuffix(".log") {
            let url = projectDir.appendingPathComponent(relative)
            if ["ts", "tsx", "js", "jsx", "mjs", "css", "json"].contains(url.pathExtension) {
                hasher.update(data: Data("file:\(relative)\n".utf8))
                hasher.update(data: try Data(contentsOf: url))
            } else {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                hasher.update(data: Data("asset:\(relative):\(size):\(mtime)\n".utf8))
            }
        }
    }

    /// Regular files below `directory`, as paths relative to `root`, sorted.
    private static func sortedFiles(under directory: URL, root: URL) throws -> [String] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else { return [] }
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var files: [String] = []
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        for case let url as URL in enumerator {
            if skippedNames.contains(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true { enumerator.skipDescendants(); continue }
            guard values.isRegularFile == true else { continue }
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard path.hasPrefix(rootPath) else { continue }
            files.append(String(path.dropFirst(rootPath.count)))
        }
        return files.sorted()
    }
}

@MainActor
enum RemotionRenderService {
    /// Renders sorted newest first.
    static func renders(for project: RemotionProject, context: ModelContext) -> [RemotionRender] {
        let projectID = project.id
        let descriptor = FetchDescriptor<RemotionRender>(
            predicate: #Predicate { $0.projectID == projectID },
            sortBy: [SortDescriptor(\.versionNumber, order: .reverse)]
        )
        return (try? context.fetch(descriptor)) ?? []
    }

    /// The hash a render must carry to be current for `project` at the given size and language.
    static func currentHash(project: RemotionProject, width: Int, height: Int, fps: Int, preserveAlpha: Bool = false, language: String? = nil) throws -> String {
        let resolvedLang = project.effectiveLanguage(language ?? project.activeLanguage)
        let dir: URL
        if !resolvedLang.isEmpty {
            dir = try project.prepareTranslationDirectory(for: resolvedLang)
            let sourceURL = dir.appendingPathComponent("src/Composition.tsx")
            let variantSource = project.compositionSource(for: resolvedLang)
            if !FileManager.default.fileExists(atPath: sourceURL.path), !variantSource.isEmpty {
                try variantSource.write(to: sourceURL, atomically: true, encoding: .utf8)
            }
        } else {
            dir = project.projectDir
            let sourceURL = dir.appendingPathComponent("src/Composition.tsx")
            if !FileManager.default.fileExists(atPath: sourceURL.path), !project.compositionSource.isEmpty {
                try RemotionCodeBuilder.writeComposition(project: project, source: project.compositionSource)
            }
        }
        let shared = resolvedLang.isEmpty ? nil : project.projectDir.appendingPathComponent("public")
        let hash = try RemotionSourceHasher.hash(projectDir: dir, width: width, height: height, fps: fps,
                                                 sharedPublic: shared)
        let langPart = resolvedLang.isEmpty ? "" : "lang-\(resolvedLang)-"
        // Earlier ProRes renders contain premultiplied RGB tagged as straight alpha.
        return "native-v1-" + MotionSwiftEngine.fingerprint + "-" + langPart + (preserveAlpha ? "straight-alpha-" : "opaque-") + hash
    }

    /// An existing render that matches the project's current source, if any.
    static func cachedRender(project: RemotionProject, width: Int, height: Int, fps: Int, context: ModelContext, preserveAlpha: Bool = false, language: String? = nil) -> RemotionRender? {
        let resolvedLang = project.effectiveLanguage(language ?? project.activeLanguage)
        guard let hash = try? currentHash(project: project, width: width, height: height, fps: fps, preserveAlpha: preserveAlpha, language: resolvedLang) else { return nil }
        return renders(for: project, context: context).first {
            $0.languageCode == resolvedLang && $0.sourceHash == hash && FileManager.default.fileExists(atPath: $0.videoURL.path)
        }
    }
}
