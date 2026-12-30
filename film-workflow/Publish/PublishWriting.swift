import Foundation

/// What the models are told about the video being published.
struct PublishContext {
    var outline: String
    var languageName: String?
    var values: [String: PublishValue] = [:]
    /// How earlier videos did; see `PastPerformance`.
    var past: String = ""

    /// Short enough for a prompt whose real subject is a picture.
    var brief: String {
        var parts: [String] = []
        if case .text(let title)? = values["title"], !title.isEmpty { parts.append("Video title: \(title)") }
        if let languageName { parts.append("Language of the video: \(languageName)") }
        parts.append("What happens in the video:\n" + String(outline.prefix(6_000)))
        if !past.isEmpty { parts.append("How this channel’s earlier videos did:\n" + String(past.prefix(3_000))) }
        return parts.joined(separator: "\n\n")
    }
}

/// Fills in form fields.
enum PublishAutofill {
    static func fill(_ ids: [String], schema: PublishFormSchema, context: PublishContext, wish: String = "",
                     choice: AIChoice) async throws -> [String: PublishValue] {
        let fields = ids.compactMap { id in schema.properties[id].map { (id, $0) } }
        guard !fields.isEmpty else { return [:] }
        let rules = fields.map { id, field in
            var line = "- \"\(id)\" (\(field.title)): \(field.instructions ?? "")"
            if let limit = field.maxLength { line += " At most \(limit) characters." }
            if let options = field.options { line += " Allowed values: " + options.map { "\($0.value) = \($0.title)" }.joined(separator: ", ") + "." }
            return line
        }.joined(separator: "\n")
        let shape = "{" + fields.map { id, field in "\"\(id)\": " + (field.control == .tags ? "[\"…\"]" : "\"…\"") }.joined(separator: ", ") + "}"
        let known = context.values.filter { !ids.contains($0.key) && !$0.value.text.isEmpty }.sorted { $0.key < $1.key }
            .map { "\($0.key): \($0.value.text)" }.joined(separator: "\n")
        let current = ids.compactMap { id in context.values[id].flatMap { $0.text.isEmpty ? nil : "\(id): \($0.text)" } }.joined(separator: "\n")

        var prompt = context.brief
        if !known.isEmpty { prompt += "\n\nAlready decided:\n\(known)" }
        if !current.isEmpty { prompt += "\n\nCurrent text, to improve on:\n\(current)" }
        if !wish.isEmpty { prompt += "\n\nThe creator asks: \(wish)" }
        let object = try await PublishAI.object(choice, instructions: """
            You write the details a video is published with on \(schema.title). Describe only what the outline shows; never \
            invent facts, links, names or results. Write in the language of the video. Where earlier videos show what works \
            on this channel, apply it.

            Fields:
            \(rules)
            """, prompt: prompt, shape: shape)
        let result = fields.reduce(into: [String: PublishValue]()) { result, field in
            result[field.0] = object[field.0].flatMap(field.1.coerced)
        }
        guard !result.isEmpty else { throw PublishAI.Failure.unreadable }
        return result
    }
}

/// Earlier videos and reports as text, for prompts and for the AI director.
enum PastPerformance {
    static func text(publications: [Publication], reports: SocialAPI.Reports, limit: Int = 12_000) -> String {
        let shown = publications.filter { $0.metrics != nil }.prefix(15)
        guard !shown.isEmpty || reports.general != nil else { return "" }
        var parts: [String] = []
        if let general = reports.general { parts.append("General report across videos:\n" + describe(general.content)) }
        if !shown.isEmpty { parts.append("Published videos, newest first:\n" + shown.map(line).joined(separator: "\n")) }
        let byVideo = Dictionary(reports.videos.compactMap { report in report.publicationId.map { ($0, report) } }, uniquingKeysWith: { $1 })
        for video in shown.prefix(5) {
            guard let report = byVideo[video.id] else { continue }
            parts.append("Report for “\(video.title)”:\n" + describe(report.content))
        }
        return String(parts.joined(separator: "\n\n").prefix(limit))
    }

    nonisolated static func line(_ video: Publication) -> String {
        "- “\(video.title)” (\(ReportContent.Suggestion.clock(video.durationSeconds)), published \(video.publishedAt?.formatted(.iso8601.year().month().day()) ?? "?")): "
            + (video.metrics.map(numbers) ?? "no numbers yet")
    }

    nonisolated static func numbers(_ metrics: PublicationMetrics) -> String {
        var parts: [String] = []
        if let value = metrics.views { parts.append("\(value) views") }
        if let value = metrics.likes { parts.append("\(value) likes") }
        if let value = metrics.comments { parts.append("\(value) comments") }
        if let value = metrics.shares { parts.append("\(value) shares") }
        if let value = metrics.subscribersGained { parts.append("\(value) subscribers gained") }
        if let value = metrics.watchMinutes { parts.append("\(Int(value)) minutes watched") }
        if let value = metrics.averageViewPercent { parts.append("\(value.formatted(.number.precision(.fractionLength(0...1))))% watched on average") }
        return parts.isEmpty ? "no numbers yet" : parts.joined(separator: ", ")
    }

