import Foundation
import Observation
import Security
import os

nonisolated struct BroadcastOutputError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

nonisolated struct BroadcastOutputSettings: Codable, Sendable, Equatable {
    enum Mode: String, Codable, CaseIterable {
        case stream = "Stream", record = "Record", both = "Both"

        var streams: Bool { self != .record }
        var records: Bool { self != .stream }
    }

    enum Destination: String, Codable, CaseIterable {
        case youtube = "YouTube", twitch = "Twitch", webRTC = "WebRTC (WHIP)", custom = "Custom"
    }

    // WHIP URLs often contain the entire publishing credential in the path.
    // Keep them out of the project, even when the user saves the destination.
    private enum CodingKeys: CodingKey {
        case mode, destination, customURL, recordingFolder, credentialID
    }

    var mode: Mode = .both
    var destination: Destination = .youtube
    var customURL = ""
    var whipURL = ""
    #if os(iOS)
    var recordingFolder: URL = .documentsDirectory
    #else
    var recordingFolder: URL = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser
    #endif
    private var credentialID = UUID()

    var ingestURL: String {
        switch destination {
        case .youtube: "rtmps://a.rtmps.youtube.com/live2"
        case .twitch: "rtmps://ingest.global-contribute.live-video.net/app"
        case .webRTC: whipURL.trimmingCharacters(in: .whitespacesAndNewlines)
        case .custom: customURL.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    // Changing a custom server must never forward an existing key to another host.
    var keyAccount: String {
        if destination == .webRTC { return "\(credentialID)/WHIP" }
        return "\(credentialID)/\(destination.rawValue)/\(ingestURL)"
    }

    // Discard edits to hidden fields. In particular, switching to Record or
    // a preset must not persist an unvalidated draft URL containing credentials.
    func applyingSelection(to saved: Self) -> Self {
        var result = saved
        result.whipURL = ""
        result.mode = mode
        if mode.streams {
            result.destination = destination
            if destination == .custom { result.customURL = ingestURL }
        }
        if mode.records { result.recordingFolder = recordingFolder }
        return result
    }

    func validate(key: String) throws {
        if mode.streams {
            if destination == .webRTC {
                _ = try WHIPDestination(url: ingestURL, token: key)
            } else {
                _ = try RTMPDestination(url: ingestURL, key: key)
            }
        }
        if mode.records {
            var directory: ObjCBool = false
            guard recordingFolder.isFileURL,
                  FileManager.default.fileExists(atPath: recordingFolder.path, isDirectory: &directory),
                  directory.boolValue, FileManager.default.isWritableFile(atPath: recordingFolder.path) else {
                throw BroadcastOutputError("Choose a writable folder for recordings.")
            }
        }
    }
}

nonisolated enum BroadcastStreamState: Sendable {
    case live, reconnecting, failed(String)
}

@MainActor protocol BroadcastStreamPublisher: AnyObject, Sendable {
    func makeSink() -> BroadcastFrameSink
    func start(onState: @escaping @Sendable (BroadcastStreamState) -> Void)
    func stop()
}

#if os(macOS)
nonisolated enum BroadcastKeychain {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "rxlab.film-workflow.broadcast",
         kSecAttrAccount as String: account]
    }

    static func read(account: String) throws -> String {
        if let credentials = TestCredentials.shared { return credentials[.stream(account)] ?? "" }
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let bytes = item as? Data, let key = String(data: bytes, encoding: .utf8) else {
            throw BroadcastOutputError("Cannot read the stream key from Keychain (\(status)).")
        }
        return key
    }

    static func save(_ key: String, account: String) throws {
        if let credentials = TestCredentials.shared {
            credentials[.stream(account)] = key
            return
        }
        var request = query(account)
        let value = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(request as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            request[kSecValueData as String] = Data(key.utf8)
            status = SecItemAdd(request as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw BroadcastOutputError("Cannot save the stream key in Keychain (\(status)).")
        }
    }
}

#endif

/// A separate queue and admission limit for each sink. Neither may stall the render queue.
/// The barrier in finish() runs only after all admitted frames have been consumed.
nonisolated final class BroadcastFrameSink: @unchecked Sendable {
    private let queue: DispatchQueue
    private let slots: DispatchSemaphore
    private let consume: @Sendable (BroadcastFrame, DispatchTime) -> Void
    private let overflow = OSAllocatedUnfairLock(initialState: false)
    private let onOverflow: @Sendable () -> Void

    init(queue: DispatchQueue, capacity: Int, overflow: @escaping @Sendable () -> Void,
         consume: @escaping @Sendable (BroadcastFrame, DispatchTime) -> Void) {
        self.queue = queue
        slots = DispatchSemaphore(value: capacity)
        self.consume = consume
        self.onOverflow = overflow
    }

    func submit(_ frame: BroadcastFrame) {
        guard slots.wait(timeout: .now()) == .success else {
            // A stalled disk must not accumulate one failure callback per frame.
            let first = overflow.withLock { seen in
                defer { seen = true }
                return !seen
            }
            if first { onOverflow() }
            return
        }
        let submitted = DispatchTime.now()
        queue.async { [self] in
            defer { slots.signal() }
            autoreleasepool { consume(frame, submitted) }
        }
    }
}

nonisolated final class BroadcastOutputFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var network: BroadcastFrameSink?
    private var file: BroadcastFrameSink?

    func setNetwork(_ sink: BroadcastFrameSink?) { lock.withLock { network = sink } }
    func setFile(_ sink: BroadcastFrameSink?) { lock.withLock { file = sink } }

    func submit(_ frame: BroadcastFrame) {
        lock.withLock {
            network?.submit(frame)
            file?.submit(frame)
        }
    }
}

