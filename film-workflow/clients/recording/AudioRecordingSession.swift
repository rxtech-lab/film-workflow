import AppKit
@preconcurrency import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import SwiftData
import VideoEditorCore

@MainActor
@Observable
final class AudioRecordingSession {
    static let shared = AudioRecordingSession()

    nonisolated static let systemInputID = "system-laptop-audio"

    enum Phase: String, Equatable {
        case idle
        case recording
        case paused
        case finalizing
    }

    private(set) var phase: Phase = .idle
    private(set) var project: AudioRecordingProject?
    private(set) var document: ProjectDocument?
    var settings = AudioRecordingSettings()

    private(set) var elapsed: TimeInterval = 0
    private(set) var inputLevels: [String: Double] = [:]
    private(set) var inputDBFS: [String: Double] = [:]
    private(set) var combinedLevel: Double = 0
    private(set) var combinedDBFS: Double = -60
    /// Live scrolling amplitude samples (0...1) rendered as a soundwave while monitoring and recording.
    private(set) var liveWaveform: [Float] = []
    private(set) var error: String?
    private(set) var statusMessage: String?
    private(set) var lastRecordedTake: AudioRecordingTake?
    private(set) var isApplyingDenoise = false
    private(set) var denoiseProgress: Double = 0

    var isActive: Bool { phase != .idle }
    var canStart: Bool {
        phase == .idle && settings.hasAnyInput && hasRequiredMicrophoneAccess
    }

    var hasRequiredMicrophoneAccess: Bool {
        guard !settings.microphoneIDs.isEmpty else { return true }
        return RecordingPermissions.shared.microphoneGranted
    }

    private let maxWaveformSamples = 220
    private let clock = RecordingClock()
    private var micCaptures: [String: AudioMicCaptureNode] = [:]
    private var systemTap: RecordingAudioTap?
    private var activeRecorders: [(id: String, name: String, recorder: AudioPCMStreamRecorder)] = []
    private var tempDirectory: URL?
    private var waveTimerTask: Task<Void, Never>?
    private var isMonitoring = false
    private let meterState = AudioLiveMeterState()

    // MARK: - Session Binding & Monitoring

    func bind(project: AudioRecordingProject, document: ProjectDocument) {
        if isActive, self.project?.id != project.id {
            return
        }
        self.project = project
        self.document = document
        var loaded = project.settings
        RecordingSources.shared.refreshDevices()
        // Drop any disconnected mics only when nothing is selected yet, or preselect default mic if completely empty.
        if !loaded.hasAnyInput, let defaultMic = defaultMicrophoneID() {
            loaded.microphoneIDs = [defaultMic]
            project.settings = loaded
            try? document.container.mainContext.save()
        }
        self.settings = loaded
        self.error = nil
        self.lastRecordedTake = project.visibleTakes.max { $0.createdAt < $1.createdAt }
        startMonitoringIfIdle()
    }

    func persistSettings() {
        guard let project, let document else { return }
        project.settings = settings
        try? document.container.mainContext.save()
        if phase == .idle {
            syncMonitoringInputs()
        }
    }

    func toggleMicrophone(_ id: String) {
        guard !isActive else { return }
        if settings.microphoneIDs.contains(id) {
            settings.microphoneIDs.removeAll { $0 == id }
        } else {
            settings.microphoneIDs.append(id)
        }
        error = nil
        persistSettings()
    }

    func setLaptopAudioEnabled(_ enabled: Bool) {
        guard !isActive else { return }
        settings.includeLaptopAudio = enabled
        error = nil
        persistSettings()
    }

    func setSystemAudioMode(_ mode: AudioRecordingSystemAudioMode) {
        guard !isActive else { return }
        settings.systemAudioMode = mode
        error = nil
        persistSettings()
    }

    func toggleApplication(_ bundleID: String) {
        guard !isActive else { return }
        if settings.applicationBundleIDs.contains(bundleID) {
            settings.applicationBundleIDs.removeAll { $0 == bundleID }
        } else {
            settings.applicationBundleIDs.append(bundleID)
        }
        error = nil
        persistSettings()
    }

