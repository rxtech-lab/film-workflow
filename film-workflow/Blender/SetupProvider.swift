import AppKit
import Foundation
import Observation
import Security

nonisolated protocol ExternalEditorProvider {
    associatedtype Installation: Sendable
    associatedtype Inspection
    associatedtype RenderScene
    associatedtype Progress
    associatedtype Output

    static func discover(preferred: URL?) -> Installation?
    @MainActor static func open(_ source: URL, in installation: Installation) async throws
    static func inspect(installation: Installation, source: URL, directory: URL) async throws -> Inspection
    static func render(
        installation: Installation, source: URL, directory: URL, scene: RenderScene,
        transparent: Bool, progress: @escaping @Sendable (Progress) -> Void
    ) async throws -> Output
}

nonisolated struct BlenderInstallation: Sendable, Equatable {
    let appURL: URL
    let version: String

    var executableURL: URL { appURL.appending(path: "Contents/MacOS/Blender") }
}

nonisolated enum BlenderProvider: ExternalEditorProvider {
    static func discover(preferred: URL?) -> BlenderInstallation? {
        if let preferred, let selected = try? validate(preferred) { return selected }
        let directories = FileManager.default.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask])
        for directory in directories {
            let standard = directory.appending(path: "Blender.app")
            if let installation = try? validate(standard) { return installation }
            let apps = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let candidates = (apps ?? []).filter {
                $0.lastPathComponent.hasPrefix("Blender") && $0.pathExtension == "app" && $0.path != standard.path
            }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedDescending }
            for candidate in candidates {
                if let installation = try? validate(candidate) { return installation }
            }
        }
        for directory in directories {
            if let managed = discoverManaged(in: directory) { return managed }
        }
        return nil
    }

    // A previous download can still work after the user moves their selected app.
    // Ignore partial copies and any installation that never passed its render test.
    static func discoverManaged(in applications: URL) -> BlenderInstallation? {
        let folders = [BlenderReleaseCatalog.managedFolder(in: applications), applications.appending(path: "Film Studio/Blender")]
        for folder in folders {
            guard let versions = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { continue }
            for directory in versions.sorted(by: { $0.path.localizedStandardCompare($1.path) == .orderedDescending }) {
                let app = directory.appending(path: "Blender.app")
                guard FileManager.default.fileExists(atPath: readyMarker(for: app).path) else { continue }
                if let installation = try? validate(app) { return installation }
            }
        }
        return nil
    }

    static func readyMarker(for app: URL) -> URL {
        app.deletingLastPathComponent().appending(path: ".ready")
    }

    static func validate(_ app: URL, fullCheck: Bool = false) throws -> BlenderInstallation {
        guard let bundle = Bundle(url: app),
              bundle.bundleIdentifier == "org.blenderfoundation.blender",
              bundle.executableURL?.lastPathComponent == "Blender",
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              BlenderReleaseCatalog.supports(version),
              bundle.executableArchitectures?.contains(NSNumber(value: CPU_TYPE_ARM64)) == true
        else { throw BlenderSetupError.incompatible }
        if let minimum = bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String {
            let os = ProcessInfo.processInfo.operatingSystemVersion
            guard "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)".compare(minimum, options: .numeric) != .orderedAscending
            else { throw BlenderSetupError.incompatible }
        }
        let installation = BlenderInstallation(appURL: app, version: version)
        guard FileManager.default.isExecutableFile(atPath: installation.executableURL.path) else {
            throw BlenderSetupError.incompatible
        }

        // Check the Blender Foundation Developer ID even for a renamed or manually selected copy.
        // The resource seal is not checked: Blender's bundled Python writes `__pycache__` files
        // into its own Resources folder, which breaks the seal of an otherwise genuine install.
        // The executable, its code directory and the signing identity are still verified.
        let identity = """
        identifier "org.blenderfoundation.blender" and anchor apple generic and
        certificate 1[field.1.2.840.113635.100.6.2.6] and
        certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "68UA947AUU"
        """
        var requirement: SecRequirement?
        var code: SecStaticCode?
        let flags = fullCheck ? kSecCSStrictValidate | kSecCSDoNotValidateResources : kSecCSBasicValidateOnly
        guard SecRequirementCreateWithString(identity as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: flags), requirement) == errSecSuccess
        else { throw BlenderSetupError.invalidSignature }
        return installation
    }

    @MainActor
    static func open(_ source: URL, in installation: BlenderInstallation) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        // Another Blender version may be running with the same bundle identifier.
        configuration.createsNewApplicationInstance = true
        _ = try await NSWorkspace.shared.open([source], withApplicationAt: installation.appURL, configuration: configuration)
    }

    @concurrent
    static func inspect(installation: BlenderInstallation, source: URL, directory: URL) async throws -> BlenderInspection {
        try Task.checkCancellation()
        _ = try validate(installation.appURL, fullCheck: true)
        return try await BlenderRenderService.inspect(executable: installation.executableURL, source: source, directory: directory)
    }

    @concurrent
    static func render(
        installation: BlenderInstallation, source: URL, directory: URL, scene: BlenderScene,
        transparent: Bool, progress: @escaping @Sendable (BlenderRenderProgress) -> Void
    ) async throws -> BlenderRenderResult {
        try await render(installation: installation, source: source, directory: directory, scene: scene,
                         transparent: transparent, texts: [:], fonts: [:], progress: progress)
    }

    /// A language variant: replace text-object bodies and fonts by node ID before rendering.
    @concurrent
    static func render(
        installation: BlenderInstallation, source: URL, directory: URL, scene: BlenderScene,
        transparent: Bool, texts: [String: String], fonts: [String: String],
        progress: @escaping @Sendable (BlenderRenderProgress) -> Void
    ) async throws -> BlenderRenderResult {
        try Task.checkCancellation()
        _ = try validate(installation.appURL, fullCheck: true)
        return try await BlenderRenderService.render(
            executable: installation.executableURL, source: source, directory: directory,
            scene: scene, transparent: transparent, texts: texts, fonts: fonts, progress: progress
        )
    }
}

