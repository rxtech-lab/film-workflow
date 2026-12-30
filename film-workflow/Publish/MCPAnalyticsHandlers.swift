import Foundation

/// What earlier videos taught, for the AI director. Read only: publishing and
/// writing reports stay with the person.
@MainActor
enum MCPAnalyticsHandlers {
    static let descriptors: [MCPToolDescriptor] = [
        MCPToolDescriptor(
            name: "analytics_list_videos",
            description: "List the user's published videos with their latest views, likes and other numbers, newest first, and whether each has a performance report. Use it to find which past videos did well.",
            inputSchema: ["type": "object", "properties": [
                "sequence_id": ["type": "string", "description": "Only videos published from this sequence."] as [String: Any],
                "limit": ["type": "integer", "minimum": 1, "maximum": 100, "description": "Defaults to 20."] as [String: Any],
            ] as [String: Any], "additionalProperties": false]
        ),
        MCPToolDescriptor(
            name: "analytics_get_report",
            description: "Read what past results teach. Without video_id: the general report across all videos. With video_id (from analytics_list_videos): that video's report, numbers over time, audience retention with what was on screen at each drop, and an outline of its content. Read this before changing an edit for better performance.",
            inputSchema: ["type": "object", "properties": [
                "video_id": ["type": "string", "description": "A video from analytics_list_videos. Omit for the general report."] as [String: Any],
            ] as [String: Any], "additionalProperties": false]
        ),
    ]

    static let toolNames = Set(descriptors.map(\.name))
    static func canHandle(_ name: String) -> Bool { toolNames.contains(name) }

    static func handle(name: String, arguments: [String: Any], api: SocialAPI = .shared) async throws -> [String: Any] {
        switch name {
        case "analytics_list_videos":
            let sequence = (arguments["sequence_id"] as? String)?.lowercased()
            let limit = min(100, max(1, arguments["limit"] as? Int ?? 20))
            let videos = try await api.publications().filter { $0.status == .published && (sequence == nil || $0.sequenceId?.lowercased() == sequence) }
            let rows: [[String: Any]] = videos.prefix(limit).map { video in
                var row: [String: Any] = ["video_id": video.id, "title": video.title, "platform": video.platform, "channel": video.accountTitle,
                                          "duration_seconds": video.durationSeconds, "numbers": video.metrics.map(PastPerformance.numbers) ?? "no numbers yet",
                                          "has_report": video.reportUpdatedAt != nil]
                row["published_at"] = video.publishedAt?.formatted(.iso8601)
                row["sequence_id"] = video.sequenceId
                row["film"] = video.filmTitle
                row["language"] = video.language
                return row
            }
            return MCPToolRegistry.jsonResult(["videos": rows, "total": videos.count] as [String: Any])
        case "analytics_get_report":
            guard let id = arguments["video_id"] as? String, !id.isEmpty else {
                let text = try await PastPerformance.load(api)
                return MCPToolRegistry.jsonResult(["report": text.isEmpty ? "Nothing has been published with numbers yet." : text])
            }
            let detail = try await api.detail(id)
            var result: [String: Any] = ["title": detail.publication.title, "numbers_over_time": ReportWriter.history(detail)]
            result["report"] = detail.report.map { PastPerformance.describe($0.content) } ?? "No report has been written for this video yet. Work from the numbers."
            if !detail.retention.isEmpty { result["retention"] = ReportWriter.retention(detail) }
            result["outline"] = detail.outline.map { String($0.prefix(8_000)) }
            return MCPToolRegistry.jsonResult(result)
        default:
            throw MCPToolError.invalidArguments("unrecognized: \(name)")
        }
    }
}
