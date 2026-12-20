import Darwin
import Foundation
import Observation

/// What this Mac can do for local generation.
nonisolated struct LocalVideoHardware: Sendable, Equatable {
    let isAppleSilicon: Bool
    let physicalMemoryBytes: UInt64

    var physicalMemoryGB: Int { Int((Double(physicalMemoryBytes) / 1_073_741_824).rounded()) }

    static let current: LocalVideoHardware = {
        // `hw.optional.arm64` is 1 on Apple silicon even when the app runs
        // under Rosetta, where `#if arch(arm64)` alone would be misleading.
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let arm = sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
        return LocalVideoHardware(isAppleSilicon: arm, physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory)
    }()

    /// Free space for large, user-initiated writes on the volume holding `url`.
    static func availableDiskBytes(at url: URL) -> Int64 {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe.deleteLastPathComponent()
        }
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }
}

/// A file that failed a check, and why.
nonisolated struct LocalModelProblem: Hashable, Sendable {
    enum Kind: String, Sendable { case missing, wrongSize, damaged }
    let file: LocalModelFile
    let kind: Kind

    var description: String {
        switch kind {
        case .missing: return String(localized: "\(file.component.displayName) is missing (\(file.path)).")
        case .wrongSize: return String(localized: "\(file.component.displayName) is incomplete (\(file.path)).")
        case .damaged: return String(localized: "\(file.component.displayName) is damaged (\(file.path)).")
        }
    }
}

nonisolated struct LocalModelDownloadProgress: Equatable, Sendable {
    var downloadedBytes: Int64
    var totalBytes: Int64
    var bytesPerSecond: Double?
    var currentFile: String

    var fraction: Double { totalBytes > 0 ? min(1, Double(downloadedBytes) / Double(totalBytes)) : 0 }

    var etaSeconds: Double? {
        guard let rate = bytesPerSecond, rate.isFinite, rate > 0, downloadedBytes < totalBytes else { return nil }
        return Double(max(0, totalBytes - downloadedBytes)) / rate
    }
}

nonisolated struct LocalModelVerifyProgress: Equatable, Sendable {
    var verifiedBytes: Int64
    var totalBytes: Int64
    var currentFile: String
    var fraction: Double { totalBytes > 0 ? min(1, Double(verifiedBytes) / Double(totalBytes)) : 0 }
}

/// The activated installation of one model.
nonisolated struct InstalledLocalModel: Codable, Equatable, Sendable {
    let modelID: String
    let revision: String
    let runtimeVersion: String
    let installedAt: Date
    /// Absolute directory the worker loads from.
    var directory: URL = URL(fileURLWithPath: "/")

    private enum CodingKeys: String, CodingKey { case modelID, revision, runtimeVersion, installedAt }
}

/// Owns downloading, verifying, activating, repairing and removing local
/// video models under Application Support.
///
/// Layout per model:
/// ```
/// RxLab/Models/Video/<model>/active.json        → the activated revision
/// RxLab/Models/Video/<model>/versions/<rev>/…   → verified, in use
/// RxLab/Models/Video/<model>/staging/<rev>/…    → in progress (.part files)
/// ```
/// A download never writes into `versions/`. Only a fully verified staging
/// tree is renamed into place, and the previous version is deleted only after
/// the new one is active, so a failed update leaves the old install working.
@MainActor
@Observable
final class LocalVideoModelManager {
    static let shared = LocalVideoModelManager()

