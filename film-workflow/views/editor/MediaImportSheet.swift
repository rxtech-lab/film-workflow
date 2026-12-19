import AppKit
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Asks whether dropped files should be copied into the film or referenced.
struct MediaImportSheet: View {
    let urls: [URL]
    let groupID: UUID?
    var onLinked: (ImportedAsset) -> Void = { _ in }
    let onDone: () -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(\.projectStorage) private var storage
    @State private var copyIntoFilm = true
    @State private var isImporting = false
    @State private var errorMessage: String?

    private var supported: [URL] {
        urls.filter { Self.kind(of: $0) != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Import \(supported.count) file\(supported.count == 1 ? "" : "s")")
                .font(.headline)
            List(supported, id: \.self) { url in
                Label(url.lastPathComponent, systemImage: url.isBlenderProject ? "cube.fill" : Self.kind(of: url)?.systemImage ?? "doc")
            }
            .frame(height: min(200, CGFloat(supported.count) * 26 + 20))
            if supported.contains(where: \.isBlenderProject) {
                Label("Blender files (.blend) become 3D films and stay linked at their original location. Rendered movies are stored inside the film.", systemImage: "link")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if supported.contains(where: { !$0.isBlenderProject }) {
                Picker(supported.contains(where: \.isBlenderProject) ? "Other media" : "Storage", selection: $copyIntoFilm) {
                    Text("Copy into the film").tag(true)
                    Text("Leave in place (reference)").tag(false)
                }
                .pickerStyle(.radioGroup)
                .filmTip(.importStorage, when: !isImporting)
                Text(copyIntoFilm
                     ? "Copied media travels with the film and uses additional disk space."
                     : "Referenced media stays outside the film and may need relinking if moved.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onDone).keyboardShortcut(.cancelAction)
                Button("Import") { Task { await runImport() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(isImporting || supported.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
        .disabled(isImporting)
        .interactiveDismissDisabled(isImporting)
        .overlay {
            if isImporting {
                ProgressView("Importing media…")
                    .padding(20).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .alert("Couldn’t import media", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) { Button("OK", role: .cancel) {} } message: { Text(errorMessage ?? "") }
    }

    static func kind(of url: URL) -> ImportedAssetKind? {
        if url.isBlenderProject { return .video }
        guard let type = UTType(filenameExtension: url.pathExtension) else { return nil }
        if type.conforms(to: .movie) { return .video }
        if type.conforms(to: .audio) { return .audio }
        if type.conforms(to: .image) { return .image }
        return nil
    }

    private func runImport() async {
        guard !isImporting else { return }
        FilmFeatureTip.importStorage.didPerform()
        isImporting = true
        defer { isImporting = false }
        var staged: [ImportedAsset] = []
        var createdFiles: [String] = []
        do {
            for url in supported {
                guard let kind = Self.kind(of: url) else { continue }
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                let asset = try await MediaImporter.prepare(
                    url: url, kind: kind, name: url.deletingPathExtension().lastPathComponent,
                    groupID: groupID, storage: storage, copy: copyIntoFilm, securityScoped: true)
                staged.append(asset)
                if let path = asset.relativePath { createdFiles.append(path) }
                if let thumbnail = asset.thumbnailFilePath { createdFiles.append(thumbnail) }
            }
            // Save other edits separately so a failed import only rolls back this batch.
            try modelContext.save()
            for asset in staged { modelContext.insert(asset) }
            do { try modelContext.save() } catch {
                modelContext.rollback()
                throw error
            }
        } catch {
            for path in createdFiles { storage.deleteFile(at: path) }
            errorMessage = error.localizedDescription
            return
        }
        if let linked = staged.first(where: \.isBlender) { onLinked(linked) }
        onDone()
    }
}
