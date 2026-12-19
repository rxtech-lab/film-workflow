import Foundation
import SwiftData

extension RemotionProject {
    var compositionSourceURL: URL { projectDir.appendingPathComponent("src/Composition.tsx") }

    func compositionSourceURL(for language: String) -> URL {
        projectDir(for: language).appendingPathComponent("src/Composition.tsx")
    }

    var activeCompositionSourceURL: URL {
        compositionSourceURL(for: activeLanguage)
    }

    /// Copies `src/Composition.tsx` from disk into the document when a native editor changed
    /// it, and tells open previews (footage, live timeline layers, the MotionSwift sequence
    /// stage) to reload. Returns whether anything changed.
    @discardableResult
    func syncCompositionSourceFromDisk(language: String? = nil, context: ModelContext) -> Bool {
        let resolved = effectiveLanguage(language ?? activeLanguage)
        let url = compositionSourceURL(for: resolved)
        guard let source = try? String(contentsOf: url, encoding: .utf8),
              source != compositionSource(for: resolved) else { return false }
        if resolved.isEmpty {
            compositionSource = source
            updatedAt = Date()
        } else {
            upsertTranslation(languageCode: resolved, compositionSource: source)
        }
        try? context.save()
        NotificationCenter.default.post(name: .remotionPreviewChanged, object: nil,
                                        userInfo: ["directory": projectDir.standardizedFileURL])
        return true
    }
}
