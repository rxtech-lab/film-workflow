import AVFoundation
import SwiftUI

/// The first things a broadcast needs. The raw value names the step in tests.
enum DeskWelcomeStep: String, CaseIterable {
    case hello, camera, microphone, ready

    static let completedKey = "broadcast.setup.completed"

    /// Only for an empty show: someone with sources already knows the way.
    @MainActor static func shouldPresent(for desk: BroadcastDesk, defaults: UserDefaults = .standard) -> Bool {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-showBroadcastSetupForTesting") { return true }
        guard !arguments.contains("-uiTesting"), NSClassFromString("XCTestCase") == nil else { return false }
        return desk.loadFailure == nil && !defaults.bool(forKey: completedKey)
            && desk.show.scenes.allSatisfy(\.sources.isEmpty)
    }

    var next: Self? { neighbour(1) }
    var previous: Self? { neighbour(-1) }
    private func neighbour(_ offset: Int) -> Self? {
        guard let index = Self.allCases.firstIndex(of: self) else { return nil }
        return Self.allCases.indices.contains(index + offset) ? Self.allCases[index + offset] : nil
    }

    /// Composition ID in SetupClips.tsx.
    var clip: String { "broadcast-\(rawValue)" }

    var source: BroadcastSourceKind? {
        switch self {
        case .camera: .camera
        case .microphone: .microphone
        case .hello, .ready: nil
        }
    }
    var permission: RecordingPermission? {
        switch self {
        case .camera: .camera
        case .microphone: .microphone
        case .hello, .ready: nil
        }
    }
}

/// One clip, one sentence and one big button at a time, laid out like the app's
/// first-launch `SetupView`. Every step does the work itself and can be skipped.
struct DeskWelcomeSheet: View {
    let desk: BroadcastDesk
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var step = DeskWelcomeStep.hello
    @State private var permissions = RecordingPermissions.shared
    @State private var working = false
    @State private var problem: LocalizedStringKey?
    @State private var shown = ContinuousClock.now

    var body: some View {
        VStack(spacing: 0) {
            SetupClip(name: step.clip, description: clipDescription)
                .id(step).transition(.opacity)
                .frame(width: 760, height: 324).clipped()
            VStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("broadcast.welcome.title")
                Text(problem ?? message)
                    .font(.system(size: 15)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 32).padding(.top, 80)
            ZStack {
                if let source = step.source.flatMap(source) {
                    Label { Text(verbatim: source.name) } icon: {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    .font(.system(size: 17, weight: .medium))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer.padding(.horizontal, 32).padding(.bottom, 22)
        }
        .frame(width: 760, height: 664)
        .onAppear { permissions.refresh() }
        .onDisappear { UserDefaults.standard.set(true, forKey: DeskWelcomeStep.completedKey) }
    }

    // MARK: - Words

    private func source(_ kind: BroadcastSourceKind) -> BroadcastSource? { desk.edited.sources.first { $0.kind == kind } }
    private var hasPicture: Bool { desk.edited.sources.contains { !$0.kind.isAudio } }
    private var finished: Bool { step.source.flatMap(source) != nil }
    private var blocked: Bool { step.permission.map(permissions.denied.contains) ?? false }

    private var title: LocalizedStringKey {
        switch step {
        case .hello: "Let’s make a show"
        case .camera: finished ? "Your camera is on" : "Turn on your camera"
        case .microphone: finished ? "Your microphone is on" : "Turn on your microphone"
        case .ready: "You’re ready"
        }
    }

    private var message: LocalizedStringKey {
        switch step {
        case .hello: "Three little steps. We’ll do them together."
        case .camera: finished ? "Now people can see you." : "So people can see you."
        case .microphone: finished ? "Now people can hear you." : "So people can hear you."
        case .ready:
            hasPicture ? "Press the button to see yourself on the big screen. Nobody else can see you yet."
                : "Press + next to Sources to add a picture."
        }
    }

    private var clipDescription: LocalizedStringKey {
        switch step {
        case .hello: "A camera and a microphone become a show."
        case .camera: "The pointer clicks Turn On, and the camera’s picture appears."
        case .microphone: "The pointer clicks Turn On, and the sound bars move."
        case .ready: "The pointer clicks Show Me, and the picture appears on the big screen."
        }
    }

    private var primary: LocalizedStringKey {
        if blocked { return "Open System Settings" }
        switch step {
        case .hello: return "Start"
        case .camera, .microphone: return finished || problem != nil ? "Next" : "Turn On"
        case .ready: return hasPicture && desk.remoteHosts.isEmpty ? "Show Me" : "Done"
        }
    }

    private var skipLabel: LocalizedStringKey? {
        switch step {
        case .hello: "Skip Setup"
        case .camera, .microphone: finished ? nil : "Not Now"
        case .ready: hasPicture ? "Not Now" : nil
        }
    }

    // MARK: - Buttons

    private var footer: some View {
        ZStack {
            Button { Task { await go() } } label: {
                Group {
                    if working { ProgressView().controlSize(.small) } else { Text(primary) }
                }
                .font(.system(size: 16, weight: .semibold)).frame(minWidth: 190, minHeight: 26)
            }
            .buttonStyle(.glassProminent).controlSize(.extraLarge)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("broadcast.welcome.primary")
            HStack {
                if let previous = step.previous {
                    Button("Back") { show(previous) }.accessibilityIdentifier("broadcast.welcome.back")
                }
                Spacer()
                if let skipLabel {
                    Button(skipLabel) {
                        if step == .hello { dismiss() } else { advance() }
                    }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("broadcast.welcome.skip")
                }
            }
            .buttonStyle(.plain).font(.system(size: 14)).foregroundStyle(.secondary)
        }
        .disabled(working)
    }

    private func show(_ next: DeskWelcomeStep) {
        problem = nil
        shown = .now
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { step = next }
    }

    private func advance() {
        if let next = step.next { show(next) } else { dismiss() }
    }

    private func go() async {
        // A double-click on one step must not also answer the next one.
        guard ContinuousClock.now - shown > .milliseconds(600) else { return }
        working = true
        defer { working = false }
        switch step {
        case .hello: advance()
        case .camera, .microphone:
            if blocked, let permission = step.permission { permissions.openSettings(permission) }
            else if finished || problem != nil { advance() }
            else { await turnOn() }
        case .ready:
            if hasPicture && desk.remoteHosts.isEmpty { await showOnProgram() } else { dismiss() }
        }
    }

    private func turnOn() async {
        guard let kind = step.source, let permission = step.permission else { return }
        await permissions.request(permission)
        guard permissions.granted.contains(permission) else {
            if blocked { problem = "Flip the switch next to FlowcyCut, then come back." }
            return
        }
        let preferred = AVCaptureDevice.default(for: kind == .camera ? .video : .audio)?.uniqueID
        let options = (try? await BroadcastDevices.options(for: kind)) ?? []
        guard let device = options.first(where: { $0.id == preferred }) ?? options.first else {
            problem = kind == .camera ? "We can’t find a camera. You can plug one in later."
                : "We can’t find a microphone. You can plug one in later."
            return
        }
        var source = BroadcastSource(name: device.name, kind: kind, locator: device.id)
        if kind.isCamera { source.preserveAspectRatio = true }
        desk.putSource(source)
        shown = .now
    }

    /// Puts the scene on the program monitor. Streaming and recording stay off.
    private func showOnProgram() async {
        desk.start()
        for _ in 0..<80 where !desk.canTake {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        // A slow device keeps warming up behind the sheet, and the desk reports any issue.
        desk.take()
        dismiss()
    }
}
