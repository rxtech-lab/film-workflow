import SwiftUI
import UniformTypeIdentifiers
import AVFoundation

@main
struct FilmStudioApp: App {
    var body: some Scene {
        WindowGroup {
            FilmLibrary()
                .tint(.orange)
                .task { try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback) }
        }
    }
}

extension View {
    func filmAlert(_ message: Binding<String?>) -> some View {
        alert("FlowcyCut", isPresented: Binding(get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(message.wrappedValue ?? "") }
        .sensoryFeedback(.error, trigger: message.wrappedValue) { _, next in next != nil }
    }

    func busy(_ label: String?) -> some View {
        disabled(label != nil).overlay {
            if let label {
                ProgressView(label).padding(24).background(.regularMaterial, in: .rect(cornerRadius: 20))
            }
        }
    }
}

struct FilmLibrary: View {
    @State private var films: [URL] = []
    @State private var opened: ProjectDocument?
    @State private var creating = false
    @State private var mode = ProjectMode.video
    @State private var createdFilm: ProjectDocument?
    @State private var picking = false
    @State private var deleting: URL?
    @State private var renaming: URL?
    @State private var status: String?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 24)], spacing: 24) {
                    ForEach(films, id: \.self) { url in
                        VStack(alignment: .leading) {
                            Button { perform(String(localized: "Opening film…")) { opened = try ProjectDocument.open(url) } } label: {
                                RoundedRectangle(cornerRadius: 18)
                                    .fill(LinearGradient(colors: [.indigo, .black], startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .aspectRatio(16/9, contentMode: .fit)
                                    .overlay { Image(systemName: "film.stack").font(.largeTitle).foregroundStyle(.white) }
                            }
                            .accessibilityLabel("Open \(url.filmName)")
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(url.filmName).font(.headline).lineLimit(1)
                                    Text(url.modified, style: .date).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Menu {
                                    ShareLink(item: url) { Label("Share Film", systemImage: "square.and.arrow.up") }
                                    Button("Rename", systemImage: "pencil") { renaming = url }
                                    Button("Delete", systemImage: "trash", role: .destructive) { deleting = url }
                                } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
                            }
                        }
                    }
                }.padding()
            }
            .overlay {
                if films.isEmpty {
                    ContentUnavailableView {
                        Label("Create your first film", systemImage: "movieclapper.fill")
                            .symbolRenderingMode(.hierarchical).foregroundStyle(.primary)
                    } description: {
                        Text("Start a timeline or import a copy of a FlowcyCut project from Files.")
                    } actions: {
                        Button("New Film", systemImage: "plus") { creating = true }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                        Button("Import Film", systemImage: "folder") { picking = true }
                    }
                }
            }
            .navigationTitle("My Films")
            .toolbar {
                if !films.isEmpty {
                    Button("Import Film", systemImage: "folder") { picking = true }
                    Button("New Film", systemImage: "plus") { creating = true }
                }
            }
            .busy(status)
            .sheet(isPresented: $creating, onDismiss: {
                guard let createdFilm else { return }
                opened = createdFilm
                self.createdFilm = nil
            }) {
                NameSheet(title: "New Film", mode: $mode) { name, format in
                    createdFilm = try ProjectDocument.create(name, format: format, mode: mode)
                }
            }
            .sheet(isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                if let url = renaming {
                    NameSheet(title: "Rename Film", initial: url.filmName) { name, _ in
                        try FileManager.default.moveItem(at: url, to: ProjectDocument.destination(name))
                        refresh()
                    }
                }
            }
            .confirmationDialog("Delete \(deleting?.filmName ?? "") and its media?", isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }
            ), titleVisibility: .visible, presenting: deleting) { url in
                Button("Delete Film", role: .destructive) { deleteFilm(url) }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: UTType.readableFilmProjects) { result in
                perform(String(localized: "Copying film…")) { opened = try await ProjectDocument.importCopy(result.get()) }
            }
            .filmAlert($error)
        }
        .fullScreenCover(item: $opened, onDismiss: refresh) { film in
            if film.mode == .streaming {
                MobileBroadcastView(film: film)
            } else {
                FilmEditor(film: film).modelContainer(film.container)
            }
        }
        .onOpenURL { url in
            guard opened == nil, url.isFileURL, ProjectStorage.isPackage(url) else { return }
            perform(String(localized: "Copying film…")) { opened = try await ProjectDocument.importCopy(url) }
        }
        .onAppear { refresh() }
        .sensoryFeedback(.success, trigger: opened?.name) { _, next in next != nil }
    }

    private func deleteFilm(_ url: URL) {
        perform(String(localized: "Deleting film…")) {
            try await Task.detached { try FileManager.default.removeItem(at: url) }.value
            refresh()
        }
    }

    private func refresh() {
        do { films = try ProjectDocument.films() } catch { self.error = error.localizedDescription }
    }

    private func perform(_ label: String, work: @escaping () async throws -> Void) {
        guard status == nil else { return }
        status = label
        Task {
            defer { status = nil }
            do { try await work() } catch { self.error = error.localizedDescription }
        }
    }
}

struct NameSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: LocalizedStringKey
    @State private var name: String
    @State private var format = CanvasFormat.landscape
    @State private var error: String?
    let mode: Binding<ProjectMode>?
    let showsFormat: Bool
    let save: (String, CanvasFormat) throws -> Void

    init(title: LocalizedStringKey, initial: String? = nil, mode: Binding<ProjectMode>? = nil, save: @escaping (String, CanvasFormat) throws -> Void) {
        self.mode = mode
        self.title = title
        self.save = save
        showsFormat = initial == nil
        _name = State(initialValue: initial ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                if let mode {
                    Picker("Project", selection: mode) {
                        Text("Video").tag(ProjectMode.video)
                        Text("Live broadcast").tag(ProjectMode.streaming)
                    }.pickerStyle(.segmented)
                }
                if showsFormat && mode?.wrappedValue != .streaming {
                    Section("Canvas") {
                        Picker("Aspect ratio", selection: $format) {
                            ForEach(CanvasFormat.allCases, id: \.self) { Text($0.rawValue) }
                        }.pickerStyle(.segmented)
                    }
                }
            }
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", role: .confirm) {
                        do { try save(name.trimmingCharacters(in: .whitespacesAndNewlines), format); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .filmAlert($error)
        }.presentationDetents([.medium, .large])
    }
}
