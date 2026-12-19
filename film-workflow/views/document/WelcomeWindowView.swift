import SwiftUI

nonisolated enum WelcomeWindowID {
    static let value = "welcome"
}

/// The launch window and the New Film command both open this picker.
struct WelcomeWindowView: View {
    @Environment(\.openWindow) private var openWindow
    @State private var controller = ProjectDocumentController.shared
    @State private var errorMessage: String?

    var body: some View {
        HStack(spacing: 0) {
            introduction
                .padding(30)
                .frame(width: 332)
                .frame(maxHeight: .infinity)
                .background(.regularMaterial)

            recentFilms
                .padding(28)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .controlBackgroundColor))
        }
        .frame(width: 790, height: 472)
        .onAppear {
            controller.openWindowRequest = { url in
                openWindow(id: EditorWindowID.value, value: url)
            }
        }
        .alert("Couldn’t Open Project", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 60, height: 60)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("RxFilmStudio")
                        .font(.system(size: 24, weight: .bold, design: .rounded))
                    Text("Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.leading, -5)
            .padding(.top, 10)

            Spacer()
            Text("New Project")
                .font(.headline)
                .foregroundStyle(.secondary)
                .padding(.bottom, 10)
            VStack(spacing: 12) {
                ForEach(ProjectMode.allCases) { mode in
                    WelcomeModeButton(mode: mode) {
                        Task { await createProject(mode) }
                    }
                }
            }
            Spacer()

            Button {
                Task { await openFilm() }
            } label: {
                Label("Open Existing…", systemImage: "folder")
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .accessibilityIdentifier("new-film.open")
        }
    }

    private var recentFilms: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Recent Projects")
                    .font(.system(size: 20, weight: .semibold))
                Text("Pick up where you left off.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }

            if controller.recentDocumentURLs.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                    Text("A fresh start")
                        .font(.headline)
                    Text("Create or open a project to see it here.")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(controller.recentDocumentURLs, id: \.self) { url in
                            WelcomeRecentFilmRow(url: url) { open(url) }
                        }
                    }
                    .padding(2)
                }
            }
        }
    }

    private func open(_ url: URL) {
        openWindow(id: EditorWindowID.value, value: url)
    }

    private func createProject(_ mode: ProjectMode) async {
        guard let url = await controller.presentNewPanel(mode: mode) else { return }
        do {
            try controller.createDocument(at: url, mode: mode)
            open(url)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func openFilm() async {
        guard let url = await controller.presentOpenPanel() else { return }
        open(url)
    }
}

nonisolated enum EditorWindowID {
    static let value = "editor"
}

private struct WelcomeRecentFilmRow: View {
    let url: URL
    let action: () -> Void
    @State private var isHovered = false

    private var exists: Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private var location: String {
        let parent = url.deletingLastPathComponent().path(percentEncoded: false)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return parent == home ? "~" : parent.hasPrefix(home + "/")
            ? "~" + parent.dropFirst(home.count) : parent
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "film")
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(exists ? Color.accentColor : Color.secondary)
                    .frame(width: 44, height: 48)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 5) {
                    Text(url.deletingPathExtension().lastPathComponent)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(location)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !exists {
                        Text("File unavailable")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(12)
            .background(
                Color.primary.opacity(isHovered && exists ? 0.07 : 0.03),
                in: RoundedRectangle(cornerRadius: 12)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.primary.opacity(isHovered && exists ? 0.12 : 0.05))
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .disabled(!exists)
        .onHover { isHovered = $0 }
        .help(url.path(percentEncoded: false))
        .contextMenu {
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            .disabled(!exists)
        }
    }
}

private struct WelcomeModeButton: View {
    let mode: ProjectMode
    let action: () -> Void
    @State private var isHovered = false

    private var tint: Color { mode == .video ? .blue : .pink }
    private var title: LocalizedStringKey { mode == .video ? "Video" : "Streaming" }
    private var subtitle: LocalizedStringKey {
        mode == .video ? "Edit a film on the timeline." : "Build scenes, stream or record."
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: mode == .video ? "film" : "dot.radiowaves.left.and.right")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(tint.gradient, in: RoundedRectangle(cornerRadius: 11))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 15, weight: .semibold))
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
            .background(tint.opacity(isHovered ? 0.13 : 0.06), in: RoundedRectangle(cornerRadius: 15))
            .overlay {
                RoundedRectangle(cornerRadius: 15)
                    .strokeBorder(tint.opacity(isHovered ? 0.45 : 0.18))
            }
            .contentShape(RoundedRectangle(cornerRadius: 15))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(Text(title))
        .accessibilityHint(Text(subtitle))
        .accessibilityIdentifier("new-film.\(mode.rawValue)")
    }
}