    nonisolated static func describe(_ report: ReportContent) -> String {
        var lines = [report.headline, report.summary]
        lines += report.strengths.map { "Worked: \($0.title). \($0.detail)" }
        lines += report.problems.map { "Held back: \($0.title). \($0.detail)" }
        lines += report.suggestions.map { "Suggestion (\($0.target)\($0.timeRange.map { ", \($0)" } ?? "")): \($0.title). \($0.detail)" }
        return lines.joined(separator: "\n")
    }

    static func load(_ api: SocialAPI = .shared) async throws -> String {
        async let publications = api.publications()
        async let reports = api.reports()
        return text(publications: try await publications, reports: try await reports)
    }
}

/// Reviews before publishing, and reports after.
enum ReportWriter {
    private static let shape = """
        {"headline": "one sentence", "summary": "two to four sentences",
         "strengths": [{"title": "…", "detail": "…", "metric": "views|likes|comments|shares|subscribers|watch_time|retention or omit"}],
         "problems": [{"title": "…", "detail": "…", "metric": "…"}],
         "suggestions": [{"target": "hook|pacing|structure|visuals|audio|captions|title|thumbnail|description|length|topic", "title": "what to do", "detail": "how, and why", "start_seconds": 0, "end_seconds": 5}]}
        """

    private static let honesty = """
        Use only the numbers you are given and never invent one. A few views prove little: when the numbers are small, say \
        so plainly and keep conclusions tentative. Say what may explain a result rather than claiming to know the cause. \
        Suggestions must be things the creator can do in the edit or in the title, thumbnail and description. Give \
        start_seconds and end_seconds only when a suggestion is about a specific moment. Two to five items per list; leave \
        a list empty rather than padding it.
        """

