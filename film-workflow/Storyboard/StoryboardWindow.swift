import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct StoryboardWindowKey: Hashable, Codable {
    static let window = "storyboard"
    var url: URL
    var documentID: UUID
    var boardID: UUID

    init(_ document: ProjectDocument, _ board: StoryboardProject) {
        url = document.packageURL.standardizedFileURL
        documentID = document.id
        boardID = board.id
    }
}

struct StoryboardLink: Identifiable {
    var id = UUID()
    var key: StoryboardWindowKey
    var item: LibraryItemID
}

struct StoryboardWindow: View {
    var key: StoryboardWindowKey?
    @Environment(\.openWindow) private var open
    @Environment(\.dismiss) private var dismiss
    @Environment(\.controlActiveState) private var active
    @State private var controller = ProjectDocumentController.shared
    @State private var document: ProjectDocument?
    @State private var failure: String?

    var body: some View {
        Group {
            if let document, let key {
                StoryboardLookup(document: document, id: key.boardID)
                    .modelContainer(document.container)
                    .environment(\.projectDocument, document)
                    .environment(\.projectStorage, document.storage)
                    .environment(AgentController.shared)
                    .onChange(of: active, initial: true) { _, value in
                        if value == .key { controller.activeDocument = document }
                    }
                    .background {
                        KeyWindowReader { window in
                            guard let window else { return }
                            if controller.document(for: key.url) === document {
                                document.storyboardWindows.add(window)
                            } else {
                                window.close()
                            }
                        }.frame(width: 0, height: 0)
                    }
                    .onDisappear { document.save() }
            } else if let failure {
                ContentUnavailableView(failure, systemImage: "exclamationmark.triangle")
            } else { ProgressView() }
        }
        .frame(minWidth: 970, minHeight: 650)
        .task(id: key) {
            guard let key else { dismiss(); return }
            do {
                if controller.document(for: key.url) == nil { open(id: EditorWindowID.value, value: key.url) }
                let film = try controller.openOrReuse(key.url)
                guard film.id == key.documentID else { throw BoardError("This film has been replaced.") }
                document = film
            } catch { failure = error.localizedDescription }
        }
    }
}

private struct StoryboardLookup: View {
    var document: ProjectDocument
    var id: UUID
    @Environment(\.dismiss) private var dismiss
    @Query private var projects: [StoryboardProject]
    var body: some View {
        if let project = projects.first(where: { $0.id == id }), (try? project.read()) != nil {
            StoryboardWorkspace(document: document, project: project)
                .navigationTitle(project.name)
                .id(id)
        } else {
            ContentUnavailableView("Storyboard unavailable", systemImage: "rectangle.slash")
                .task { if !projects.contains(where: { $0.id == id }) { dismiss() } }
        }
    }
}

struct BoardSheet: Identifiable {
    var id = UUID()
    var group: UUID?
    var project: StoryboardProject?
}

struct StoryboardLibraryHost: ViewModifier {
    let document: ProjectDocument
    @Bindable var state: EditorWindowState
    @Environment(\.openWindow) var open
    @Query private var compositions: [RemotionProject]
    @Query private var boards: [StoryboardProject]

    func body(content: Content) -> some View {
        content.sheet(item: $state.boardSheet) { sheet in
            StoryboardCreation(document: document, sheet: sheet) { project in
                state.select(project.libraryItemID)
                open(id: StoryboardWindowKey.window, value: StoryboardWindowKey(document, project))
            }
        }
        .task(id: document.storyboardIntent?.id) {
            if let intent = document.storyboardIntent, let board = boards.first(where: { $0.id == intent.boardID }) {
                open(id: StoryboardWindowKey.window, value: StoryboardWindowKey(document, board))
            }
        }
        .task(id: document.storyboardLink?.id) {
            guard let link = document.storyboardLink else { return }
            state.select(link.item)
            if link.item.kind == .remotion, let project = compositions.first(where: { $0.id == link.item.id }) {
                state.openComposition(project)
            } else if link.item.kind == .sequence {
                state.showSequenceViewer()
            }
        }
    }
}

struct StoryboardCreation: View {
    var document: ProjectDocument
    var sheet: BoardSheet
    var created: (StoryboardProject) -> Void
    @State private var name = ""
    @State private var board = StoryboardBoard()
    @State private var aspect = "16:9"
    @State private var height = 1080
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context

