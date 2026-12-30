#if DEBUG
import Foundation

nonisolated extension SocialAPI {
    /// A signed-in channel with a few published videos, for looking at the
    /// publishing screens without an account. Nothing leaves this Mac.
    static let sample = SocialAPI { method, path, body in
        try await Sample.shared.answer(method, path, body)
    }

    @MainActor
    private final class Sample {
        static let shared = Sample()
        private let hour = 3_600.0
        private lazy var start = Date().addingTimeInterval(-6 * 86_400)
        private var reports: [String: [String: Any]] = [:]

        private func stamp(_ date: Date) -> String { date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted)) }

        private static let report: [String: Any] = [
            "headline": "The opening holds people, but the middle loses a third of them.",
            "summary": "Most viewers stay through the first fifteen seconds, which is better than your other videos. The long title card at 0:42 is where they leave.",
            "strengths": [["title": "A clear first shot", "detail": "78% were still watching at 0:15, compared with 61% on your last video."],
                          ["title": "A specific title", "detail": "Search brought 41% of views, the most of any video so far."]],
            "problems": [["title": "A slow title card", "detail": "12% left during the four seconds of static text at 0:42."]],
            "suggestions": [["target": "pacing", "title": "Cut the title card to one second", "detail": "Lay the text over the next shot instead.", "start_seconds": 42, "end_seconds": 46],
                            ["target": "thumbnail", "title": "Show the finished result", "detail": "Your two best videos both do."]],
        ]

        private func video(_ index: Int) -> [String: Any] {
            let titles = ["How we filmed the harbour at dawn", "Three lenses, one street", "A day in the ceramics studio"]
            let published = start.addingTimeInterval(Double(-index) * 9 * 86_400)
            return ["id": "sample-\(index)", "platform": "youtube", "remote_account_id": "UC", "account_title": "Harbour Films", "status": "published",
                    "progress_percent": 100, "title": titles[index], "description": "A short film.", "tags": ["film", "harbour"], "visibility": "public",
                    "remote_visibility": index == 1 ? "private" : "public", "language": index == 2 ? "zh-Hans" : "en", "duration_seconds": 96,
                    "remote_url": "https://www.youtube.com/watch?v=sample", "can_retry": false, "created_at": stamp(published), "published_at": stamp(published),
                    "last_synced_at": stamp(Date()), "metrics": metric(144, scale: 1 / Double(index + 1), from: published), "report_outdated": index == 0,
                    "report_updated_at": stamp(published)]
        }

        private func metric(_ hours: Double, scale: Double, from: Date) -> [String: Any] {
            let views = 1_840 * scale * (1 - exp(-hours / 40))
            return ["captured_at": stamp(from.addingTimeInterval(hours * hour)), "views": Int(views), "likes": Int(views * 0.062), "comments": Int(views * 0.011),
                    "watch_minutes": (views * 0.9).rounded(), "average_view_percent": 57.4]
        }

        private func saved(_ key: String) -> [String: Any] {
            var row: [String: Any] = ["scope": key == "general" ? "general" : "video", "content": Self.report, "revision": 1, "model": "Sample",
                                      "metrics_through": stamp(start), "created_at": stamp(start), "updated_at": stamp(start)]
            if key != "general" { row["publication_id"] = key }
            return row.merging(reports[key] ?? [:]) { $1 }
        }

        func answer(_ method: String, _ path: String, _ body: Data?) async throws -> Data {
            let parts = path.split(separator: "/").map(String.init)
            let result: [String: Any]
            switch (method, parts.first ?? "") {
            case (_, "platforms"):
                result = ["platforms": [["id": "youtube", "name": "YouTube", "available": true, "accounts": [
                    ["id": "a1", "platform": "youtube", "remote_account_id": "UC", "title": "Harbour Films", "handle": "@harbourfilms", "status": "active"],
                    ["id": "a2", "platform": "youtube", "remote_account_id": "UD", "title": "Harbour Shorts", "handle": "@harbourshorts", "status": "expired"],
                ]]]]
            case (_, "publish-form"): return Data(Self.form.utf8)
            case ("PUT", _):
                let key = parts.count > 1 ? parts[1] : "general"
                var update = (try body.map { try JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
                update["updated_at"] = stamp(Date()); update["revision"] = 2
                reports[key] = update
                result = ["report": saved(key)]
            case (_, "report"): result = ["general": saved("general"), "videos": [saved("sample-0")]]
            case (_, "sync"): result = ["synced": 3, "failed": 0, "needs_reconnect": false]
            case ("GET", "publications") where parts.count == 1: result = ["publications": (0..<3).map(video)]
            case ("GET", "publications"):
                let index = min(2, Int(parts[1].suffix(1)) ?? 0)
                let published = start.addingTimeInterval(Double(-index) * 9 * 86_400)
                var detail: [String: Any] = [
                    "publication": video(index), "metrics": stride(from: 0.0, through: 144, by: 6).map { metric($0, scale: 1 / Double(index + 1), from: published) },
                    "retention": (0...50).map { step -> [String: Any] in
                        let ratio = Double(step) / 50
                        return ["ratio": ratio, "watching": max(0.2, 1 - ratio * 0.45 - (ratio > 0.44 ? 0.12 : 0))]
                    },
                    "traffic": [["source": "YT_SEARCH", "views": 754], ["source": "RELATED_VIDEO", "views": 520], ["source": "SUBSCRIBER", "views": 390], ["source": "EXT_URL", "views": 176]],
                    "outline": "Shots:\n0:00–0:08 Harbour at dawn (video)\n0:08–0:42 Boats leaving (video)\n0:42–0:46 Title card (remotion)\n0:46–1:36 The market (video)",
                ]
                if index == 0 { detail["report"] = saved("sample-0") }
                result = detail
            default: throw BackendError.badRequest("Sample data only: this action needs a real account.")
            }
            return try JSONSerialization.data(withJSONObject: result)
        }

        private static let form = """
            {"platform":"youtube","schema":{"title":"YouTube","type":"object","required":["title","visibility","category","made_for_kids"],
            "x-order":["thumbnail","title","description","tags","visibility","category","made_for_kids"],"properties":{
            "thumbnail":{"type":"string","title":"Thumbnail","x-widget":"image","x-generate":"image","x-image":{"width":1280,"height":720,"max-bytes":2097152}},
            "title":{"type":"string","title":"Title","minLength":1,"maxLength":100,"pattern":"^[^<>]*$","x-pattern-message":"Remove < and >.","x-widget":"text","x-generate":"text","x-instructions":"A title."},
            "description":{"type":"string","title":"Description","maxLength":5000,"x-max-bytes":5000,"x-widget":"multiline","x-generate":"text","x-instructions":"A description."},
            "tags":{"type":"array","title":"Tags","x-max-total-length":500,"x-widget":"tags","x-generate":"text","x-instructions":"Tags."},
            "visibility":{"type":"string","title":"Visibility","default":"public","oneOf":[{"const":"public","title":"Public"},{"const":"unlisted","title":"Unlisted"},{"const":"private","title":"Private"}],"x-widget":"select"},
            "category":{"type":"string","title":"Category","default":"22","oneOf":[{"const":"22","title":"People & Blogs"},{"const":"1","title":"Film & Animation"}],"x-widget":"select","x-generate":"text","x-instructions":"Choose."},
            "made_for_kids":{"type":"boolean","title":"Made for kids","description":"Required by YouTube.","default":false,"x-widget":"toggle"}}}}
            """
    }
}
#endif
