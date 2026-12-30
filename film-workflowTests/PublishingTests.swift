import AppKit
import Foundation
import PDFKit
import SwiftData
import Testing
import VideoEditorCore

@testable import film_workflow

@Suite("Publishing", .serialized)
@MainActor
struct PublishingTests {
    // MARK: - Helpers

    /// Answers requests from a script and records them.
    private final class Server: @unchecked Sendable {
        var calls: [String] = []
        var answers: [String: [String]] = [:]
        var api: SocialAPI {
            SocialAPI { [self] method, path, _ in try await reply("\(method) \(path)") }
        }
        @MainActor private func reply(_ key: String) throws -> Data {
            calls.append(key)
            guard var queue = answers[key], !queue.isEmpty else { throw BackendError.badRequest("unexpected \(key)") }
            let next = queue.count > 1 ? queue.removeFirst() : queue[0]
            answers[key] = queue
            return Data(next.utf8)
        }
    }

    private func publication(_ status: String, id: String = "p1", views: Int = 10, outdated: Bool = false, percent: Int = 0, error: String = "null") -> String {
        """
        {"id":"\(id)","platform":"youtube","remote_account_id":"UC","account_title":"Channel","status":"\(status)","progress_percent":\(percent),
        "title":"Video \(id)","description":"","tags":[],"visibility":"public","remote_visibility":"private","duration_seconds":60,"can_retry":false,"error":\(error),
        "created_at":"2026-12-01T10:00:00.000Z","published_at":"2026-12-01T10:00:00Z","metrics":{"captured_at":"2026-12-02T10:00:00.123Z","views":\(views)},"report_outdated":\(outdated)}
        """
    }

    private func job(renders: @escaping () throws -> Void = {}) -> PublishJob {
        PublishJob(documentID: UUID(), title: "Video", platform: "youtube", thumbnail: nil, thumbnailData: nil) { _, folder in
            try renders()
            let movie = folder.appendingPathComponent("movie.mp4")
            try Data(repeating: 1, count: 1_000).write(to: movie)
            return movie
        } describe: { video, thumbnail in
            SocialAPI.NewPublication(accountId: "a", fields: ["title": .text("Video")], durationSeconds: 60, video: video, thumbnail: thumbnail)
        }
    }