    var body: some View {
        NavigationStack {
            Form {
                Section("Film") {
                    TextField("Title", text: $name, prompt: Text("Untitled Storyboard"))
                    TextField("Brief", text: $board.brief, prompt: Text("Describe your film or leave blank to start manually"), axis: .vertical).lineLimit(3...6)
                    TextField("Script", text: $board.script, axis: .vertical).lineLimit(2...6)
                    TextField("Visual style", text: $board.style)
                    TextField("Target duration (seconds)", value: $board.target, format: .number)
                    BoardImages(storage: document.storage, paths: $board.references)
                }
                if sheet.project == nil {
                    Section("Output") {
                        Picker("Aspect ratio", selection: $aspect) {
                            ForEach(["16:9", "9:16", "1:1"], id: \.self) { Text($0) }
                        }.pickerStyle(.segmented)
                        Picker("Resolution", selection: $height) {
                            ForEach([720, 1080, 2160], id: \.self) { Text(String($0) + "p") }
                        }
                        Picker("Frame rate", selection: $board.fps) {
                            ForEach([24, 25, 30, 50, 60], id: \.self) { Text("\($0) fps") }
                        }
                    }
                }
            }
            .formStyle(.grouped).frame(maxHeight: .infinity)
            .navigationTitle(sheet.project == nil ? "New Storyboard" : "Edit Storyboard")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(sheet.project == nil ? "Create Storyboard" : "Save", action: save) }
            }
        }
        .frame(width: 570, height: 610)
        .onAppear {
            if let project = sheet.project { board = project.board; name = project.name }
        }
        .boardError($error)
    }

    private func save() {
        do {
            let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = title.isEmpty ? "Untitled Storyboard" : title
            guard (0...86400).contains(board.target) else { throw BoardError("Use a duration between 0 and 86400 seconds.") }
            if let project = sheet.project {
                project.name = label
                try project.edit {
                    $0.brief = board.brief
                    $0.style = board.style
                    $0.script = board.script
                    $0.target = board.target
                    $0.references = board.references
                }
                try context.save()
                dismiss()
            } else {
                let wide = height * 16 / 9
                board.width = aspect == "16:9" ? wide : height
                board.height = aspect == "9:16" ? wide : height
                let project = try StoryboardProject(name: label, board: board, group: sheet.group)
                context.insert(project)
                do { try context.save() } catch { context.delete(project); throw error }
                dismiss()
                created(project)
            }
        } catch { self.error = error.localizedDescription }
    }
}

struct BoardImages: View {
    var storage: ProjectStorage
    @Binding var paths: [String]
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading) {
            Button("Add Reference Images…", systemImage: "photo.badge.plus") {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.image]
                panel.allowsMultipleSelection = true
                guard panel.runModal() == .OK else { return }
                do { paths += try panel.urls.map { try storage.copyImage(from: $0) } }
                catch { self.error = error.localizedDescription }
            }
            if !paths.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(paths, id: \.self) { path in
                            BoardImage(url: storage.absoluteURL(for: path))
                                .frame(width: 74, height: 55).clipped()
                                .overlay(alignment: .topTrailing) {
                                    Button { paths.removeAll { $0 == path } } label: { Image(systemName: "xmark.circle.fill") }
                                        .buttonStyle(.plain)
                                }
                        }
                    }
                }
            }
        }.boardError($error)
    }
}

struct BoardImage: View {
    let url: URL?
    @State private var thumbnail: NSImage?
    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.opacity(0.4)
                if let image = thumbnail {
                    Image(nsImage: image).resizable().scaledToFill()
                } else { Image(systemName: "photo").foregroundStyle(.secondary) }
            }.frame(width: proxy.size.width, height: proxy.size.height).clipped()
        }
        .task(id: url) {
            thumbnail = nil
            if let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
                let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                               kCGImageSourceCreateThumbnailWithTransform: true,
                               kCGImageSourceThumbnailMaxPixelSize: 800] as CFDictionary
                if let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) {
                    thumbnail = NSImage(cgImage: image, size: .zero)
                }
            }
        }
    }
}

struct BoardThumbnail: View {
    var asset: ImportedAsset?
    var body: some View {
        BoardImage(url: asset?.thumbnailURL ?? (asset?.kindEnum == .image ? asset?.resolveURL() : nil))
    }
}

extension View {
    func boardError(_ message: Binding<String?>) -> some View {
        alert("Storyboard", isPresented: Binding(get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } })) {
            Button("OK") { message.wrappedValue = nil }
        } message: { Text(message.wrappedValue ?? "") }
    }
}

extension StoryboardProject: InspectorProtocol {
    var libraryItemID: LibraryItemID { .init(kind: .storyboard, id: id) }
    var footageName: String { name }
    var settingsTabTitle: LocalizedStringKey { "Storyboard" }
    var settingsTabSystemImage: String { "rectangle.split.3x1" }

    func makeSettingsTab(_ context: InspectorContext) -> AnyView {
        AnyView(StoryboardLibraryInspector(project: self, context: context))
    }
}

private struct StoryboardLibraryInspector: View {
    let project: StoryboardProject
    let context: InspectorContext
    @Environment(\.openWindow) private var open

    var body: some View {
        let board = project.board
        let cut = StoryboardLibraryPreview(project, index: context.index)
        let ready = board.scenes.count - (cut?.slates.count ?? 0)
        Form {
            Section(project.name) {
                LabeledContent("Duration") { Text("\(board.seconds, specifier: "%.2f")s") }
                LabeledContent("Scenes ready") { Text("\(ready)/\(board.scenes.count)") }
                LabeledContent("Format") { Text("\(board.width)×\(board.height) · \(board.fps) fps") }
                if !board.brief.isEmpty { Text(board.brief) }
                Button("Open Storyboard") {
                    open(id: StoryboardWindowKey.window, value: StoryboardWindowKey(context.document, project))
                }
            }
        }
        .formStyle(.grouped)
    }
}