    func defaultMicrophoneID() -> String? {
        if let defaultDevice = AVCaptureDevice.default(for: .audio) {
            return defaultDevice.uniqueID
        }
        return RecordingSources.shared.microphones.first?.id
    }

    func startMonitoringIfIdle() {
        guard phase == .idle else { return }
        isMonitoring = true
        syncMonitoringInputs()
        startWaveformLoop()
    }

    func stopMonitoring() {
        guard phase == .idle else { return }
        isMonitoring = false
        waveTimerTask?.cancel()
        waveTimerTask = nil
        teardownInputs()
        inputLevels = [:]
        inputDBFS = [:]
        combinedLevel = 0
        combinedDBFS = -60
        liveWaveform = []
    }

    // MARK: - Recording Lifecycle

    func startRecording() async {
        guard phase == .idle, project != nil, document != nil else { return }
        guard settings.hasAnyInput else {
            error = "Select at least one microphone or enable Laptop Audio."
            return
        }
        if settings.systemAudioMode == .selectedApps && settings.applicationBundleIDs.isEmpty {
            error = "Select at least one app for Laptop Audio, or switch to All Laptop Audio."
            return
        }

        error = nil
        statusMessage = nil

        if !settings.microphoneIDs.isEmpty {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            RecordingPermissions.shared.refresh()
            guard granted else {
                error = "Allow Microphone access in System Settings to record."
                return
            }
        }

        do {
            let takeTempDir = FileStorage.tempDir.appendingPathComponent("audio-rec-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: takeTempDir, withIntermediateDirectories: true)
            self.tempDirectory = takeTempDir

            // Ensure capture nodes are live for all selected inputs.
            try await setupCaptureInputsForRecording(tempDir: takeTempDir)

            clock.reset()
            elapsed = 0
            liveWaveform = []
            phase = .recording
            persistSettings()
            startWaveformLoop()
        } catch {
            self.error = error.localizedDescription
            cleanupTempRecorders()
            phase = .idle
            syncMonitoringInputs()
        }
    }

    func pauseRecording() {
        guard phase == .recording else { return }
        clock.pause()
        phase = .paused
    }

    func resumeRecording() {
        guard phase == .paused else { return }
        clock.resume()
        phase = .recording
    }

    func stopRecording() async {
        guard phase == .recording || phase == .paused else { return }
        let capturedSettings = settings
        let targetProject = project
        let targetDocument = document

        phase = .finalizing
        statusMessage = "Mixing & encoding audio…"
        clock.pause()

        // Detach recorders from live inputs immediately so no more buffers arrive.
        for capture in micCaptures.values {
            capture.setRecorder(nil)
        }
        teardownSystemTap()

        let finishedRecorders = activeRecorders
        activeRecorders = []

        do {
            var streams: [RecordedAudioStream] = []
            for entry in finishedRecorders {
                if let snapshot = await entry.recorder.finish() {
                    streams.append(RecordedAudioStream(
                        url: snapshot.url,
                        startOffsetSeconds: snapshot.startOffset,
                        gain: 1.0
                    ))
                }
            }

            guard !streams.isEmpty else {
                throw AudioExportError.noAudioInput
            }
            guard let project = targetProject, let document = targetDocument else {
                throw RecordingError.message("No open film document to save recording.")
            }

            let takeID = UUID()
            let ext = capturedSettings.format.fileExtension
            let relativeDir = "\(ProjectStorage.MediaKind.audioRecordings.rawValue)/\(project.id.uuidString)"
            let relativePath = "\(relativeDir)/\(takeID.uuidString).\(ext)"
            let destinationURL = document.storage.absoluteURL(for: relativePath)

            let duration = try await AudioRecordingExporter.mixAndExport(
                streams: streams,
                to: destinationURL,
                format: capturedSettings.format,
                quality: capturedSettings.quality,
                channelMode: capturedSettings.channelMode
            )

            let takeNumber = project.takes.count + 1
            let takeName = "\(project.name) \(takeNumber)"
            let inputSummary = buildInputSummary(for: capturedSettings)

            let take = AudioRecordingTake(
                name: takeName,
                audioFilePath: relativePath,
                durationSeconds: max(0.01, duration),
                format: capturedSettings.format,
                quality: capturedSettings.quality,
                channelMode: capturedSettings.channelMode,
                inputSummary: inputSummary,
                project: project
            )
            take.id = takeID
            take.sampleRate = AudioRecordingExporter.effectiveSampleRate(
                for: capturedSettings.format,
                quality: capturedSettings.quality
            )
            take.denoiseStrength = capturedSettings.denoiseStrength

            document.container.mainContext.insert(take)
            project.updatedAt = Date()
            try document.container.mainContext.save()

            lastRecordedTake = take
            statusMessage = nil
        } catch {
            self.error = error.localizedDescription
            statusMessage = nil
        }

        cleanupTempDirectory()
        phase = .idle
        elapsed = 0
        if isMonitoring {
            syncMonitoringInputs()
            startWaveformLoop()
        } else {
            teardownInputs()
        }
    }

    func discardAndStopIfActive() async {
        guard phase == .recording || phase == .paused else { return }
        clock.pause()
        for capture in micCaptures.values {
            capture.setRecorder(nil)
        }
        teardownSystemTap()
        for entry in activeRecorders {
            _ = await entry.recorder.finish()
        }
        activeRecorders = []
        cleanupTempDirectory()
        phase = .idle
        elapsed = 0
        statusMessage = nil
    }

    // MARK: - Post-Recording Denoise

    func applyDenoise(
        to take: AudioRecordingTake,
        strength: Double,
        document: ProjectDocument
    ) async throws {
        guard !isApplyingDenoise else { return }
        isApplyingDenoise = true
        denoiseProgress = 0
        statusMessage = "Applying noise reduction…"
        defer {
            isApplyingDenoise = false
            denoiseProgress = 0
            statusMessage = nil
        }

        let sourceURL = take.originalAudioURL
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw AudioExportError.unreadableSource(sourceURL)
        }

        let format = take.formatEnum
        let quality = take.qualityEnum
        let projectDirID = take.project?.id.uuidString ?? "Standalone"
        let relativePath = "\(ProjectStorage.MediaKind.audioRecordings.rawValue)/\(projectDirID)/\(take.id.uuidString)-denoised-\(UUID().uuidString.prefix(8)).\(format.fileExtension)"
        let destinationURL = document.storage.absoluteURL(for: relativePath)

        let duration = try await AudioDenoiser.denoise(
            inputURL: sourceURL,
            outputURL: destinationURL,
            format: format,
            quality: quality,
            strength: strength
        ) { fraction in
            Task { @MainActor in
                AudioRecordingSession.shared.denoiseProgress = fraction
            }
        }

        let oldDenoised = take.denoisedAudioFilePath
        take.denoisedAudioFilePath = relativePath
        take.audioFilePath = relativePath
        take.isDenoiseApplied = true
        take.denoiseStrength = strength
        if duration > 0 { take.durationSeconds = duration }
        take.project?.updatedAt = Date()
        try document.container.mainContext.save()

        if let oldDenoised, oldDenoised != relativePath, oldDenoised != take.originalAudioFilePath {
            document.storage.deleteFile(at: oldDenoised)
        }
    }

