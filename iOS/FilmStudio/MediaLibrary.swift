import PhotosUI
import SwiftData
import SwiftUI
import VideoEditorCore

private nonisolated struct PickedMedia: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try copy($0.file) }
        FileRepresentation(importedContentType: .image) { try copy($0.file) }
    }

    private static func copy(_ file: URL) throws -> Self {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appending(path: file.lastPathComponent)
        try FileManager.default.copyItem(at: file, to: dest)
        return Self(url: dest)
    }
}

struct MediaLibrary: View {
    let session: EditingSession
    var didAdd: () -> Void = {}
    @Query(sort: \ImportedAsset.createdAt, order: .reverse) private var assets: [ImportedAsset]
    @Query private var pictures: [GeneratedImage]
    @Query private var videos: [GeneratedVideo]
    @Query private var music: [GeneratedMusic]
    @Query private var narration: [GeneratedNarrative]
    @Query private var captions: [CaptionProject]
    @Query private var boards: [StoryboardProject]
    @State private var newScene = false
    @State private var source: ImportedAsset?
    @State private var files = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var status: String?
    @State private var error: String?
    @State private var board: StoryboardProject?

    private var items: [Footage] {
        var result = assets.map(Footage.init)
        result += pictures.map { Footage(.image, $0.id, .image, $0.project?.name ?? "Image", 5, $0.imageURL) }
        result += videos.map { Footage(.video, $0.id, .video, $0.project?.name ?? "Video", $0.durationSeconds, $0.thumbnailURL) }
        result += music.map { Footage(.music, $0.id, .audio, $0.project?.name ?? "Music", $0.durationSeconds) }
        result += narration.map { Footage(.narration, $0.id, .audio, $0.project?.name ?? "Narration", $0.durationSeconds) }
        result += captions.map {
            Footage(.caption, $0.projectUUID, .captions, $0.name, Double($0.activeSegments.map(\.endMs).max() ?? 0) / 1000)
        }
        return result
    }

    var body: some View {
        VStack(spacing: 12) {
            ViewThatFits(in: .horizontal) {
                importButtons
                importButtons.labelStyle(.iconOnly)
            }
            List {
                ForEach(boards) { project in
                    Button { board = project } label: {
                        Label(project.name, systemImage: "rectangle.stack").lineLimit(1)
                    }
                }
                ForEach(items) { item in
                    let needsRender = item.importedAsset?.needsMacRender == true
                    Button {
                        do { try session.append(item); didAdd() }
                        catch { self.error = error.localizedDescription }
                    } label: {
                        HStack {
                            MediaPoster(url: item.poster, kind: item.source.kind)
                                .frame(width: 58, height: 44).clipShape(.rect(cornerRadius: 7))
                            VStack(alignment: .leading) {
                                Text(item.source.displayName).font(.subheadline.bold()).lineLimit(1)
                                Text(needsRender ? "Render on Mac to add" : "\(item.source.kind.rawValue.capitalized) · \(timeLabel(item.duration))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if needsRender {
                                Image(systemName: "desktopcomputer").foregroundStyle(.secondary)
                            } else {
                                Image(systemName: "plus.circle.fill").foregroundStyle(.orange)
                            }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    .disabled(needsRender)
                    .contextMenu {
                        if let asset = item.importedAsset, asset.realityFilm != nil {
                            Button("Edit as New Take", systemImage: "cube") { source = asset }
                        }
                    }
                    .accessibilityLabel(needsRender ? "\(item.source.displayName), render on Mac to add" : "Add \(item.source.displayName) to timeline")
                }
            }
            .listStyle(.plain)
            .overlay {
                if items.isEmpty && boards.isEmpty {
                    ContentUnavailableView("No media", systemImage: "photo.on.rectangle.angled",
                                           description: Text("Import from Photos or Files, then tap a clip to add it."))
                }
            }
        }
        .busy(status)
        .sheet(isPresented: $newScene) { RealityFilmSheet(sequence: session.sequence) }
        .sheet(item: $source) { RealityFilmSheet(source: $0) }
        .filmAlert($error)
        .sheet(item: $board) { project in
            NavigationStack {
                List(project.board.scenes) { scene in
                    HStack {
                        if let take = scene.selected, let asset = assets.first(where: { $0.id == take.asset }) {
                            MediaPoster(url: Footage(asset).poster, kind: Footage(asset).source.kind)
                                .frame(width: 90, height: 60).clipShape(.rect(cornerRadius: 8))
                        }
                        VStack(alignment: .leading) {
                            Text(scene.title).bold()
                            Text(scene.action).font(.callout)
                            Text("\(scene.frames) frames").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }.navigationTitle(project.name)
                .toolbar { Button("Done") { board = nil } }
            }
        }
        .fileImporter(isPresented: $files, allowedContentTypes: [.movie, .audio, .image], allowsMultipleSelection: true) { result in
            do {
                let urls = try result.get()
                load(count: urls.count) { index in try await session.importFile(urls[index]) }
            } catch { self.error = error.localizedDescription }
        }
        .onChange(of: photos) { _, selection in
            guard !selection.isEmpty else { return }
            photos = []
            load(count: selection.count) { index in
                guard let media = try await selection[index].loadTransferable(type: PickedMedia.self) else {
                    throw FilmError("Photos couldn’t provide this item.")
                }
                defer { try? FileManager.default.removeItem(at: media.url.deletingLastPathComponent()) }
                try await session.importFile(media.url)
            }
        }
    }

    private var importButtons: some View {
        HStack {
            PhotosPicker(selection: $photos, selectionBehavior: .ordered, matching: .any(of: [.videos, .images])) {
                Label("Photos", systemImage: "photo")
            }
            Button("Files", systemImage: "folder") { files = true }
            Button("3D Film", systemImage: "cube") { newScene = true }
        }.buttonStyle(.bordered).fixedSize()
    }

    private func load(count: Int, operation: @escaping (Int) async throws -> Void) {
        Task {
            defer { status = nil }
            do {
                for index in 0..<count {
                    status = "Importing \(index + 1) of \(count)…"
                    try await operation(index)
                }
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct MediaPoster: View {
    let url: URL?
    let kind: SourceKind
    @State private var image: UIImage?

    var body: some View {
        Color.secondary.opacity(0.15).overlay {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: kind.symbol)
            }
        }.clipped().task(id: url) {
            image = nil
            guard let url else { return }
            image = await Task.detached {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceThumbnailMaxPixelSize: 360,
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true
                      ] as CFDictionary) else { return nil as UIImage? }
                return UIImage(cgImage: cg)
            }.value
        }
    }
}

extension SourceKind {
    var symbol: String {
        switch self {
        case .image: "photo"
        case .audio: "waveform"
        case .captions: "captions.bubble"
        case .zoom: "magnifyingglass"
        default: "film"
        }
    }
}

func timeLabel(_ seconds: Double) -> String {
    let value = Int(exactly: (max(0, seconds) * 10).rounded()) ?? 0
    return String(format: "%02d:%02d.%d", value / 600, value / 10 % 60, value % 10)
}