    private func finish(_ job: PublishJob) async {
        for _ in 0..<500 where job.isRunning { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private static let created = { (publication: String) in
        #"{"publication":\#(publication),"uploads":{"video":{"url":"https://storage.test/v","headers":{}},"thumbnail":null}}"#
    }

    // MARK: - Form

    @Test("The form keeps the server's order, limits and choices")
    func form() async throws {
        let schema = try await SocialAPI.sample.form(for: "youtube")
        #expect(schema.fields.map(\.id) == ["thumbnail", "title", "description", "tags", "visibility", "category", "made_for_kids"])
        #expect(schema.defaults["visibility"] == .text("public") && schema.defaults["made_for_kids"] == .flag(false))
        #expect(schema.fields[0].schema.image?.maxBytes == 2_097_152)

        #expect(schema.problems(in: schema.defaults).keys.sorted() == ["title"])
        var values = schema.defaults
        values["title"] = .text("Harbour")
        #expect(schema.problems(in: values).isEmpty)
        values["title"] = .text("a <b>")
        #expect(schema.problems(in: values)["title"] == "Remove < and >.")
        values["title"] = .text(String(repeating: "x", count: 101))
        #expect(schema.problems(in: values)["title"] != nil)
        // 2,000 Chinese characters are within 5,000 characters but not 5,000 bytes.
        values = schema.defaults.merging(["title": .text("t"), "description": .text(String(repeating: "海", count: 2_000))]) { $1 }
        #expect(schema.problems(in: values).keys.sorted() == ["description"])

        let category = try #require(schema.properties["category"])
        #expect(category.coerced("film & animation") == .text("1") && category.coerced("99") == nil)
        #expect(schema.properties["tags"]?.coerced("#sea, harbour ,, ") == .list(["sea", "harbour"]))
        #expect(PublishFieldSchema.tagLength(["a", "b c"]) == 7)
        #expect(TagField.parse("sea，harbour, #boats") == ["sea", "harbour", "boats"])
    }

    @Test("Dates survive the trip to the server and back")
    func dates() throws {
        let date = Date(timeIntervalSince1970: 1_790_000_000.25)
        let text = try #require(String(data: SocialAPI.encoder.encode(["d": date]), encoding: .utf8))
        #expect(text.contains("Z\"") && !text.contains("ZZ"))
        let back = try SocialAPI.decoder.decode([String: Date].self, from: Data(text.utf8))
        #expect(abs(try #require(back["d"]).timeIntervalSince(date)) < 0.002)
    }

    // MARK: - Pickers

    @Test("The chosen sequence comes first and empty ones are left out")
    func sequenceOrder() throws {
        func sequence(_ name: String, length: TimeInterval) throws -> SequenceProject {
            let sequence = SequenceProject(name: name)
            guard length > 0 else { return sequence }
            var timeline = sequence.timeline
            let track = try #require(timeline.tracks.first { $0.kind == .video })
            try TimelineEditor.insert(&timeline, clip: Clip(source: ClipSource(id: "image:\(UUID())", kind: .image, displayName: name), start: 0, duration: length), on: track.id)
            sequence.timeline = timeline
            return sequence
        }
        let first = try sequence("First", length: 4), second = try sequence("Second", length: 6), empty = try sequence("Empty", length: 0)
        first.updatedAt = Date(); second.updatedAt = Date().addingTimeInterval(-100)
        #expect(ExportChoices.sequences([empty, second, first], preferred: nil).map(\.sequence.name) == ["First", "Second"])
        let chosen = ExportChoices.sequences([empty, first, second], preferred: second.id)
        #expect(chosen.map(\.sequence.name) == ["Second", "First"] && chosen[0].duration == 6)
        #expect(ExportChoices.sequences([empty], preferred: empty.id).isEmpty)

        first.sourceLanguage = "en"
        let versions = ExportChoices.versions(of: first, translated: ["en", "fr", "zh-Hans"])
        #expect(versions.map(\.code) == ["", "fr", "zh-Hans"])
        first.activeLanguage = "fr"
        #expect(ExportChoices.defaultLanguage(for: first, among: versions) == "fr")
        first.activeLanguage = "de"
        #expect(ExportChoices.defaultLanguage(for: first, among: versions) == "")
    }

    @Test("Skimming replaces the thumbnail, then plays on, then lets go")
    func scrubbing() async throws {
        let image = try #require(Self.picture(width: 16, height: 9))
        let source = LibPreviewSource(id: "s", revision: "1", duration: 10, isTemporal: true, canScrub: true) { _, _ in image }
        let scrubber = PreviewScrubber()
        scrubber.move(to: 0.5, source: source, duration: 10, plays: true)
        #expect(scrubber.time == 5)
        // Waits for the state rather than a fixed time, so a busy machine passes too.
        for _ in 0..<500 where scrubber.frame == nil || scrubber.time == 5 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(scrubber.frame != nil)
        #expect(try #require(scrubber.time) > 5)
        scrubber.end()
        #expect(scrubber.frame == nil && scrubber.time == nil)
        scrubber.move(to: 0.2, source: source, duration: 10, plays: false)
        try await Task.sleep(for: .milliseconds(700))
        #expect(scrubber.time == 2)
    }

    // MARK: - Publishing

    @Test("A video is rendered, uploaded, sent and followed until it is online")
    func publishes() async throws {
        let server = Server()
        server.answers = ["POST publications": [Self.created(publication("awaiting_upload"))],
                          "POST publications/p1/start": [#"{"publication":\#(publication("transferring"))}"#],
                          "GET publications/p1": ["transferring", "processing", "published"].map { #"{"publication":\#(publication($0, percent: 50)),"metrics":[],"retention":[],"traffic":[]}"# }]
        var uploads: [String] = []
        let coordinator = PublishCoordinator(api: server.api, pollInterval: .milliseconds(5)) { file, target, progress in
            #expect(FileManager.default.fileExists(atPath: file.path))
            uploads.append(target.url); progress(1)
        }
        let job = job()
        coordinator.enqueue(job)
        await finish(job)
        #expect(job.stage == .published && uploads == ["https://storage.test/v"])
        #expect(job.publication?.isMorePrivateThanAsked == true)
        #expect(server.calls.prefix(2) == ["POST publications", "POST publications/p1/start"])
        coordinator.dismiss(job)
        #expect(coordinator.jobs.isEmpty)
    }

    @Test("Trying again after a failed upload does not render again")
    func retries() async throws {
        struct Offline: Error {}
        let server = Server()
        server.answers = ["POST publications": [Self.created(publication("awaiting_upload"))], "DELETE publications/p1": ["{}"],
                          "POST publications/p1/start": [#"{"publication":\#(publication("published"))}"#]]
        var renders = 0, attempts = 0
        let coordinator = PublishCoordinator(api: server.api, pollInterval: .milliseconds(5)) { _, _, _ in
            attempts += 1
            if attempts == 1 { throw Offline() }
        }
        let job = job { renders += 1 }
        coordinator.enqueue(job)
        await finish(job)
        guard case .failed = job.stage else { Issue.record("expected a failure, got \(job.stage)"); return }
        coordinator.retry(job)
        await finish(job)
        #expect(job.stage == .published && renders == 1 && attempts == 2)
        #expect(server.calls.contains("DELETE publications/p1"))
    }

    @Test("A refusal from the platform is shown, and cancelling stops before anything is sent")
    func refusalAndCancel() async throws {
        let server = Server()
        server.answers = ["POST publications": [Self.created(publication("awaiting_upload"))], "DELETE publications/p1": ["{}"],
                          "POST publications/p1/start": [#"{"publication":\#(publication("failed", error: #"{"code":"quota","message":"Daily limit reached."}"#))}"#]]
        let refusing = PublishCoordinator(api: server.api, pollInterval: .milliseconds(5)) { _, _, _ in }
        let refused = job()
        refusing.enqueue(refused)
        await finish(refused)
        #expect(refused.stage == .failed("Daily limit reached."))

        server.calls = []
        let slow = PublishCoordinator(api: server.api, pollInterval: .milliseconds(5)) { _, _, _ in try await Task.sleep(for: .seconds(30)) }
        let cancelled = job()
        slow.enqueue(cancelled)
        for _ in 0..<200 where cancelled.publication == nil { try await Task.sleep(for: .milliseconds(10)) }
        slow.cancel(cancelled)
        try await Task.sleep(for: .milliseconds(80))
        #expect(cancelled.stage == .cancelled)
        #expect(server.calls == ["POST publications", "DELETE publications/p1"])
    }

    // MARK: - Reports

    @Test("Reports keep what is usable from a model's answer")
    func reportContent() throws {
        let content = try ReportWriter.content([
            "headline": " Good start ", "summary": "It held.",
            "strengths": [["title": "Hook", "detail": "Strong"], ["title": "No detail"]],
            "suggestions": [["target": "Pacing", "title": "Cut", "detail": "Trim it", "start_seconds": "42", "end_seconds": 46], ["title": "Free", "detail": "x", "start_seconds": -1]],
        ])
        #expect(content.headline == "Good start" && content.strengths.count == 1 && content.problems.isEmpty)
        #expect(content.suggestions[0].timeRange == "0:42–0:46" && content.suggestions[0].target == "pacing")
        #expect(content.suggestions[1].timeRange == nil && content.suggestions[1].target == "other")
        #expect(throws: (any Error).self) { try ReportWriter.content(["summary": "x"]) }
    }

    @Test("Retention drops are matched to what was on screen")
    func retention() async throws {
        let detail = try await SocialAPI.sample.detail("sample-0")
        #expect(ReportWriter.retention(detail).contains("Title card"))
        #expect(VideoOutline.leadingTime("1:02:03 x") == 3_723 && VideoOutline.leadingTime("Shots:") == nil)
        #expect(ReportWriter.history(detail).split(separator: "\n").count <= 14)
    }

    @Test("A refresh rewrites a report only when its numbers moved")
    func updatesReports() async throws {
        let before = AIChoiceMemory.text.last
        defer { AIChoiceMemory.text.last = before }
        AIChoiceMemory.text.last = AIChoice(.claudeCode)
        let report = { (id: String) in
            #"{"scope":"video","publication_id":"\#(id)","content":{"headline":"h","summary":"s","strengths":[],"problems":[],"suggestions":[]},"revision":1,"metrics_through":"2026-12-02T10:00:00.000Z","created_at":"2026-12-02T10:00:00.000Z","updated_at":"2026-12-02T10:00:00.000Z"}"#
        }
        let detail = { (id: String, later: Int) in
            #"{"publication":\#(self.publication("published", id: id, outdated: true)),"metrics":[{"captured_at":"2026-12-02T10:00:00.000Z","views":10},{"captured_at":"2026-12-03T10:00:00.000Z","views":\#(later)}],"retention":[],"traffic":[]}"#
        }
        let server = Server()
        server.answers = ["POST sync": [#"{"synced":3,"failed":0,"needs_reconnect":false}"#],
                          "GET publications": [#"{"publications":[\#(publication("published", id: "moved", outdated: true)),\#(publication("published", id: "still", outdated: true)),\#(publication("published", id: "never", outdated: true))]}"#],
                          "GET report": [#"{"general":null,"videos":[\#(report("moved")),\#(report("still"))]}"#],
                          "GET publications/moved": [detail("moved", 90)], "GET publications/still": [detail("still", 10)],
                          "PUT publications/moved/report": [#"{"report":\#(report("moved"))}"#]]
        let defaults = try #require(UserDefaults(suiteName: "PublishingTests-\(UUID())"))
        let store = AnalyticsStore(api: server.api, defaults: defaults)
        var written: [String] = []
        store.write = { detail, _, _ in
            written.append(detail.publication.id)
            return ReportContent(headline: "h", summary: "s", strengths: [], problems: [], suggestions: [])
        }
        store.refresh()
        for _ in 0..<300 where store.isWorking { try await Task.sleep(for: .milliseconds(10)) }
        #expect(written == ["moved"] && store.error == nil)
        #expect(store.video("moved")?.reportOutdated == false)

        store.updatesReports = false
        store.refresh()
        for _ in 0..<300 where store.isWorking { try await Task.sleep(for: .milliseconds(10)) }
        #expect(written == ["moved"])
    }

    @Test("Showing a video clears filters that would hide it")
    func showsVideo() async {
        let store = AnalyticsStore(api: .sample, defaults: UserDefaults(suiteName: "PublishingTests-\(UUID())")!)
        await store.load()
        store.period = .week; store.language = "zh-Hans"
        #expect(store.visible.isEmpty)
        store.show("sample-1")
        #expect(store.visible.count == 3 && store.selection == .video("sample-1"))
    }

    @Test("A long report becomes several full pages")
    func pdf() throws {
        let row = ReportContent.Finding(title: "A finding", detail: String(repeating: "Something the numbers show. ", count: 14))
        let content = ReportContent(headline: "Headline", summary: "Summary", strengths: Array(repeating: row, count: 12), problems: Array(repeating: row, count: 12), suggestions: [])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("report-\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try ReportPDF.write(content, title: "Harbour", detail: "10 views", date: Date(), to: url)
        let document = try #require(PDFDocument(url: url))
        #expect(document.pageCount >= 2)
        #expect(document.string?.contains("What held it back") == true)
    }

    // MARK: - The AI director

    @Test("The director can read results without a film open")
    func tools() async throws {
        let names = Set(MCPToolRegistry.allDescriptors().map(\.name))
        #expect(MCPAnalyticsHandlers.toolNames.isSubset(of: names) && MCPAnalyticsHandlers.toolNames.isSubset(of: MCPToolRegistry.filmlessTools))
        func text(_ result: [String: Any]) -> String { ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "" }
        let list = text(try await MCPAnalyticsHandlers.handle(name: "analytics_list_videos", arguments: ["limit": 2], api: .sample))
        #expect(list.contains("sample-0") && !list.contains("sample-2"))
        #expect(text(try await MCPAnalyticsHandlers.handle(name: "analytics_get_report", arguments: [:], api: .sample)).contains("General report"))
        #expect(text(try await MCPAnalyticsHandlers.handle(name: "analytics_get_report", arguments: ["video_id": "sample-0"], api: .sample)).contains("Title card"))
        let prompt = AgentPrompts.context(target: .none, toolNames: ["analytics_get_report"], policy: .direct, context: nil)
        #expect(String(describing: prompt).contains("Learning from past videos"))
    }

    // MARK: - Thumbnails

    static func picture(width: Int, height: Int) -> CGImage? {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.setFillColor(CGColor(red: 0.1, green: 0.3, blue: 0.8, alpha: 1))
        context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context?.makeImage()
    }

    @Test("Thumbnails fill 16:9, stay small, and carry a designed title")
    func thumbnail() async throws {
        let spec = PublishFieldSchema.ImageSpec(width: 1280, height: 720, maxBytes: 2_097_152)
        let tall = try #require(Self.picture(width: 540, height: 960))
        let fitted = try #require(ThumbnailImage.fitted(tall, width: spec.width, height: spec.height))
        #expect(fitted.width == 1280 && fitted.height == 720)
        #expect(try ThumbnailImage.jpeg(fitted, maxBytes: spec.maxBytes).count <= spec.maxBytes)

        let code = ThumbnailDesigner.code(in: """
            Here it is:
            ```tsx
            import React from "react";
            import { AbsoluteFill, Img, staticFile } from "remotion";
            export const COMPOSITION_FPS = 30;
            export const COMPOSITION_DURATION_IN_FRAMES = 1;
            export const COMPOSITION_WIDTH = 1280;
            export const COMPOSITION_HEIGHT = 720;
            export const MyComposition: React.FC = () => (
              <AbsoluteFill>
                <Img src={staticFile("background.jpg")} style={{ width: 1280, height: 720 }} />
                <div style={{ position: "absolute", left: 0, top: 0, width: 640, height: 720, backgroundColor: "#ff0000" }} />
              </AbsoluteFill>
            );
            ```
            """)
        #expect(code.hasPrefix("import React"))
        let designed = try await ThumbnailDesigner.render(code, over: fitted, spec: spec)
        #expect(designed.width == 1280 && designed.height == 720)
        let bitmap = NSBitmapImageRep(cgImage: designed)
        let left = try #require(bitmap.colorAt(x: 200, y: 300)?.usingColorSpace(.deviceRGB))
        let right = try #require(bitmap.colorAt(x: 1_000, y: 300)?.usingColorSpace(.deviceRGB))
        #expect(left.redComponent > 0.8 && right.blueComponent > 0.5 && right.redComponent < 0.4)
    }

    @Test("Codex's picture is read from the reply or from the file it saved")
    func codexImage() throws {
        let bytes = Data([1, 2, 3])
        #expect(CodexImageTool.image(in: ["result": bytes.base64EncodedString()]) == bytes)
        #expect(CodexImageTool.image(in: ["result": "data:image/png;base64,\(bytes.base64EncodedString())"]) == bytes)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("codex-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try bytes.write(to: file)
        #expect(CodexImageTool.image(in: ["result": "", "savedPath": file.path]) == bytes)
        #expect(CodexImageTool.image(in: [:]) == nil)
    }
}