    func revertDenoise(for take: AudioRecordingTake, document: ProjectDocument) throws {
        guard take.isDenoiseApplied else { return }
        take.audioFilePath = take.originalAudioFilePath
        take.isDenoiseApplied = false
        take.project?.updatedAt = Date()
        try document.container.mainContext.save()
    }

    // MARK: - Input Plumbing

    private func syncMonitoringInputs() {
        guard phase == .idle, isMonitoring else { return }
        let desiredMics = Set(RecordingPermissions.shared.microphoneGranted ? settings.microphoneIDs : [])

        // Stop mics no longer selected.
        for id in Array(micCaptures.keys) where !desiredMics.contains(id) {
            if let removed = micCaptures.removeValue(forKey: id) {
                Task.detached { removed.stop() }
            }
            meterState.remove(id: id)
            inputLevels.removeValue(forKey: id)
            inputDBFS.removeValue(forKey: id)
        }

        // Start newly selected mics for live level monitoring.
        for id in settings.microphoneIDs where desiredMics.contains(id) && micCaptures[id] == nil {
            do {
                let node = try AudioMicCaptureNode(deviceID: id) { [meterState] level, db in
                    meterState.update(id: id, level: level, dbfs: db)
                } onFailure: { [weak self] message in
                    Task { @MainActor [weak self] in self?.error = message }
                }
                micCaptures[id] = node
                Task.detached { node.start() }
            } catch {
                self.error = error.localizedDescription
            }
        }

        // System audio tap monitoring when enabled.
        teardownSystemTap()
        if settings.systemAudioMode != .off {
            do {
                try startSystemTap(recorder: nil)
            } catch {
                // Surface permission guidance smoothly without blocking mic setup.
                self.error = error.localizedDescription
            }
        } else {
            meterState.remove(id: Self.systemInputID)
            inputLevels.removeValue(forKey: Self.systemInputID)
            inputDBFS.removeValue(forKey: Self.systemInputID)
        }
    }