@MainActor @Observable
final class BroadcastOutputs {
    nonisolated let feed = BroadcastOutputFeed()
    private let makeWriter: BroadcastRecorder.WriterFactory
    private let makeWHIP: @MainActor (WHIPDestination) -> WHIPPublisher
    private var stream: (any BroadcastStreamPublisher)?
    private var recorder: BroadcastRecorder?
    private var finishing: Task<Void, Never>?
    private(set) var recordingURL: URL?
    private(set) var streamingSince: Date?
    private(set) var recordingSince: Date?
    private(set) var streamStatus: String = "Stream"
    private(set) var recordingStatus: String = "Record"
    private(set) var streamError: String?
    private(set) var recordingError: String?

    var isStreaming: Bool { stream != nil }
    var isRecording: Bool { recorder != nil }
    var isFinishing: Bool { finishing != nil }
    var isActive: Bool { isStreaming || isRecording || isFinishing }

    init(makeWriter: @escaping BroadcastRecorder.WriterFactory = BroadcastRecorder.defaultWriter,
         makeWHIP: @escaping @MainActor (WHIPDestination) -> WHIPPublisher = { WHIPPublisher(destination: $0) }) {
        self.makeWriter = makeWriter
        self.makeWHIP = makeWHIP
    }

    func start(settings: BroadcastOutputSettings, key: String) throws {
        try settings.validate(key: key)
        guard !(settings.mode.streams && isStreaming),
              !(settings.mode.records && (isRecording || isFinishing)) else {
            throw BroadcastOutputError("This output is already running.")
        }
        // Preflight both choices before sending any packets.
        let publisher: (any BroadcastStreamPublisher)?
        if !settings.mode.streams {
            publisher = nil
        } else if settings.destination == .webRTC {
            publisher = try makeWHIP(WHIPDestination(url: settings.ingestURL, token: key))
        } else {
            publisher = try RTMPPublisher(destination: RTMPDestination(url: settings.ingestURL, key: key))
        }
        let writer = try settings.mode.records ? BroadcastRecorder(folder: settings.recordingFolder, makeWriter: makeWriter) : nil

        if let writer {
            recordingError = nil
            recorder = writer
            recordingURL = writer.url
            recordingSince = Date()
            recordingStatus = "Recording"
            writer.onError = { [weak self, weak writer] message in
                guard let self, let writer else { return }
                Task { @MainActor in
                    guard self.recorder === writer else { return }
                    self.recordingError = Self.recordingFailure(message)
                    await self.stopRecording()
                }
            }
            feed.setFile(writer.makeSink())
        }

        if let publisher {
            self.streamError = nil
            stream = publisher
            self.streamStatus = "Connecting"
            feed.setNetwork(publisher.makeSink())
            publisher.start { [weak self, weak publisher] state in
                guard let self, let publisher else { return }
                Task { @MainActor in
                    guard self.stream === publisher else { return }
                    switch state {
                    case .live:
                        if self.streamingSince == nil { self.streamingSince = Date() }
                        self.streamStatus = "Live"
                    case .reconnecting:
                        self.streamStatus = "Reconnecting"
                    case .failed(let message):
                        self.streamError = message
                        self.stopStreaming()
                    }
                }
            }
        }
    }

    func stopStreaming() {
        feed.setNetwork(nil)
        stream?.stop()
        stream = nil
        streamingSince = nil
        streamStatus = "Stream"
    }

    func stopRecording() async {
        if let finishing { return await finishing.value }
        guard let writer = recorder else { return }
        feed.setFile(nil)
        recorder = nil
        recordingStatus = "Saving…"
        let task = Task {
            do { try await writer.finish() }
            catch { recordingError = Self.recordingFailure(error.localizedDescription) }
            recordingSince = nil
            recordingStatus = "Record"
            finishing = nil
        }
        finishing = task
        await task.value
    }

    private static func recordingFailure(_ message: String) -> String {
        "Recording stopped. Check the recording folder and available disk space.\n\(message)"
    }

    func stopAll() async {
        stopStreaming()
        await stopRecording()
    }
}
