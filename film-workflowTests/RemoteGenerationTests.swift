import CoreGraphics
import FilmCoreProtocol
import Foundation
import SwiftData
import Testing
@testable import film_workflow

@MainActor
struct RemoteGenerationTests {
    @Test func remoteCaptionBreaksPreserveVersionAndSkipChangedRows() throws {
        let schema = Schema([CaptionProject.self, CaptionSegment.self])
        let container = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = container.mainContext
        let project = CaptionProject(name: "Fixture")
        context.insert(project)
        let version = CaptionTranscriptionService.writeSegments(of: project, with: [
            CaptionCue(startMs: 0, endMs: 1_000, text: "First line"),
            CaptionCue(startMs: 1_000, endMs: 2_000, text: "Second line")
        ], context: context, provider: .openAI)
        try context.save()
        let originals = project.orderedSegments.compactMap { RemoteGeneration.refinableCue($0) }
        #expect(originals.count == 2)
        let pieces = try originals.flatMap { cue in
            try #require(CaptionAISplitter.split(cue, into: cue.text.components(separatedBy: " ")))
        }
        let last = try #require(project.orderedSegments.last)
        last.text = "Other client's edit"
        let count = try RemoteGeneration.applySplits(pieces, to: originals, versionID: version.id,
                                                     project: project, context: context)
        #expect(count == 3)
        #expect(project.activeVersionID == version.id)
        #expect(project.activeVersion?.segmentCount == 3)
        #expect(project.orderedSegments.map(\.text) == ["First", "line", "Other client's edit"])
        #expect(project.orderedSegments.first?.uuid == originals.first?.originSegmentID)
    }

    @Test func progressIsScopedToOneRemoteRenderAndCancellationStopsItsTask() async throws {
        let queue = LocalVideoGenerationQueue()
        let documentID = UUID()
        let render = ActiveLocalRender(id: "local-job", documentID: documentID,
            videoProjectID: UUID(), projectName: "Fixture", modelID: "fixture", prompt: "",
            totalFrames: 17, startedAt: Date(), totalSteps: 10)
        let preview = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".rgb")
        try Data([255, 0, 0]).write(to: preview)
        defer { try? FileManager.default.removeItem(at: preview) }
        do {
            _ = try await queue.performRemote(render) {
                @MainActor func event(_ details: JSONValue, job: String = "local-job") -> JSONValue {
                    .object(["footageID": .string(render.videoProjectID.uuidString),
                             "jobID": .string(job), "localEvent": details])
                }
                let step: JSONValue = .object(["type": .string("step"), "index": .int(5), "total": .int(10)])
                queue.receiveProgress(event(step), documentID: UUID())
                queue.receiveProgress(event(step, job: "stale-job"), documentID: documentID)
                #expect(queue.active?.step == 0)
                queue.receiveProgress(event(step), documentID: documentID)
                #expect(queue.active?.stepFraction == 0.5)
                let frame = event(.object(["type": .string("preview"), "path": .string(preview.path),
                                           "width": .int(1), "height": .int(1)]))
                queue.receiveProgress(frame, documentID: documentID)
                #expect(queue.active?.preview?.width == 1)
                queue.setPreviewsEnabled(false)
                queue.receiveProgress(frame, documentID: documentID)
                #expect(queue.active?.preview == nil)
                queue.cancel(jobID: render.id)
                #expect(queue.active?.isCancelling == true)
                try Task.checkCancellation()
                Issue.record("Cancelling the render did not cancel its RPC task")
                throw CancellationError()
            }
        } catch is CancellationError {}
        #expect(!queue.isBusy)
    }
}
