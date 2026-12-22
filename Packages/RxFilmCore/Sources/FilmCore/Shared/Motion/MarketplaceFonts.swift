import CoreText
import Foundation

/// Process-scope registration for installed font items. Registration does not
/// survive relaunch, so `registerInstalled` runs at startup and `register`
/// runs again after each install.
nonisolated enum MarketplaceFonts {
    @discardableResult
    static func register(_ url: URL) -> Bool {
        var error: Unmanaged<CFError>?
        if CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) { return true }
        // Already registered in this process counts as success.
        if let code = error?.takeRetainedValue(), CFErrorGetCode(code) == CTFontManagerError.alreadyRegistered.rawValue { return true }
        return false
    }

    static func unregister(_ url: URL) {
        var error: Unmanaged<CFError>?
        _ = CTFontManagerUnregisterFontsForURL(url as CFURL, .process, &error)
        error?.release()
    }

    /// The family name the picker should show, read from the file itself.
    static func familyName(of url: URL) -> String? {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let first = descriptors.first else { return nil }
        return CTFontDescriptorCopyAttribute(first, kCTFontFamilyNameAttribute) as? String
    }

    static func postScriptName(of url: URL) -> String? {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor], let first = descriptors.first else { return nil }
        return CTFontDescriptorCopyAttribute(first, kCTFontNameAttribute) as? String
    }

    /// Registers every installed font item. Returns how many succeeded.
    @discardableResult
    static func registerInstalled(root: URL = FileStorage.marketplaceDir) -> Int {
        InstalledRenderAsset.scan(root: root, kinds: ["font"]).reduce(0) { count, item in
            count + (register(item.content) ? 1 : 0)
        }
    }
}

/// Read only the render-related fields of an installed marketplace manifest.
/// The CLI never starts the marketplace client or checks purchase status.
nonisolated struct InstalledRenderAsset {
    let kind: String
    let content: URL
    let preview: URL?

    private struct Manifest: Decodable {
        let kind: String
        let itemID: String
        let contentRelativePath: String
        let previewImagePath: String?
    }

    static func scan(root: URL, kinds: [String]) -> [Self] {
        let fm = FileManager.default
        var result: [Self] = []
        for kind in kinds {
            let folder = root.appendingPathComponent(kind)
            guard let entries = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { continue }
            for entry in entries {
                guard let data = try? Data(contentsOf: entry.appendingPathComponent("manifest.json")),
                      let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
                      manifest.kind == kind, manifest.itemID == entry.lastPathComponent else { continue }
                let content = entry.appendingPathComponent(manifest.contentRelativePath).resolvingSymlinksInPath()
                guard content.path.hasPrefix(entry.resolvingSymlinksInPath().path + "/"),
                      fm.isReadableFile(atPath: content.path) else { continue }
                result.append(Self(kind: kind, content: content, preview: manifest.previewImagePath.map {
                    entry.appendingPathComponent($0)
                }))
            }
        }
        return result
    }
}
