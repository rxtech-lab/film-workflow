import FilmMotionRuntime
import Foundation
import SwiftData
import Testing
import VideoEditorCore

@testable import film_workflow

@Suite("Project Multi-Language Translation", .serialized)
@MainActor
struct ProjectTranslationTests {
    private func makeDocument() throws -> (document: ProjectDocument, root: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ProjectTranslationTests-\(UUID().uuidString)")
        let doc = try ProjectDocument.create(at: root.appendingPathComponent("Test.rxfilmstudio"))
        return (doc, root)
    }

    @Test("Remotion project stores per-language variants, symlinks public, and resolves nested sources")
    func remotionTranslationVariants() async throws {
        let (document, root) = try makeDocument()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = document.container.mainContext

        let project = RemotionProject(name: "Hero Card")
        project.compositionSource = """
        import { AbsoluteFill } from "remotion";
        export const COMPOSITION_FPS = 30;
        export const COMPOSITION_DURATION_IN_FRAMES = 60;
        export const COMPOSITION_WIDTH = 1920;
        export const COMPOSITION_HEIGHT = 1080;
        export const MyComposition = () => <AbsoluteFill>Hello World</AbsoluteFill>;
        """
        context.insert(project)
        try context.save()
        try RemotionCodeBuilder.writeComposition(project: project, source: project.compositionSource)

        // Write a translated variant via MCP tool
        let translatedSource = project.compositionSource.replacingOccurrences(of: "Hello World", with: "你好世界")
        let writeResult = try await RemotionMCPHandlers.handle(
            name: "remotion_write_file",
            arguments: [
                "footage_id": project.id.uuidString,
                "path": "src/Composition.tsx",
                "content": translatedSource,
                "language": "zh-Hans"
            ],
            context: context
        )
        let structured = writeResult["structuredContent"] as? [String: Any]
        #expect(structured?["ok"] as? Bool == true)
        #expect(structured?["language"] as? String == "zh-Hans")
        #expect(project.supportedLanguages == ["zh-Hans"])
        #expect(project.compositionSource.contains("Hello World"))
        #expect(project.compositionSource(for: "zh-Hans").contains("你好世界"))
        #expect(project.effectiveLanguage("zh-Hans") == "zh-Hans")
        #expect(project.effectiveLanguage("ja") == "")

        // Nested project resolution switches source by requested language while sharing public/
        let origNested = try MotionSequenceEngine.nestedProject(project, language: "")
        let zhNested = try MotionSequenceEngine.nestedProject(project, language: "zh-Hans")
        #expect(origNested.files["src/Composition.tsx"]?.contains("Hello World") == true)
        #expect(zhNested.files["src/Composition.tsx"]?.contains("你好世界") == true)
        #expect(origNested.publicDirectory == zhNested.publicDirectory)

        // Removing translation cleans up state and directory
        project.activeLanguage = "zh-Hans"
        project.removeTranslation("zh-Hans", context: context)
        #expect(project.supportedLanguages.isEmpty)
        #expect(project.activeLanguage == "")
        #expect(!FileManager.default.fileExists(atPath: project.translationDir(for: "zh-Hans").path))

        await document.close()
    }

