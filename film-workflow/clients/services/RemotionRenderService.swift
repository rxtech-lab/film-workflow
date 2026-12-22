#if os(macOS)
import Foundation
import FilmCoreProtocol
import SwiftData

extension RemotionRenderService {
    /// Returns a matching cached render, or renders a new version.
    static func ensureRender(
        project: RemotionProject,
        width: Int,
        height: Int,
        fps: Int,
        context: ModelContext,
        force: Bool = false,
        preserveAlpha: Bool = false,
        language: String? = nil,
        onProgress: @escaping @MainActor (RenderProgress) -> Void
    ) async throws -> RemotionRender {
        let storage = ProjectStorage.forContainer(context.container)
        guard let session = storage.session else { throw RPCError.disconnected }
        if context.hasChanges { try context.save() }
        let stop = session.observeRender(sequenceID: project.id) { value in
            onProgress(RenderProgress(stage: value == 1 ? .encoding : .rendering, fraction: value))
        }
        defer { stop() }
        onProgress(RenderProgress(stage: .starting))
        let result: JSONValue
        do {
            result = try await session.call("remotion.render", params: [
                "footageID": .string(project.id.uuidString),
                "width": .int(width), "height": .int(height), "fps": .int(fps),
                "force": .bool(force), "preserveAlpha": .bool(preserveAlpha),
                "language": .string(language ?? project.activeLanguage)
            ])
        } catch let error as RPCError where error.code == RPCError.cancelled.code {
            throw CancellationError()
        }
        guard let id = result["renderID"]?.string.flatMap(UUID.init(uuidString:)),
              let row = try context.container.mainContext.fetch(
                FetchDescriptor<RemotionRender>(predicate: #Predicate { $0.id == id })
              ).first else {
            throw MotionSwiftEngine.Failure("The exported composition could not be loaded from the film.")
        }
        return row
    }

    static func delete(_ render: RemotionRender, context: ModelContext) {
        let storage = ProjectStorage.forContainer(context.container)
        storage.deleteFile(at: render.filePath)
        if let thumbnail = render.thumbnailFilePath { storage.deleteFile(at: thumbnail) }
        context.delete(render)
    }

    /// Removes every render of a project. Called before the project row goes.
    static func deleteAll(for project: RemotionProject, context: ModelContext) {
        for render in renders(for: project, context: context) {
            delete(render, context: context)
        }
    }

    /// Copies a render to a user-chosen location.
    static func export(_ render: RemotionRender, to destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.copyItem(at: render.videoURL, to: destination)
    }
}
#endif