    private func setupCaptureInputsForRecording(tempDir: URL) async throws {
        let targetRate = AudioRecordingExporter.effectiveSampleRate(for: settings.format, quality: settings.quality)
        let targetChannels = settings.channelMode.channelCount
        activeRecorders = []

        // Ensure every selected microphone is running and attach a dedicated PCM recorder.
        for micID in settings.microphoneIDs {
            let node: AudioMicCaptureNode
            if let existing = micCaptures[micID] {
                node = existing
            } else {
                let created = try AudioMicCaptureNode(deviceID: micID) { [meterState] level, db in
                    meterState.update(id: micID, level: level, dbfs: db)
                } onFailure: { [weak self] message in
                    Task { @MainActor [weak self] in self?.error = message }
                }
                micCaptures[micID] = created
                await Task.detached { created.start() }.value
                node = created
            }

            let fileURL = tempDir.appendingPathComponent("mic-\(UUID().uuidString).caf")
            let recorder = try AudioPCMStreamRecorder(
                url: fileURL,
                sampleRate: Double(targetRate),
                channels: targetChannels,
                clock: clock
            )
            node.setRecorder(recorder)
            let micName = RecordingSources.shared.microphones.first { $0.id == micID }?.name ?? "Microphone"
            activeRecorders.append((id: micID, name: micName, recorder: recorder))
        }

        // Start system/laptop audio tap with its own PCM recorder if enabled.
        teardownSystemTap()
        if settings.systemAudioMode != .off {
            let fileURL = tempDir.appendingPathComponent("system-\(UUID().uuidString).caf")
            let recorder = try AudioPCMStreamRecorder(
                url: fileURL,
                sampleRate: Double(targetRate),
                channels: targetChannels,
                clock: clock
            )
            try startSystemTap(recorder: recorder)
            activeRecorders.append((id: Self.systemInputID, name: "Laptop Audio", recorder: recorder))
        }
    }

    private func startSystemTap(recorder: AudioPCMStreamRecorder?) throws {
        let processMap = RecordingAudioTap.processes()
        let selfBundleID = Bundle.main.bundleIdentifier ?? ""
        let tap: RecordingAudioTap
        switch settings.systemAudioMode {
        case .off:
            return
        case .allApps:
            let excluded = processMap[selfBundleID] ?? []
            tap = try RecordingAudioTap(processes: excluded, excluding: true) { [meterState, recorder] buffer in
                let db = RecordingAudioMeter.dBFS(buffer)
                let level = RecordingAudioMeter.normalized(fromDBFS: db)
                meterState.update(id: AudioRecordingSession.systemInputID, level: level, dbfs: db)
                recorder?.append(buffer, sourceClock: nil)
            }
        case .selectedApps:
            let targets = settings.applicationBundleIDs.flatMap { processMap[$0] ?? [] }
            guard !targets.isEmpty else {
                throw RecordingError.message("Selected apps are not currently producing audio. Play audio in the app or choose All Laptop Audio.")
            }
            tap = try RecordingAudioTap(processes: targets, excluding: false) { [meterState, recorder] buffer in
                let db = RecordingAudioMeter.dBFS(buffer)
                let level = RecordingAudioMeter.normalized(fromDBFS: db)
                meterState.update(id: AudioRecordingSession.systemInputID, level: level, dbfs: db)
                recorder?.append(buffer, sourceClock: nil)
            }
        }
        systemTap = tap
    }