    @Test("Narrative project stores per-language scripts and filters takes dynamically in DocumentMediaResolver")
    func narrativeTranslationAndResolver() async throws {
        let (document, root) = try makeDocument()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = document.container.mainContext

        let narrative = NarrativeProject(name: "Intro VO")
        let speakerID = narrative.speakers[0].id
        let para = NarrativeParagraph(speakerId: speakerID, emotion: "calm", content: "Welcome to our demo.")
        narrative.paragraphs = [para]
        context.insert(narrative)

        let origRel = try document.storage.saveAudio(Data("orig-audio".utf8), extension: "wav", kind: .narration)
        let origTake = GeneratedNarrative(audioFilePath: origRel, transcriptText: "Welcome to our demo.", project: narrative, languageCode: "")
        context.insert(origTake)

        let jaRel = try document.storage.saveAudio(Data("ja-audio".utf8), extension: "wav", kind: .narration)
        let jaTake = GeneratedNarrative(audioFilePath: jaRel, transcriptText: "デモへようこそ。", project: narrative, languageCode: "ja")
        context.insert(jaTake)
        try context.save()

        // Save translated script via MCP podcast_set_translation
        let mcpResult = try await MCPPodcastHandlers.handle(
            name: "podcast_set_translation",
            arguments: [
                "footage_id": narrative.id.uuidString,
                "language": "ja",
                "paragraphs": [
                    ["id": para.id.uuidString, "content": "デモへようこそ。"]
                ],
                "activate": true
            ],
            context: context
        )
        let structured = mcpResult["structuredContent"] as? [String: Any]
        #expect(structured?["ok"] as? Bool == true)
        #expect(narrative.activeLanguage == "ja")
        #expect(narrative.supportedLanguages == ["ja"])
        #expect(narrative.effectiveParagraphs(for: "ja").first?.content == "デモへようこそ。")
        #expect(narrative.effectiveParagraphs(for: "").first?.content == "Welcome to our demo.")

        // DocumentMediaResolver dynamically resolves the Japanese audio take when sequence language is "ja"
        let source = ClipSource(id: DocumentMediaResolver.sourceID(.narration, origTake.id), kind: .audio, displayName: "VO")
        let origResolver = DocumentMediaResolver(document: document, width: 1920, height: 1080, fps: 30, language: "")
        let jaResolver = DocumentMediaResolver(document: document, width: 1920, height: 1080, fps: 30, language: "ja")
        let esResolver = DocumentMediaResolver(document: document, width: 1920, height: 1080, fps: 30, language: "es")

        if case .file(let url, _, _) = try await origResolver.resolve(source) {
            #expect(url == origTake.audioURL)
        } else {
            Issue.record("Expected file media for original narration")
        }
        if case .file(let url, _, _) = try await jaResolver.resolve(source) {
            #expect(url == jaTake.audioURL)
        } else {
            Issue.record("Expected file media for Japanese narration")
        }
        if case .file(let url, _, _) = try await esResolver.resolve(source) {
            // Untranslated language falls back cleanly to original take.
            #expect(url == origTake.audioURL)
        } else {
            Issue.record("Expected fallback file media for untranslated narration")
        }

        await document.close()
    }

    @Test("Caption MCP batch translation writes segment translations and activates language")
    func captionBatchTranslation() async throws {
        let (document, root) = try makeDocument()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = document.container.mainContext

        let caption = CaptionProject(name: "Subtitles")
        context.insert(caption)
        let seg0 = CaptionSegment(orderIndex: 0, startMs: 0, endMs: 1500, text: "Hello")
        let seg1 = CaptionSegment(orderIndex: 1, startMs: 1500, endMs: 3000, text: "Goodbye")
        seg0.project = caption
        seg1.project = caption
        caption.segments = [seg0, seg1]
        context.insert(seg0)
        context.insert(seg1)
        try context.save()

        let result = try await MCPCaptionHandlers.handle(
            name: "caption_set_translations",
            arguments: [
                "footage_id": caption.projectUUID.uuidString,
                "language": "es",
                "translations": [
                    ["index": 0, "text": "Hola"],
                    ["index": 1, "text": "Adiós"]
                ],
                "activate": true,
                "engine": "Claude Code",
                "model": "sonnet"
            ],
            context: context
        )
        let structured = result["structuredContent"] as? [String: Any]
        #expect(structured?["written"] as? Int == 2)
        #expect(caption.translatedLanguages == ["es"])
        #expect(caption.displayedTranslationLanguage == "es")
        #expect(seg0.translatedText("es") == "Hola")
        #expect(seg1.translatedText("es") == "Adiós")

        await document.close()
    }