    /// Looks at a cut that has not been published yet.
    static func review(_ context: PublishContext, images: [URL], choice: AIChoice) async throws -> ReportContent {
        var prompt = "The video:\n" + String(context.outline.prefix(16_000))
        let details = context.values.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value.text)" }.joined(separator: "\n")
        if !details.isEmpty { prompt += "\n\nHow it will be published:\n\(details)" }
        prompt += context.past.isEmpty
            ? "\n\nThere are no earlier results from this channel yet. Judge the video on its own."
            : "\n\nHow this channel’s earlier videos did:\n\(context.past)"
        if !images.isEmpty { prompt += "\n\nThe attached pictures are frames spread evenly through the video, in order." }
        return try content(await PublishAI.object(choice, instructions: """
            You review a video just before it is published and say what would most improve its performance. Pay most \
            attention to the first fifteen seconds, dead time, whether the title and thumbnail keep their promise, and \
            lessons from the channel’s earlier videos. Name the earlier video when you rely on one. \(honesty)
            Write in \(responseLanguage).
            """, prompt: prompt, shape: shape, images: images))
    }

    /// Reports on one published video. An existing report is updated, not started over.
    static func video(_ detail: PublicationDetail, others: [Publication], choice: AIChoice) async throws -> ReportContent {
        let video = detail.publication
        var prompt = """
            Title: \(video.title)
            Description: \(String(video.description.prefix(600)))
            Tags: \(video.tags.joined(separator: ", "))
            Length: \(ReportContent.Suggestion.clock(video.durationSeconds))
            Visibility: \(video.remoteVisibility ?? video.visibility ?? "unknown")

            Numbers over time:
            \(history(detail))
            """
        if !detail.retention.isEmpty { prompt += "\n\nRetention:\n" + retention(detail) }
        if !detail.traffic.isEmpty {
            prompt += "\n\nWhere views came from:\n" + detail.traffic.prefix(8).map { "\($0.displayName): \($0.views)" }.joined(separator: "\n")
        }
        if let outline = detail.outline { prompt += "\n\nWhat happens in the video:\n" + String(outline.prefix(12_000)) }
        let compared = others.filter { $0.id != video.id && $0.metrics != nil }.prefix(10)
        if !compared.isEmpty { prompt += "\n\nOther videos on this channel:\n" + compared.map(PastPerformance.line).joined(separator: "\n") }
        if let report = detail.report {
            prompt += "\n\nThe report so far. Update it for the new numbers: keep what still holds, correct what does not, and say what changed.\n"
                + PastPerformance.describe(report.content)
        }
        return try content(await PublishAI.object(choice, instructions: """
            You write a short performance report on a published video for the person who edited it: what worked, what held \
            it back and what to change next time. \(honesty)
            Write in \(responseLanguage).
            """, prompt: prompt, shape: shape))
    }

    /// Reports on everything published so far.
    static func general(publications: [Publication], reports: SocialAPI.Reports, choice: AIChoice) async throws -> ReportContent {
        let measured = publications.filter { $0.metrics != nil }.prefix(40)
        var prompt = "Published videos, newest first:\n" + measured.map(PastPerformance.line).joined(separator: "\n")
        let titles = Dictionary(publications.map { ($0.id, $0.title) }, uniquingKeysWith: { $1 })
        let written = reports.videos.prefix(15).map { "“\($0.publicationId.flatMap { titles[$0] } ?? "?")”:\n" + PastPerformance.describe($0.content) }
        if !written.isEmpty { prompt += "\n\nReports on single videos:\n" + String(written.joined(separator: "\n\n").prefix(20_000)) }
        if let general = reports.general { prompt += "\n\nThe general report so far, to update:\n" + PastPerformance.describe(general.content) }
        return try content(await PublishAI.object(choice, instructions: """
            You write a report across all of a channel’s published videos: the patterns that repeat, what the better ones \
            share, and what to do in the next video. A pattern needs at least two videos; name them. \(honesty)
            Write in \(responseLanguage).
            """, prompt: prompt, shape: shape))
    }

    private static var responseLanguage: String {
        Locale(identifier: "en").localizedString(forIdentifier: Bundle.main.preferredLocalizations.first ?? "en") ?? "English"
    }

    /// At most a dozen readings: the shape of the curve matters, not every hour of it.
    static func history(_ detail: PublicationDetail) -> String {
        let all = detail.metrics
        guard !all.isEmpty else { return "none yet" }
        let step = max(1, Int((Double(all.count) / 12).rounded(.up)))
        var picked = stride(from: 0, to: all.count, by: step).map { all[$0] }
        if picked.last != all.last { picked.append(all[all.count - 1]) }
        let start = detail.publication.publishedAt ?? all[0].capturedAt
        return picked.map { "\(Int($0.capturedAt.timeIntervalSince(start) / 3600)) h after publishing: \(PastPerformance.numbers($0))" }.joined(separator: "\n")
    }

    /// The curve in tenths, and its steepest drops with what was on screen then.
    static func retention(_ detail: PublicationDetail) -> String {
        let points = detail.retention.sorted { $0.ratio < $1.ratio }
        let length = detail.publication.durationSeconds
        let clock = ReportContent.Suggestion.clock
        let percent = { (value: Double) in "\(Int((value * 100).rounded()))%" }
        let step = max(1, points.count / 10)
        var lines = [stride(from: 0, to: points.count, by: step).map { "\(clock(points[$0].ratio * length)) \(percent(points[$0].watching))" }.joined(separator: ", ")]
        let drops = zip(points, points.dropFirst()).map { (at: $1.ratio * length, by: $0.watching - $1.watching) }
            .filter { $0.by >= 0.03 }.sorted { $0.by > $1.by }.prefix(4)
        for drop in drops {
            var line = "Lost \(percent(drop.by)) of viewers at \(clock(drop.at))"
            if let scene = detail.outline.flatMap({ VideoOutline.excerpt($0, around: drop.at) }) { line += ", during: \(scene)" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    /// Keeps what is usable and within the limits the server enforces.
    static func content(_ object: [String: Any]) throws -> ReportContent {
        func text(_ value: Any?, _ limit: Int) -> String? {
            guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return String(text.prefix(limit))
        }
        func seconds(_ value: Any?) -> Double? {
            guard let number = (value as? NSNumber)?.doubleValue ?? Double(value as? String ?? ""), number.isFinite, number >= 0 else { return nil }
            return number
        }
        func rows(_ key: String) -> [[String: Any]] { Array(((object[key] as? [[String: Any]]) ?? []).prefix(12)) }
        func findings(_ key: String) -> [ReportContent.Finding] {
            rows(key).compactMap { row in
                guard let title = text(row["title"], 180), let detail = text(row["detail"], 1_100) else { return nil }
                return .init(title: title, detail: detail, metric: text(row["metric"], 50))
            }
        }
        guard let headline = text(object["headline"], 280), let summary = text(object["summary"], 3_800) else { throw PublishAI.Failure.unreadable }
        return ReportContent(headline: headline, summary: summary, strengths: findings("strengths"), problems: findings("problems"),
                             suggestions: rows("suggestions").compactMap { row in
            guard let title = text(row["title"], 180), let detail = text(row["detail"], 1_100) else { return nil }
            return .init(target: text(row["target"], 40)?.lowercased() ?? "other", title: title, detail: detail,
                         startSeconds: seconds(row["start_seconds"]), endSeconds: seconds(row["end_seconds"]))
        })
    }
}