    private func teardownSystemTap() {
        systemTap?.stop()
        systemTap = nil
    }

    private func teardownInputs() {
        teardownSystemTap()
        let captures = Array(micCaptures.values)
        micCaptures = [:]
        for capture in captures {
            capture.setRecorder(nil)
            Task.detached { capture.stop() }
        }
        meterState.clear()
    }

    private func startWaveformLoop() {
        waveTimerTask?.cancel()
        waveTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled, let self else { return }
                let snap = self.meterState.snapshot()
                self.inputLevels = snap.levels
                self.inputDBFS = snap.dbfs
                self.combinedLevel = snap.combinedLevel
                self.combinedDBFS = snap.combinedDBFS

                if self.phase == .recording {
                    self.elapsed = self.clock.elapsed
                    self.appendWaveformSample(Float(snap.combinedLevel))
                } else if self.phase == .idle && self.isMonitoring {
                    self.appendWaveformSample(Float(snap.combinedLevel))
                }
            }
        }
    }

    private func appendWaveformSample(_ value: Float) {
        let clamped = min(1.0, max(0.02, value))
        liveWaveform.append(clamped)
        if liveWaveform.count > maxWaveformSamples {
            liveWaveform.removeFirst(liveWaveform.count - maxWaveformSamples)
        }
    }

    private func buildInputSummary(for settings: AudioRecordingSettings) -> String {
        var parts: [String] = []
        let micNames = settings.microphoneIDs.compactMap { id in
            RecordingSources.shared.microphones.first { $0.id == id }?.name
        }
        if micNames.count == 1, let first = micNames.first {
            parts.append(first)
        } else if micNames.count > 1 {
            parts.append("\(micNames.count) Microphones")
        }
        switch settings.systemAudioMode {
        case .off: break
        case .allApps: parts.append("Laptop Audio")
        case .selectedApps:
            let count = settings.applicationBundleIDs.count
            parts.append(count == 1 ? "1 App Audio" : "\(count) Apps Audio")
        }
        return parts.isEmpty ? "Audio Input" : parts.joined(separator: " + ")
    }

    private func cleanupTempRecorders() {
        for capture in micCaptures.values {
            capture.setRecorder(nil)
        }
        teardownSystemTap()
        activeRecorders = []
        cleanupTempDirectory()
    }

    private func cleanupTempDirectory() {
        if let dir = tempDirectory {
            try? FileManager.default.removeItem(at: dir)
            tempDirectory = nil
        }
    }
}

// MARK: - Thread-safe Live Meter State

private nonisolated final class AudioLiveMeterState: @unchecked Sendable {
    private let lock = NSLock()
    private var levels: [String: Double] = [:]
    private var dbfs: [String: Double] = [:]
    private var lastUpdated: [String: ContinuousClock.Instant] = [:]

    func update(id: String, level: Double, dbfs db: Double) {
        lock.lock()
        levels[id] = level
        dbfs[id] = db
        lastUpdated[id] = .now
        lock.unlock()
    }

    func remove(id: String) {
        lock.lock()
        levels.removeValue(forKey: id)
        dbfs.removeValue(forKey: id)
        lastUpdated.removeValue(forKey: id)
        lock.unlock()
    }

    func clear() {
        lock.lock()
        levels.removeAll()
        dbfs.removeAll()
        lastUpdated.removeAll()
        lock.unlock()
    }

    func snapshot() -> (levels: [String: Double], dbfs: [String: Double], combinedLevel: Double, combinedDBFS: Double) {
        let now = ContinuousClock.now
        lock.lock()
        defer { lock.unlock() }
        var decayedLevels: [String: Double] = [:]
        var decayedDBFS: [String: Double] = [:]
        var maxLevel = 0.0
        var maxDBFS = -60.0
        for (id, level) in levels {
            let age = lastUpdated[id].map { $0.duration(to: now) } ?? .seconds(1)
            let isStale = age > .milliseconds(250)
            let effectiveLevel = isStale ? level * 0.7 : level
            let effectiveDB = isStale ? max(-60, (dbfs[id] ?? -60) - 6) : (dbfs[id] ?? -60)
            decayedLevels[id] = effectiveLevel
            decayedDBFS[id] = effectiveDB
            if effectiveLevel > maxLevel { maxLevel = effectiveLevel }
            if effectiveDB > maxDBFS { maxDBFS = effectiveDB }
            if isStale {
                levels[id] = effectiveLevel
                dbfs[id] = effectiveDB
            }
        }
        return (decayedLevels, decayedDBFS, maxLevel, maxDBFS)
    }
}