    @Test("Sequence aggregates languages across clips, switches active language, and respects scope in prompts")
    func sequenceMultiLanguageAndScope() async throws {
        let (document, root) = try makeDocument()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = document.container.mainContext

        let remotion = RemotionProject(name: "Title Card")
        remotion.upsertTranslation(languageCode: "zh-Hans", compositionSource: "// zh")
        context.insert(remotion)

        let narrative = NarrativeProject(name: "VO")
        let take = GeneratedNarrative(audioFilePath: "Media/Narration/orig.wav", transcriptText: "Hi", project: narrative)
        narrative.upsertTranslation(NarrativeTranslation(languageCode: "ja", paragraphs: []))
        context.insert(narrative)
        context.insert(take)

        let caption = CaptionProject(name: "Subs")
        let seg = CaptionSegment(orderIndex: 0, startMs: 0, endMs: 1000, text: "Hi")
        seg.setTranslation("Bonjour", language: "fr", engine: "Agent", model: "")
        seg.project = caption
        caption.segments = [seg]
        caption.ensureVersioned()
        caption.refreshTranslationSummary()
        context.insert(caption)
        context.insert(seg)

        let sequence = SequenceProject(name: "Main Cut")
        var timeline = sequence.timeline
        if let vTrack = timeline.tracks.firstIndex(where: { $0.kind == .video }) {
            timeline.tracks[vTrack].clips.append(Clip(source: remotion.clipSource, start: 0, duration: 5))
        }
        if let aTrack = timeline.tracks.firstIndex(where: { $0.kind == .audio }) {
            timeline.tracks[aTrack].clips.append(Clip(source: ClipSource(id: DocumentMediaResolver.sourceID(.narration, take.id), kind: .audio, displayName: "VO"), start: 0, duration: 5))
        }
        if let cTrack = timeline.tracks.firstIndex(where: { $0.kind == .caption || $0.kind == .overlay }) {
            timeline.tracks[cTrack].clips.append(Clip(source: caption.clipSource, start: 0, duration: 5))
        } else {
            timeline.tracks.append(Track(kind: .caption, name: "C1", clips: [Clip(source: caption.clipSource, start: 0, duration: 5)]))
        }
        sequence.timeline = timeline
        context.insert(sequence)
        try context.save()

        // Sequence discovers all languages across its clips
        #expect(sequence.availableLanguages(in: context) == ["fr", "ja", "zh-Hans"])

        // LibraryIndex rows mark all 4 types as supporting translation
        let index = LibraryIndex(narrations: [narrative], captions: [caption], remotions: [remotion], sequences: [sequence])
        let rowsByKind = Dictionary(uniqueKeysWithValues: index.rows().map { ($0.id.kind, $0) })
        #expect(rowsByKind[.remotion]?.supportsTranslation == true)
        #expect(rowsByKind[.narration]?.supportsTranslation == true)
        #expect(rowsByKind[.caption]?.supportsTranslation == true)
        #expect(rowsByKind[.sequence]?.supportsTranslation == true)
        #expect(rowsByKind[.sequence]?.supportedLanguages == ["fr", "ja", "zh-Hans"])

        // Sequence MCP tool sets active language
        _ = try await MCPSequenceHandlers.handle(
            name: "sequence_set_language",
            arguments: ["sequence_id": sequence.id.uuidString, "language": "zh-Hans", "activate": true],
            context: context
        )
        #expect(sequence.activeLanguage == "zh-Hans")

        // Caption timeline helper switches default caption clips to sequence active language
        let localizedTimeline = SequenceCaptionSources.timeline(sequence.timeline, applyingSequenceLanguage: "zh-Hans")
        let capClip = localizedTimeline.allClips.first { $0.source.kind == .captions }
        #expect(capClip?.captions.languages == ["zh-Hans"])

        // Partial scope prompt only includes checked categories (Video + Captions, excluding Narrative)
        let partialRequest = TranslationCoordinator.Request(
            target: .sequence(sequence.id),
            targetName: sequence.name,
            targetLanguage: "ko",
            sequenceScope: SequenceTranslationScope(includeVideo: true, includeNarrative: false, includeCaption: true),
            backend: .claudeCode,
            model: "sonnet",
            effort: "high"
        )
        let instruction = TranslationCoordinator.buildInstruction(request: partialRequest, context: context)
        #expect(instruction.contains("### Video (Remotion clips)"))
        #expect(instruction.contains(remotion.id.uuidString))
        #expect(!instruction.contains("### Narrative"))
        #expect(instruction.contains("### Captions"))
        #expect(instruction.contains(caption.projectUUID.uuidString))
        #expect(instruction.contains("sequence_set_language"))

        // Custom user-message parser extracts structured summary for TranslationRequestCard
        let parsedSeq = TranslationRequestSummary.parse(from: instruction)
        #expect(parsedSeq?.kind == .sequence)
        #expect(parsedSeq?.targetName == "Main Cut")
        #expect(parsedSeq?.languageCode == "ko")
        #expect(parsedSeq?.scopeParts == ["Video", "Captions"])

        let remotionInstruction = TranslationCoordinator.buildInstruction(
            request: TranslationCoordinator.Request(
                target: .remotion(remotion.id),
                targetName: "TS vs Go • Four setups and four rounds",
                targetLanguage: "ar",
                backend: .claudeCode
            ),
            context: context
        )
        let parsedRemotion = TranslationRequestSummary.parse(from: remotionInstruction)
        #expect(parsedRemotion?.kind == .remotion)
        #expect(parsedRemotion?.targetName == "TS vs Go • Four setups and four rounds")
        #expect(parsedRemotion?.languageCode == "ar")
        #expect(parsedRemotion?.scopeParts.isEmpty == true)

        let narrativeInstruction = TranslationCoordinator.buildInstruction(
            request: TranslationCoordinator.Request(
                target: .narrative(narrative.id),
                targetName: "Intro VO",
                targetLanguage: "ja",
                backend: .claudeCode
            ),
            context: context
        )
        let parsedNarrative = TranslationRequestSummary.parse(from: narrativeInstruction)
        #expect(parsedNarrative?.kind == .narration)
        #expect(parsedNarrative?.targetName == "Intro VO")
        #expect(parsedNarrative?.languageCode == "ja")

        let captionInstruction = TranslationCoordinator.buildInstruction(
            request: TranslationCoordinator.Request(
                target: .caption(caption.projectUUID),
                targetName: "Subtitles",
                targetLanguage: "zh-Hans",
                backend: .claudeCode
            ),
            context: context
        )
        let parsedCaption = TranslationRequestSummary.parse(from: captionInstruction)
        #expect(parsedCaption?.kind == .caption)
        #expect(parsedCaption?.targetName == "Subtitles")
        #expect(parsedCaption?.languageCode == "zh-Hans")

        #expect(TranslationRequestSummary.parse(from: "Please make the title bigger") == nil)

        await document.close()
    }