    enum Phase: Equatable {
        case notInstalled
        case downloading(LocalModelDownloadProgress)
        case paused(LocalModelDownloadProgress)
        case verifying(LocalModelVerifyProgress)
        case ready(InstalledLocalModel)
        /// Installed, but a quick or full check found problems. Repair fixes them.
        case damaged(InstalledLocalModel, [LocalModelProblem])
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .downloading, .verifying: return true
            default: return false
            }
        }
    }

    private(set) var packages: [HubModelPackage] = [] {
        didSet { discoveredModels = packages.compactMap { $0.videoModel } }
    }
    private(set) var discoveredModels: [LocalVideoModelDescriptor] = []
    var videoModels: [LocalVideoModelDescriptor] { discoveredModels + LocalVideoModelCatalog.bundled }
    private(set) var phases: [String: Phase] = [:]
    /// Set while a full checksum pass runs on an installed model.
    private(set) var checkingModelID: String?

    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var pauseRequested: Set<String> = []
    @ObservationIgnored let root: URL
    @ObservationIgnored let hardware: LocalVideoHardware
    /// Injected so tests and the queue can veto removal while rendering.
    @ObservationIgnored var isModelInUse: (String) -> Bool = { LocalVideoGenerationQueue.shared.isUsingModel($0) }

    init(root: URL = FileStorage.videoModelsDir,
         hardware: LocalVideoHardware = .current) {
        self.root = root
        self.hardware = hardware
        refresh()
    }

    private(set) var configuringID: String?
    private(set) var setupMessage = ""
    private(set) var setupFailures: [String: String] = [:]

    func setupRequired(_ model: LocalVideoModelDescriptor) -> Bool {
        guard let runtime = model.pythonRuntime, case .ready(let installation) = phase(for: model) else { return false }
        return configuringID == model.id || !runtime.isPrepared(installation)
    }

    func configureRuntime(_ model: LocalVideoModelDescriptor) throws {
        guard let runtime = model.pythonRuntime, case .ready(let installation) = phase(for: model),
              installation.revision == model.revision, quickProblems(model, installed: installation).isEmpty else {
            throw LocalVideoGenError.modelNotReady(model.displayName)
        }
        guard configuringID == nil, tasks[model.id] == nil, !LocalVideoGenerationQueue.shared.isBusy else {
            throw LocalModelDownloadError.modelInUse
        }
        if runtime.isPrepared(installation) { return }
        if let issue = compatibilityIssue(for: model) { throw LocalVideoGenError.unsupportedMac(issue) }
        guard availableDiskBytes() >= runtime.setupBytes else {
            throw LocalVideoGenError.workerFailed(String(localized: "Free more space for local video setup."))
        }
        setupFailures[model.id] = nil
        configuringID = model.id
        setupMessage = String(localized: "Preparing video runtime…")
        tasks[model.id] = Task {
            defer {
                tasks[model.id] = nil
                configuringID = nil
                setupMessage = ""
            }
            do {
                try await Task.detached(priority: .utility) { [self] in
                    try await runtime.prepare(installation) { message in
                        Task { @MainActor in
                            if self.configuringID == model.id { self.setupMessage = message }
                        }
                    }
                }.value
            } catch {
                setupFailures[model.id] = error.localizedDescription
            }
        }
    }

    // MARK: - Queries

    func phase(for model: any ModelPackage) -> Phase {
        phases[model.id] ?? .notInstalled
    }

    /// The installation a render may load from, or nil when the model is not
    /// ready. Never returns a damaged or in-progress install.
    func readyInstallation(for model: LocalVideoModelDescriptor) -> InstalledLocalModel? {
        if let runtime = model.pythonRuntime {
            guard configuringID != model.id, case .ready(let installed) = phase(for: model),
                  installed.revision == model.revision, runtime.isPrepared(installed) else { return nil }
            return installed
        }
        if case .ready(let installed) = phase(for: model) { return installed }
        // An update or repair being downloaded leaves the active version usable.
        if phase(for: model).isBusy || isPaused(model), let installed = activeInstallation(model),
           quickProblems(model, installed: installed).isEmpty {
            return installed
        }
        return nil
    }

    func isPaused(_ model: any ModelPackage) -> Bool {
        if case .paused = phase(for: model) { return true }
        return false
    }

    func compatibilityIssue(for model: LocalVideoModelDescriptor) -> String? {
        guard hardware.isAppleSilicon else { return LocalModelDownloadError.unsupportedMac.errorDescription }
        if hardware.physicalMemoryGB < model.minimumMemoryGB {
            return String(localized: "\(model.displayName) needs at least \(model.minimumMemoryGB) GB of memory. This Mac has \(hardware.physicalMemoryGB) GB.")
        }
        return nil
    }

    func availableDiskBytes() -> Int64 { LocalVideoHardware.availableDiskBytes(at: root) }

    func modelDirectory(_ model: any ModelPackage) -> URL {
        root.appendingPathComponent(model.id, isDirectory: true)
    }

    private func versionDirectory(_ model: any ModelPackage, revision: String) -> URL {
        modelDirectory(model).appendingPathComponent("versions", isDirectory: true).appendingPathComponent(revision, isDirectory: true)
    }

    private func stagingDirectory(_ model: any ModelPackage) -> URL {
        modelDirectory(model).appendingPathComponent("staging", isDirectory: true).appendingPathComponent(model.revision, isDirectory: true)
    }

    private func activeManifestURL(_ model: any ModelPackage) -> URL {
        modelDirectory(model).appendingPathComponent("active.json")
    }

    private func stagingStateURL(_ model: any ModelPackage) -> URL {
        stagingDirectory(model).appendingPathComponent(".film-studio-verified.json")
    }

    // MARK: - Refresh

    func add(_ package: HubModelPackage) throws {
        try package.validate()
        if !packages.contains(where: { $0.id == package.id }) {
            let folder = modelDirectory(package)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(package).write(to: folder.appending(path: "package.json"), options: .atomic)
            packages.insert(package, at: 0)
        }
        install(package.videoModel.map { $0 as any ModelPackage } ?? package)
    }

    /// Rebuild model phases from manifests and file sizes without hashing.
    func refresh() {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        packages = folders.compactMap { folder in
            guard folder.lastPathComponent.hasPrefix("hf-") || folder.lastPathComponent.hasPrefix("local-"),
                  let data = try? Data(contentsOf: folder.appending(path: "package.json")),
                  let package = try? JSONDecoder().decode(HubModelPackage.self, from: data),
                  (try? package.validate()) != nil, package.id == folder.lastPathComponent else { return nil }
            return package
        }.sorted { $0.repository < $1.repository }
        for package in packages where tasks[package.id] == nil { phases[package.id] = diskPhase(package) }
        for model in LocalVideoModelCatalog.bundled where tasks[model.id] == nil {
            phases[model.id] = diskPhase(model)
        }
    }

    private func diskPhase(_ model: any ModelPackage) -> Phase {
        let staged = stagedBytes(model)
        if staged > 0 {
            return .paused(LocalModelDownloadProgress(downloadedBytes: staged, totalBytes: model.downloadSize,
                                                      bytesPerSecond: nil, currentFile: ""))
        }
        guard let installed = activeInstallation(model) else { return .notInstalled }
        let problems = quickProblems(model, installed: installed)
        return problems.isEmpty ? .ready(installed) : .damaged(installed, problems)
    }

    func activeInstallation(_ model: any ModelPackage) -> InstalledLocalModel? {
        guard let data = try? Data(contentsOf: activeManifestURL(model)),
              var installed = try? JSONDecoder.iso.decode(InstalledLocalModel.self, from: data),
              installed.modelID == model.id, HubModelPackage.isRevision(installed.revision) else { return nil }
        installed.directory = versionDirectory(model, revision: installed.revision)
        return installed
    }

    /// Presence and size of every required file. Hashes are checked when the
    /// files are installed, and again on Verify or Repair.
    func quickProblems(_ model: any ModelPackage, installed: InstalledLocalModel) -> [LocalModelProblem] {
        model.files.compactMap { file in
            let url = installed.directory.appendingPathComponent(file.path)
            guard FileManager.default.fileExists(atPath: url.path) else { return LocalModelProblem(file: file, kind: .missing) }
            return HuggingFaceDownloader.fileSize(url) == file.size ? nil : LocalModelProblem(file: file, kind: .wrongSize)
        }
    }

    private func stagedBytes(_ model: any ModelPackage) -> Int64 {
        let dir = stagingDirectory(model)
        guard FileManager.default.fileExists(atPath: dir.path) else { return 0 }
        return model.files.reduce(Int64(0)) { sum, file in
            let final = dir.appendingPathComponent(file.path)
            let part = Self.partURL(final)
            return sum + max(HuggingFaceDownloader.fileSize(final), HuggingFaceDownloader.fileSize(part))
        }
    }

    // MARK: - Actions

    /// Publish the snapshot and its manifests together. Never replace a
    /// download, a working install or another import that won the race.
    func importModel(_ source: LocalModelSource,
                     progress: @escaping @Sendable (LocalModelVerifyProgress) -> Void = { _ in }) async throws {
        let fm = FileManager.default
        let scratch = root.appending(path: ".import-" + UUID().uuidString)
        let staging = scratch.appending(path: "files")
        defer { try? fm.removeItem(at: scratch) }
        let job = Task.detached(priority: .utility) { try source.prepare(at: staging, progress: progress) }
        let model = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation()
        let target = modelDirectory(model)
        guard tasks[model.id] == nil, !fm.fileExists(atPath: target.path) else {
            throw LocalModelSource.Failure.duplicate
        }
        if let video = model as? LocalVideoModelDescriptor, isModelInUse(video.id) {
            throw LocalModelDownloadError.modelInUse
        }
        let versions = scratch.appending(path: "versions")
        try fm.createDirectory(at: versions, withIntermediateDirectories: true)
        try fm.moveItem(at: staging, to: versions.appending(component: model.revision))
        let installed = InstalledLocalModel(modelID: model.id, revision: model.revision,
                                             runtimeVersion: model.runtimeVersion, installedAt: Date())
        try JSONEncoder.iso.encode(installed).write(to: scratch.appending(path: "active.json"))
        if let package = model as? HubModelPackage {
            try JSONEncoder().encode(package).write(to: scratch.appending(path: "package.json"))
        }
        try fm.moveItem(at: scratch, to: target)
        if let package = model as? HubModelPackage { packages.insert(package, at: 0) }
        phases[model.id] = diskPhase(model)
    }

    /// Downloads, verifies and activates the catalog revision. Also resumes a
    /// paused download and repairs a damaged install: files already present
    /// and matching their checksum are kept, everything else is fetched.
    func install(_ model: any ModelPackage) {
        guard tasks[model.id] == nil, !model.id.hasPrefix("local-") else { return }
        if let video = model as? LocalVideoModelDescriptor, let issue = compatibilityIssue(for: video) { phases[model.id] = .failed(issue); return }
        phases[model.id] = .downloading(.init(downloadedBytes: stagedBytes(model), totalBytes: model.downloadSize, bytesPerSecond: nil, currentFile: ""))
        pauseRequested.remove(model.id)
        let previous = activeInstallation(model)
        tasks[model.id] = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.runInstall(model, previous: previous)
            } catch is CancellationError {
                if self.pauseRequested.remove(model.id) != nil {
                    self.phases[model.id] = self.diskPhase(model)
                } else {
                    // Cancelled outright: discard staging, keep any working version.
                    try? FileManager.default.removeItem(at: self.stagingDirectory(model))
                    self.phases[model.id] = self.diskPhase(model)
                }
            } catch {
                self.phases[model.id] = .failed(error.localizedDescription)
            }
            self.tasks[model.id] = nil
        }
    }

    /// Stops the transfer and keeps everything downloaded so far.
    func pause(_ model: any ModelPackage) {
        guard let task = tasks[model.id] else { return }
        pauseRequested.insert(model.id)
        task.cancel()
    }

    /// Stops the transfer and deletes the partial download. An installed
    /// version stays active.
    func cancel(_ model: any ModelPackage) {
        if let task = tasks[model.id] {
            pauseRequested.remove(model.id)
            task.cancel()
        } else {
            try? FileManager.default.removeItem(at: stagingDirectory(model))
            phases[model.id] = diskPhase(model)
        }
    }

    /// Deletes the model. Generated videos live inside each film package and
    /// are unaffected.
    func remove(_ model: any ModelPackage) throws {
        guard !isModelInUse(model.id) else { throw LocalModelDownloadError.modelInUse }
        guard tasks[model.id] == nil else { throw LocalModelDownloadError.modelInUse }
        let directory = modelDirectory(model)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        setupFailures[model.id] = nil
        packages.removeAll { $0.id == model.id }
        phases[model.id] = .notInstalled
    }

    /// Hashes every file of the active install. Damaged files flip the model
    /// to `.damaged` so Repair can replace just those.
    func verifyInstalled(_ model: any ModelPackage, onSuccess: @escaping @MainActor () -> Void = {}) {
        guard tasks[model.id] == nil, let installed = activeInstallation(model) else { return }
        phases[model.id] = .verifying(.init(verifiedBytes: 0, totalBytes: model.downloadSize, currentFile: ""))
        checkingModelID = model.id
        tasks[model.id] = Task { [weak self] in
            guard let self else { return }
            let total = model.downloadSize
            var done: Int64 = 0
            var problems = self.quickProblems(model, installed: installed)
            for file in model.files where !problems.contains(where: { $0.file == file }) {
                self.phases[model.id] = .verifying(.init(verifiedBytes: done, totalBytes: total, currentFile: file.path))
                let url = installed.directory.appendingPathComponent(file.path)
                let base = done
                let hash = try? await Self.hash(url, file: file) { bytes in
                    Task { @MainActor in
                        guard self.tasks[model.id] != nil else { return }
                        self.phases[model.id] = .verifying(.init(verifiedBytes: base + bytes, totalBytes: total, currentFile: file.path))
                    }
                }
                if Task.isCancelled { break }
                if hash != file.digest { problems.append(LocalModelProblem(file: file, kind: .damaged)) }
                done += file.size
            }
            self.phases[model.id] = problems.isEmpty ? .ready(installed) : .damaged(installed, problems)
            if problems.isEmpty && !Task.isCancelled { onSuccess() }
            self.checkingModelID = nil
            self.tasks[model.id] = nil
        }
    }

    // MARK: - Install pipeline

    private func runInstall(_ model: any ModelPackage, previous: InstalledLocalModel?) async throws {
        let fm = FileManager.default
        let staging = stagingDirectory(model)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        var verified = loadStagingState(model)

        // Seed staging from the working install so a repair or an update only
        // downloads what is missing or different. APFS clones these copies, so
        // no extra space is used until a file is replaced.
        if let previous {
            for file in model.files {
                let dest = staging.appendingPathComponent(file.path)
                let src = previous.directory.appendingPathComponent(file.path)
                guard !fm.fileExists(atPath: dest.path), !fm.fileExists(atPath: Self.partURL(dest).path),
                      fm.fileExists(atPath: src.path) else { continue }
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.copyItem(at: src, to: dest)
            }
        }

        for file in model.files {
            let dest = staging.appending(path: file.path)
            if fm.fileExists(atPath: dest.path), HuggingFaceDownloader.fileSize(dest) != file.size {
                try fm.removeItem(at: dest)
            }
            guard !fm.fileExists(atPath: dest.path) else { continue }
            verified.remove(file.path)
            guard file.gitBlobID == nil else { continue }
            phases[model.id] = .verifying(.init(verifiedBytes: 0, totalBytes: file.size, currentFile: file.path))
            if try await SharedModelStorage.reuse(sha256: file.sha256, size: file.size, at: dest, progress: { [weak self] bytes in
                Task { @MainActor [weak self] in
                    guard let self, self.tasks[model.id] != nil else { return }
                    self.phases[model.id] = .verifying(.init(verifiedBytes: bytes, totalBytes: file.size, currentFile: file.path))
                }
            }) {
                try? fm.removeItem(at: Self.partURL(dest))
                verified.insert(file.path)
            }
        }
        try Task.checkCancellation()
        try checkDiskSpace(model, staging: staging)

        // Two rounds: a file that fails its checksum is deleted and fetched
        // once more before the install is reported as failed.
        for round in 0..<2 {
            try await downloadMissing(model, staging: staging)
            let damaged = try await verifyStaging(model, staging: staging, verified: &verified)
            if damaged.isEmpty { break }
            for file in damaged { try? fm.removeItem(at: staging.appendingPathComponent(file.path)) }
            if round == 1 { throw LocalModelDownloadError.checksumMismatch(path: damaged[0].path) }
        }

        try Task.checkCancellation()
        try activate(model, staging: staging, previous: previous)
    }

    private func checkDiskSpace(_ model: any ModelPackage, staging: URL) throws {
        let remaining = model.files.reduce(Int64(0)) { sum, file in
            let url = staging.appendingPathComponent(file.path)
            let have = max(HuggingFaceDownloader.fileSize(url), HuggingFaceDownloader.fileSize(Self.partURL(url)))
            return sum + max(0, file.size - have)
        }
        guard remaining > 0 else { return }
        // Leave headroom so the system and the editor are not starved.
        let required = remaining + 2 * 1_073_741_824
        let available = availableDiskBytes()
        if available < required {
            throw LocalModelDownloadError.insufficientDisk(required: required, available: available)
        }
    }

    private func downloadMissing(_ model: any ModelPackage, staging: URL) async throws {
        let downloader = HuggingFaceDownloader()
        defer { downloader.finish() }
        let total = model.downloadSize
        var staged = stagedBytes(model)
        let meter = TransferMeter(staged: staged, total: total)
        let modelID = model.id
        phases[modelID] = .downloading(meter.snapshot())
        // Sample the latest bytes instead of queuing a MainActor job per network chunk.
        // The final snapshot and phase changes bypass this timer.
        let updates = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(500))
                try Task.checkCancellation()
                let progress = meter.snapshot()
                if phases[modelID] != .downloading(progress) {
                    phases[modelID] = .downloading(progress)
                }
            }
        }
        defer { updates.cancel() }
        for file in model.files {
            let dest = staging.appendingPathComponent(file.path)
            if FileManager.default.fileExists(atPath: dest.path), HuggingFaceDownloader.fileSize(dest) == file.size {
                continue
            }
            try Task.checkCancellation()
            let part = Self.partURL(dest)
            // Count all previously staged files, including files later in the manifest.
            let base = staged - HuggingFaceDownloader.fileSize(part)
            var attempt = 0
            while true {
                try Task.checkCancellation()
                do {
                    try await downloader.download(model.downloadURL(for: file), to: part, expectedSize: file.size) { bytes in
                        meter.record(base + bytes, file: file.path)
                    }
                    break
                } catch let error as URLError where error.code != .cancelled && attempt < 4 {
                    // Transient network failure: back off, then resume from the .part file.
                    attempt += 1
                    try await Task.sleep(for: .seconds(Double(1 << attempt)))
                }
            }
            try FileManager.default.moveItem(at: part, to: dest)
            staged = base + file.size
        }
        phases[model.id] = .downloading(.init(downloadedBytes: total, totalBytes: total, bytesPerSecond: nil, currentFile: ""))
    }

    /// Hashes each staged file not yet verified and persists the result, so a
    /// paused install never hashes the same 11 GB file twice.
    private func verifyStaging(_ model: any ModelPackage, staging: URL,
                               verified: inout Set<String>) async throws -> [LocalModelFile] {
        let total = model.downloadSize
        var done: Int64 = 0
        var damaged: [LocalModelFile] = []
        for file in model.files {
            try Task.checkCancellation()
            let url = staging.appendingPathComponent(file.path)
            if verified.contains(file.path), HuggingFaceDownloader.fileSize(url) == file.size {
                done += file.size
                continue
            }
            phases[model.id] = .verifying(.init(verifiedBytes: done, totalBytes: total, currentFile: file.path))
            let base = done
            let hash = try await Self.hash(url, file: file) { [weak self] bytes in
                Task { @MainActor [weak self] in
                    guard let self, self.tasks[model.id] != nil else { return }
                    self.phases[model.id] = .verifying(.init(verifiedBytes: base + bytes, totalBytes: total, currentFile: file.path))
                }
            }
            if hash == file.digest {
                verified.insert(file.path)
                saveStagingState(model, verified: verified)
            } else {
                verified.remove(file.path)
                damaged.append(file)
            }
            done += file.size
        }
        return damaged
    }

    private func activate(_ model: any ModelPackage, staging: URL, previous: InstalledLocalModel?) throws {
        let fm = FileManager.default
        guard !isModelInUse(model.id) else { throw LocalModelDownloadError.modelInUse }
        try? fm.removeItem(at: stagingStateURL(model))
        let target = versionDirectory(model, revision: model.revision)
        let trash = modelDirectory(model).appendingPathComponent("trash-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: target.path) { try fm.moveItem(at: target, to: trash) }
        do {
            try fm.moveItem(at: staging, to: target)
        } catch {
            // Put the working version back before reporting the failure.
            if fm.fileExists(atPath: trash.path) { try? fm.moveItem(at: trash, to: target) }
            throw error
        }

        let manifest = InstalledLocalModel(modelID: model.id, revision: model.revision,
                                           runtimeVersion: model.runtimeVersion, installedAt: Date())
        // Written atomically: until this rename lands, `active.json` still
        // names the previous revision.
        try JSONEncoder.iso.encode(manifest).write(to: activeManifestURL(model), options: .atomic)

        try? fm.removeItem(at: trash)
        if let previous, previous.revision != model.revision { try? fm.removeItem(at: previous.directory) }
        try? fm.removeItem(at: staging.deletingLastPathComponent())

        var installed = manifest
        installed.directory = target
        phases[model.id] = .ready(installed)
    }

    // MARK: - Helpers

    static func partURL(_ url: URL) -> URL { url.appendingPathExtension("part") }

    private static func hash(_ url: URL, file: LocalModelFile, onBytes: @escaping @Sendable (Int64) -> Void) async throws -> String {
        let job = Task.detached(priority: .utility) {
            var lastReport: Int64 = 0
            if file.gitBlobID != nil { return try FileHasher.gitBlob(of: url) }
            return try FileHasher.sha256(of: url) { bytes in
                if bytes - lastReport >= 64 << 20 { lastReport = bytes; onBytes(bytes) }
            }
        }
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    private func loadStagingState(_ model: any ModelPackage) -> Set<String> {
        guard let data = try? Data(contentsOf: stagingStateURL(model)),
              let paths = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(paths)
    }

    private func saveStagingState(_ model: any ModelPackage, verified: Set<String>) {
        try? JSONEncoder().encode(verified.sorted()).write(to: stagingStateURL(model), options: .atomic)
    }
}

/// Sliding-window transfer rate, smoothed over the last few seconds.
nonisolated final class TransferMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [(time: TimeInterval, bytes: Int64)] = []
    private var progress: LocalModelDownloadProgress

    init(staged: Int64, total: Int64) {
        progress = .init(downloadedBytes: staged, totalBytes: total, bytesPerSecond: nil, currentFile: "")
    }

    func record(_ bytes: Int64, file: String) {
        lock.withLock {
            // A server may ignore a resume request and restart the file.
            if bytes < progress.downloadedBytes { samples.removeAll() }
            progress.downloadedBytes = bytes
            progress.currentFile = file
        }
    }

    func snapshot(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> LocalModelDownloadProgress {
        lock.withLock {
            let bytes = progress.downloadedBytes
            samples.append((time, bytes))
            samples.removeAll { time - $0.time > 5 }
            progress.bytesPerSecond = nil
            if let first = samples.first, time - first.time >= 0.5, bytes > first.bytes {
                progress.bytesPerSecond = Double(bytes - first.bytes) / (time - first.time)
            }
            return progress
        }
    }
}

extension JSONEncoder {
    nonisolated static var iso: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    nonisolated static var iso: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
