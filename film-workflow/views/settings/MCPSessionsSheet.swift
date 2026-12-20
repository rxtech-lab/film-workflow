import SwiftUI

struct MCPSessionsSheet: View {
    let projects: MCPFilmProjects
    @Environment(\.dismiss) private var dismiss
    @State private var pendingTrash: MCPFilmProjects.Film?
    @State private var failure: String?
    @State private var status: String?
    @State private var sizes: [UUID: Int64] = [:]

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                Text("MCP saves footage here when no film is selected. Close a project before moving it to Trash.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding()
                Divider()
                List(projects.sessions) { film in
                    sessionRow(film)
                }
                .listStyle(.inset)
                .overlay {
                    if projects.sessions.isEmpty {
                        ContentUnavailableView("No session projects", systemImage: "film",
                            description: Text("Projects created automatically by MCP will appear here."))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .navigationTitle("MCP Session Projects")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .overlay(alignment: .bottom) {
                if let status {
                    Label(status, systemImage: "checkmark.circle.fill")
                        .padding(12)
                        .background(.regularMaterial, in: Capsule())
                        .padding()
                        .task(id: status) {
                            try? await Task.sleep(for: .seconds(2))
                            if !Task.isCancelled { self.status = nil }
                        }
                }
            }
            .confirmationDialog("Move this session project to Trash?", isPresented: Binding(
                get: { pendingTrash != nil }, set: { if !$0 { pendingTrash = nil } }
            ), titleVisibility: .visible, presenting: pendingTrash) { film in
                Button("Move to Trash", role: .destructive) {
                    do {
                        try projects.trash(film)
                        status = String(localized: "Moved to Trash")
                    } catch { failure = error.localizedDescription }
                }
                Button("Cancel", role: .cancel) {}
            } message: { film in
                Text("“\(film.name)” and all footage stored inside it will move to Trash.")
            }
            .alert("Couldn’t Update Session", isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )) {
                Button("OK") { projects.refresh() }
            } message: { Text(failure ?? "") }
        }
        .frame(width: 540, height: 400)
        .onAppear { projects.refresh() }
    }

    private func sessionRow(_ film: MCPFilmProjects.Film) -> some View {
        let isOpen = ProjectDocumentController.shared.document(for: film.url) != nil
        return HStack(spacing: 12) {
            Image(systemName: "film.stack")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(film.name).font(.headline)
                Text(film.metadata.createdAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let bytes = sizes[film.id] {
                Text(bytes.formatted(.byteCount(style: .file)))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Button(isOpen ? "Show" : "Open") {
                do {
                    try projects.show(film)
                    dismiss()
                } catch { failure = error.localizedDescription }
            }
            .buttonStyle(.bordered)
            Button("Show in Finder", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([film.url])
            }
            .labelStyle(.iconOnly)
            .help("Show in Finder")
            Button("Move to Trash", systemImage: "trash", role: .destructive) {
                pendingTrash = film
            }
            .labelStyle(.iconOnly)
            .disabled(isOpen)
            .help(isOpen ? "Close this project before moving it to Trash" : "Move to Trash")
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 6)
        .task(id: film.id) {
            sizes[film.id] = await Self.packageSize(at: film.url)
        }
    }

    @concurrent private static func packageSize(at url: URL) async -> Int64? {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) else { return nil }
        var total: Int64 = 0
        while let file = files.nextObject() as? URL {
            if Task.isCancelled { return nil }
            guard let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }
}