    @Test("TranslationCoordinator supports concurrent jobs, switching, pending languages, and per-job cancel")
    func concurrentTranslationJobsAndSwitching() {
        let coordinator = TranslationCoordinator()
        let docID = UUID()
        let seqID = UUID()
        let remotionID = UUID()
        let seqItem = LibraryItemID(kind: .sequence, id: seqID)
        let remotionItem = LibraryItemID(kind: .remotion, id: remotionID)

        let jobAR = TranslationCoordinator.ActiveJob(
            id: UUID(),
            documentID: docID,
            target: .sequence(seqID),
            targetName: "Main Cut",
            targetLanguage: "ar",
            sequenceScope: SequenceTranslationScope(includeVideo: true, includeNarrative: false, includeCaption: false),
            affectedItemIDs: [seqItem, remotionItem],
            threadID: UUID(),
            agentLabel: "Codex",
            thinkingLabel: "High",
            statusText: "Translating…",
            isRunning: true,
            errorMessage: nil,
            completedSummary: nil
        )
        let jobJA = TranslationCoordinator.ActiveJob(
            id: UUID(),
            documentID: docID,
            target: .sequence(seqID),
            targetName: "Main Cut",
            targetLanguage: "ja",
            sequenceScope: SequenceTranslationScope(includeVideo: true, includeNarrative: true, includeCaption: true),
            affectedItemIDs: [seqItem, remotionItem],
            threadID: UUID(),
            agentLabel: "Claude Code",
            thinkingLabel: nil,
            statusText: "Translating…",
            isRunning: true,
            errorMessage: nil,
            completedSummary: nil
        )

        coordinator.registerJob(jobAR)
        coordinator.registerJob(jobJA)

        #expect(coordinator.jobs(for: docID).count == 2)
        #expect(coordinator.runningJobCount(for: docID) == 2)
        #expect(coordinator.selectedJob(for: docID)?.id == jobJA.id)

        // Pending languages appear for both the sequence and its included Remotion clip
        #expect(coordinator.pendingLanguages(for: seqItem, in: docID) == ["ar", "ja"])
        #expect(coordinator.pendingLanguages(for: remotionItem, in: docID) == ["ar", "ja"])

        // Switch tasks back and forth
        coordinator.selectPreviousJob(for: docID)
        #expect(coordinator.selectedJob(for: docID)?.id == jobAR.id)
        coordinator.selectNextJob(for: docID)
        #expect(coordinator.selectedJob(for: docID)?.id == jobJA.id)
        coordinator.selectJob(jobAR.id, for: docID)
        #expect(coordinator.selectedJob(for: docID)?.id == jobAR.id)

        // Cancelling one job leaves the other concurrent translation running and focused
        coordinator.cancel(jobID: jobAR.id, documentID: docID)
        #expect(coordinator.jobs(for: docID).count == 1)
        #expect(coordinator.selectedJob(for: docID)?.id == jobJA.id)
        #expect(coordinator.pendingLanguages(for: seqItem, in: docID) == ["ja"])

        coordinator.cancelAll(documentID: docID)
        #expect(coordinator.jobs(for: docID).isEmpty)
        #expect(coordinator.selectedJob(for: docID) == nil)
        #expect(coordinator.pendingLanguages(for: seqItem, in: docID).isEmpty)
    }
}
