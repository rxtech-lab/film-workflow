import Foundation
import SwiftData

/// Each generation of the projection is fetched once. The model context
/// preserves object identities while FilmTable reconciles rows by UUID.
@MainActor @Observable
final class FilmEditorStore {
    private let session: RemoteFilmDocumentSession
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private var cache: [ObjectIdentifier: Any] = [:]
    @ObservationIgnored private var version = -1

    init(session: RemoteFilmDocumentSession, context: ModelContext) {
        self.session = session
        self.context = context
    }

    private func rows<Model: PersistentModel>(_ order: SortDescriptor<Model>) -> [Model] {
        if session.changeCount != version {
            cache.removeAll()
            version = session.changeCount
        }
        let key = ObjectIdentifier(Model.self)
        if let models = cache[key] as? [Model] { return models }
        do {
            let models = try context.fetch(FetchDescriptor<Model>(sortBy: [order]))
            cache[key] = models
            return models
        } catch {
            NSLog("Failed to read editor projection: %@", error.localizedDescription)
            return []
        }
    }

    var recordings: [ScreenRecordingProject] { rows(SortDescriptor(\ScreenRecordingProject.updatedAt, order: .reverse)) }
    var audioRecordings: [AudioRecordingProject] { rows(SortDescriptor(\AudioRecordingProject.updatedAt, order: .reverse)) }
    var music: [MusicProject] { rows(SortDescriptor(\MusicProject.updatedAt, order: .reverse)) }
    var narrations: [NarrativeProject] { rows(SortDescriptor(\NarrativeProject.updatedAt, order: .reverse)) }
    var captions: [CaptionProject] { rows(SortDescriptor(\CaptionProject.updatedAt, order: .reverse)) }
    var images: [ImageGenProject] { rows(SortDescriptor(\ImageGenProject.updatedAt, order: .reverse)) }
    var videos: [VideoGenProject] { rows(SortDescriptor(\VideoGenProject.updatedAt, order: .reverse)) }
    var remotions: [RemotionProject] { rows(SortDescriptor(\RemotionProject.updatedAt, order: .reverse)) }
    var imported: [ImportedAsset] { rows(SortDescriptor(\ImportedAsset.updatedAt, order: .reverse)) }
    var storyboards: [StoryboardProject] { rows(SortDescriptor(\StoryboardProject.updatedAt, order: .reverse)) }
    var sequences: [SequenceProject] { rows(SortDescriptor(\SequenceProject.updatedAt, order: .reverse)) }
    var groups: [ProjectGroup] { rows(SortDescriptor(\ProjectGroup.name)) }
    var sequenceRenders: [SequenceRender] { rows(SortDescriptor(\SequenceRender.versionNumber, order: .reverse)) }
    var remotionRenders: [RemotionRender] { rows(SortDescriptor(\RemotionRender.versionNumber, order: .reverse)) }
}
