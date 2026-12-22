import Foundation

#if FILM_CORE
nonisolated enum WhisperModelStore {}
#endif

extension WhisperModelStore {
    // MARK: - Disk inspection

    /// Root WhisperKit downloads into: `<base>/models/<repo>/<variant>/`.
    /// `nonisolated` so the installed-state scan can run off the main actor.
    nonisolated static var repoRoot: URL {
        FileStorage.whisperModelsDir
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("argmaxinc", isDirectory: true)
            .appendingPathComponent("whisperkit-coreml", isDirectory: true)
    }

    /// `nonisolated` so `WhisperKitEngine` can resolve the model folder from its
    /// own actor without hopping to the main actor mid-load.
    nonisolated static func folderURL(for variant: String) -> URL? {
        guard !variant.isEmpty, !variant.contains("/"), ![".", ".."].contains(variant) else { return nil }
        let direct = repoRoot.appendingPathComponent(variant, isDirectory: true)
        if FileManager.default.fileExists(atPath: direct.path) { return direct }

        // Tolerate naming drift between the catalog entry and the folder on disk
        // (the download helper may add an "openai_" prefix to disambiguate).
        let contents = try? FileManager.default.contentsOfDirectory(
            at: repoRoot, includingPropertiesForKeys: nil
        )
        return contents?.first { $0.lastPathComponent.hasSuffix(variant) }
    }

    /// A variant counts as installed only when its folder holds compiled Core ML
    /// models — a partial download leaves the folder present but unusable.
    nonisolated static func installedVariants() -> Set<String> {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: repoRoot, includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return [] }

        var out: Set<String> = []
        for entry in entries {
            let compiled = (try? fm.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil))?
                .contains { $0.pathExtension == "mlmodelc" } ?? false
            if compiled { out.insert(entry.lastPathComponent) }
        }
        return out
    }

    nonisolated static func isInstalled(variant: String) -> Bool {
        let installed = installedVariants()
        if installed.contains(variant) { return true }
        // Match the prefixed-folder case above.
        return installed.contains { $0.hasSuffix(variant) }
    }
}