// MARK: - Per-Microphone Capture Node

private nonisolated final class AudioMicCaptureNode: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let deviceID: String
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "rx.audio-recording.mic", qos: .userInteractive)
    private let onMeter: @Sendable (Double, Double) -> Void
    private let onFailure: @Sendable (String) -> Void
    private let recorderLock = NSLock()
    private var recorder: AudioPCMStreamRecorder?
    private var errorObserver: NSObjectProtocol?

    init(
        deviceID: String,
        onMeter: @escaping @Sendable (Double, Double) -> Void,
        onFailure: @escaping @Sendable (String) -> Void
    ) throws {
        self.deviceID = deviceID
        self.onMeter = onMeter
        self.onFailure = onFailure
        super.init()

        guard let device = AVCaptureDevice(uniqueID: deviceID) else {
            throw RecordingError.message("Selected microphone is no longer connected.")
        }
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else {
            throw RecordingError.message("Microphone \"\(device.localizedName)\" is already in use.")
        }
        session.addInput(input)

        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else {
            throw RecordingError.message("Could not capture audio from \"\(device.localizedName)\".")
        }
        session.addOutput(output)

        errorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: nil
        ) { [weak self] note in
            let msg = (note.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription
                ?? "A microphone stopped unexpectedly."
            self?.onFailure(msg)
        }
    }

    deinit {
        if let errorObserver { NotificationCenter.default.removeObserver(errorObserver) }
        if session.isRunning { session.stopRunning() }
    }

    func setRecorder(_ recorder: AudioPCMStreamRecorder?) {
        recorderLock.lock()
        self.recorder = recorder
        recorderLock.unlock()
    }

    func start() {
        if !session.isRunning {
            session.startRunning()
        }
    }

    func stop() {
        setRecorder(nil)
        if session.isRunning {
            session.stopRunning()
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let db = RecordingAudioMeter.dBFS(sampleBuffer)
        let level = RecordingAudioMeter.normalized(fromDBFS: db)
        onMeter(level, db)

        recorderLock.lock()
        let activeRecorder = recorder
        recorderLock.unlock()
        activeRecorder?.append(sampleBuffer, sourceClock: session.synchronizationClock)
    }
}

// MARK: - Timestamped PCM Stream Recorder (handles arbitrary mic / tap formats -> canonical Float32 CAF)