@MainActor @Observable
final class BlenderInstallationService {
    static let shared = BlenderInstallationService()
    private let installationKey = "Blender.selectedApplication"
    private(set) var installation: BlenderInstallation?
    private(set) var tested = false
    @ObservationIgnored private var discovery: Task<Void, Never>?

    private init() { refresh() }

    /// Settings, document windows and editor actions can request detection together.
    /// Share one scan and keep filesystem and signature checks off the main actor.
    @discardableResult
    func refresh() -> Task<Void, Never> {
        if let discovery { return discovery }
        let preferred = UserDefaults.standard.url(forKey: installationKey)
        let task = Task {
            let current = await Self.detect(preferred: preferred)
            guard !Task.isCancelled else { return }
            discovery = nil
            if installation?.appURL.path != current?.appURL.path || installation?.version != current?.version {
                installation = current
                tested = false
            }
        }
        discovery = task
        return task
    }

    @concurrent
    private static func detect(preferred: URL?) async -> BlenderInstallation? {
        BlenderProvider.discover(preferred: preferred)
    }

    func install(at destination: URL, report: @escaping @Sendable (BlenderSetupProgress) -> Void) async throws {
        try await BlenderInstaller.download(to: destination, report: report)
        do {
            report(.testing)
            try await connect(destination)
            // The persistent selection is authoritative. This marker only enables fallback discovery.
            try? Data().write(to: BlenderProvider.readyMarker(for: destination), options: .atomic)
        } catch {
            // download() only returns after creating a new version directory exclusively.
            await BlenderInstaller.discardFailedInstall(at: destination)
            throw error
        }
    }

    func connect(_ candidate: URL) async throws {
        if candidate.path == installation?.appURL.path { tested = false }
        let checked = try await BlenderInstaller.test(candidate)
        try Task.checkCancellation()
        // An older scan must never replace a newly selected, tested application.
        discovery?.cancel()
        discovery = nil
        UserDefaults.standard.set(checked.appURL, forKey: installationKey)
        installation = checked
        tested = true
    }
}