private nonisolated final class AudioPCMStreamRecorder: @unchecked Sendable {
    let url: URL
    private let targetFormat: AVAudioFormat
    private let clock: RecordingClock
    private let queue = DispatchQueue(label: "rx.audio-recording.stream-writer")
    private var outputFile: AVAudioFile?
    private var converter: AVAudioConverter?
    private var converterSourceASBD: AudioStreamBasicDescription?
    private var firstOffset: Double?
    private var writtenFrames: Int64 = 0
    private var isFinished = false

    init(url: URL, sampleRate: Double, channels: Int, clock: RecordingClock) throws {
        self.url = url
        self.clock = clock
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ) else {
            throw AudioExportError.encoderSetupFailed("Invalid stream target format.")
        }
        self.targetFormat = format
        self.outputFile = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
    }

    func append(_ sampleBuffer: CMSampleBuffer, sourceClock: CMClock?) {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let offset = clock.time(for: sampleBuffer.presentationTimeStamp, clock: sourceClock),
              let pcm = Self.extractPCMBuffer(from: sampleBuffer) else {
            return
        }
        nonisolated(unsafe) let sendablePCM = pcm
        queue.async { [self] in
            guard !isFinished, let outputFile else { return }
            if firstOffset == nil {
                firstOffset = offset
            }
            do {
                let toWrite: AVAudioPCMBuffer
                if sendablePCM.format.sampleRate == targetFormat.sampleRate
                    && sendablePCM.format.channelCount == targetFormat.channelCount
                    && sendablePCM.format.commonFormat == .pcmFormatFloat32
                    && !sendablePCM.format.isInterleaved {
                    toWrite = sendablePCM
                } else {
                    toWrite = try convert(sendablePCM)
                }
                if toWrite.frameLength > 0 {
                    try outputFile.write(from: toWrite)
                    writtenFrames += Int64(toWrite.frameLength)
                }
            } catch {
                // Keep recording other buffers smoothly on transient glitch.
            }
        }
    }

    func finish() async -> (url: URL, startOffset: Double)? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                isFinished = true
                outputFile = nil
                converter = nil
                if let firstOffset, writtenFrames > 0 {
                    continuation.resume(returning: (url, firstOffset))
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func convert(_ input: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        let srcASBD = input.format.streamDescription.pointee
        let needsRebuild: Bool
        if let prev = converterSourceASBD {
            needsRebuild = prev.mSampleRate != srcASBD.mSampleRate
                || prev.mChannelsPerFrame != srcASBD.mChannelsPerFrame
                || prev.mFormatFlags != srcASBD.mFormatFlags
                || prev.mBitsPerChannel != srcASBD.mBitsPerChannel
        } else {
            needsRebuild = true
        }
        if needsRebuild {
            converter = AVAudioConverter(from: input.format, to: targetFormat)
            converterSourceASBD = srcASBD
        }
        guard let converter else {
            throw AudioExportError.encoderSetupFailed("Audio converter unavailable.")
        }

        let ratio = targetFormat.sampleRate / max(1, input.format.sampleRate)
        let capacity = AVAudioFrameCount(max(64, Int(ceil(Double(input.frameLength) * ratio)) + 32))
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            throw AudioExportError.encoderSetupFailed("Could not allocate conversion buffer.")
        }

        var supplied = false
        var convError: NSError?
        _ = converter.convert(to: out, error: &convError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return input
        }
        if let convError { throw convError }
        return out
    }

    private static func extractPCMBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numSamples > 0 else { return nil }

        var asbd = asbdPtr.pointee
        guard let avFormat = AVAudioFormat(streamDescription: &asbd) else { return nil }
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: avFormat, frameCapacity: AVAudioFrameCount(numSamples)) else {
            return nil
        }
        pcmBuffer.frameLength = AVAudioFrameCount(numSamples)

        // Query exact AudioBufferList size needed (handles both interleaved and multi-buffer non-interleaved).
        var bufferListSizeNeeded = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard bufferListSizeNeeded > 0 else { return nil }

        let rawList = UnsafeMutableRawPointer.allocate(
            byteCount: bufferListSizeNeeded,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawList.deallocate() }
        let ablPtr = rawList.assumingMemoryBound(to: AudioBufferList.self)

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: bufferListSizeNeeded,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let srcBuffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let dstBuffers = UnsafeMutableAudioBufferListPointer(pcmBuffer.mutableAudioBufferList)
        guard srcBuffers.count == dstBuffers.count else { return nil }

        for i in 0..<srcBuffers.count {
            let byteCount = min(Int(srcBuffers[i].mDataByteSize), Int(dstBuffers[i].mDataByteSize))
            if let srcData = srcBuffers[i].mData, let dstData = dstBuffers[i].mData, byteCount > 0 {
                memcpy(dstData, srcData, byteCount)
                dstBuffers[i].mDataByteSize = UInt32(byteCount)
            }
        }
        return pcmBuffer
    }
}
