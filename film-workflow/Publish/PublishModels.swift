import Foundation

// What the publishing endpoints send. Keys arrive in snake case and are
// converted by `SocialAPI.decoder`.

nonisolated struct SocialPlatform: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    /// False while the server has no credentials for it.
    let available: Bool
    var accounts: [SocialAccount]

    static func symbol(for id: String) -> String {
        switch id {
        case "youtube": return "play.rectangle.fill"
        default: return "globe"
        }
    }

    static func name(for id: String) -> String {
        switch id {
        case "youtube": return "YouTube"
        default: return id.capitalized
        }
    }
}

nonisolated struct SocialAccount: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let platform: String
    let remoteAccountId: String
    let title: String
    let handle: String?
    let avatarUrl: String?
    let status: String

    var needsReconnect: Bool { status != "active" }
}

nonisolated enum PublicationStatus: String, Codable, Sendable {
    case awaitingUpload = "awaiting_upload"
    case transferring
    case processing
    case published
    case failed
    case removed
    /// A status added to the server after this version shipped.
    case unknown

    init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

nonisolated struct Publication: Codable, Identifiable, Hashable, Sendable {
    struct Failure: Codable, Hashable, Sendable {
        let code: String
        let message: String
        let detail: String?
    }

    let id: String
    let platform: String
    let remoteAccountId: String
    let accountTitle: String
    var status: PublicationStatus
    var progressPercent: Int
    let title: String
    let description: String
    let tags: [String]
    let visibility: String?
    var remoteVisibility: String?
    let language: String?
    let filmId: String?
    let filmTitle: String?
    let sequenceId: String?
    let sequenceName: String?
    let durationSeconds: Double
    let thumbnailUrl: String?
    var remoteId: String?
    var remoteUrl: String?
    var canRetry: Bool
    var error: Failure?
    var warning: String?
    let createdAt: Date
    var publishedAt: Date?
    var lastSyncedAt: Date?
    var metrics: PublicationMetrics?
    var reportUpdatedAt: Date?
    var reportOutdated: Bool

    /// YouTube keeps uploads private until it has reviewed the app that sent
    /// them, whatever was asked for. Worth saying, because the numbers will
    /// otherwise stay at zero for no visible reason.
    var isMorePrivateThanAsked: Bool {
        guard let visibility, let remoteVisibility else { return false }
        return visibility != "private" && remoteVisibility == "private"
    }
}

nonisolated struct PublicationMetrics: Codable, Hashable, Sendable {
    let capturedAt: Date
    var views: Int?
    var likes: Int?
    var comments: Int?
    var shares: Int?
    var subscribersGained: Int?
    var watchMinutes: Double?
    var averageViewSeconds: Double?
    var averageViewPercent: Double?
}

nonisolated struct RetentionPoint: Codable, Hashable, Sendable {
    /// Position in the video, 0 to 1.
    let ratio: Double
    /// Share of viewers watching there; above 1 when people replay it.
    let watching: Double
}

nonisolated struct TrafficSource: Codable, Hashable, Sendable {
    let source: String
    let views: Int

    var displayName: String {
        switch source {
        case "YT_SEARCH": return String(localized: "YouTube search")
        case "SUBSCRIBER": return String(localized: "Home and subscriptions")
        case "RELATED_VIDEO": return String(localized: "Suggested videos")
        case "SHORTS": return String(localized: "Shorts feed")
        case "EXT_URL": return String(localized: "Other websites")
        case "YT_CHANNEL": return String(localized: "Channel page")
        case "PLAYLIST": return String(localized: "Playlists")
        case "NOTIFICATION": return String(localized: "Notifications")
        case "NO_LINK_OTHER", "NO_LINK_EMBEDDED": return String(localized: "Direct or unknown")
        default: return source.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

nonisolated struct PublicationDetail: Codable, Sendable {
    var publication: Publication
    var metrics: [PublicationMetrics]
    var retention: [RetentionPoint]
    var traffic: [TrafficSource]
    var outline: String?
    var report: PerformanceReport?
}

// MARK: - Reports

nonisolated struct ReportContent: Codable, Hashable, Sendable {
    struct Finding: Codable, Hashable, Sendable {
        var title: String
        var detail: String
        var metric: String?
    }

    struct Suggestion: Codable, Hashable, Sendable {
        var target: String
        var title: String
        var detail: String
        var startSeconds: Double?
        var endSeconds: Double?

        var symbol: String {
            switch target {
            case "hook": return "bolt"
            case "pacing", "length": return "timer"
            case "structure": return "rectangle.split.3x1"
            case "visuals": return "photo"
            case "audio": return "waveform"
            case "captions": return "captions.bubble"
            case "title", "description": return "text.cursor"
            case "thumbnail": return "photo.badge.checkmark"
            default: return "lightbulb"
            }
        }

        var timeRange: String? {
            guard let startSeconds else { return nil }
            let start = Self.clock(startSeconds)
            guard let endSeconds, endSeconds > startSeconds else { return start }
            return "\(start)–\(Self.clock(endSeconds))"
        }

        static func clock(_ seconds: Double) -> String {
            let whole = Int(max(0, seconds).rounded(.down))
            return whole >= 3600
                ? String(format: "%d:%02d:%02d", whole / 3600, whole % 3600 / 60, whole % 60)
                : String(format: "%d:%02d", whole / 60, whole % 60)
        }
    }

    var headline: String
    var summary: String
    var strengths: [Finding]
    var problems: [Finding]
    var suggestions: [Suggestion]
}

nonisolated struct PerformanceReport: Codable, Hashable, Sendable {
    let scope: String
    let publicationId: String?
    var content: ReportContent
    let revision: Int
    let model: String?
    let metricsThrough: Date?
    let createdAt: Date
    let updatedAt: Date
}

// MARK: - The details form

/// One answer in the publish form.
nonisolated enum PublishValue: Codable, Hashable, Sendable {
    case text(String)
    case flag(Bool)
    case list([String])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let flag = try? container.decode(Bool.self) { self = .flag(flag) }
        else if let list = try? container.decode([String].self) { self = .list(list) }
        else { self = .text(try container.decode(String.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text): try container.encode(text)
        case .flag(let flag): try container.encode(flag)
        case .list(let list): try container.encode(list)
        }
    }

    var text: String {
        switch self {
        case .text(let text): return text
        case .flag(let flag): return flag ? "true" : "false"
        case .list(let list): return list.joined(separator: ", ")
        }
    }
}

/// One field of the form the server describes with JSON Schema. The `x-`
/// keywords are its own additions; see `website/lib/social/form-schema.ts`.
nonisolated struct PublishFieldSchema: Codable, Hashable, Sendable {
    struct Option: Codable, Hashable, Sendable {
        let value: String
        let title: String
        private enum CodingKeys: String, CodingKey { case value = "const", title }
    }

    struct ImageSpec: Codable, Hashable, Sendable {
        let width: Int
        let height: Int
        let maxBytes: Int
        private enum CodingKeys: String, CodingKey { case width, height, maxBytes = "max-bytes" }
    }

    let type: String
    let title: String
    let description: String?
    let defaultValue: PublishValue?
    let minLength: Int?
    let maxLength: Int?
    let options: [Option]?
    let widget: String?
    let generate: String?
    let instructions: String?
    let maxTotalLength: Int?
    let image: ImageSpec?
    let maxBytes: Int?
    let pattern: String?
    let patternMessage: String?

    private enum CodingKeys: String, CodingKey {
        case pattern
        case patternMessage = "x-pattern-message"
        case maxBytes = "x-max-bytes"
        case type, title, description, minLength, maxLength
        case defaultValue = "default"
        case options = "oneOf"
        case widget = "x-widget"
        case generate = "x-generate"
        case instructions = "x-instructions"
        case maxTotalLength = "x-max-total-length"
        case image = "x-image"
    }

    init(type: String, title: String, description: String? = nil, defaultValue: PublishValue? = nil, minLength: Int? = nil,
         maxLength: Int? = nil, options: [Option]? = nil, widget: String? = nil, generate: String? = nil,
         instructions: String? = nil, maxTotalLength: Int? = nil, image: ImageSpec? = nil,
         maxBytes: Int? = nil, pattern: String? = nil, patternMessage: String? = nil) {
        self.type = type; self.title = title; self.description = description; self.defaultValue = defaultValue
        self.minLength = minLength; self.maxLength = maxLength; self.options = options; self.widget = widget
        self.generate = generate; self.instructions = instructions; self.maxTotalLength = maxTotalLength; self.image = image
        self.maxBytes = maxBytes; self.pattern = pattern; self.patternMessage = patternMessage
    }

    /// The control to draw. A widget this version does not know falls back to
    /// the one its JSON type implies, so a new field is still usable.
    enum Control { case text, multiline, tags, select, toggle, image }
    var control: Control {
        switch widget {
        case "image": return .image
        case "multiline": return .multiline
        case "tags": return .tags
        case "toggle": return .toggle
        case "select" where options?.isEmpty == false: return .select
        default: break
        }
        if options?.isEmpty == false { return .select }
        switch type {
        case "boolean": return .toggle
        case "array": return .tags
        default: return .text
        }
    }

    /// The answer in this field's own type, or nil when it cannot be one.
    func coerced(_ value: Any) -> PublishValue? {
        switch control {
        case .toggle:
            if let flag = value as? Bool { return .flag(flag) }
            return nil
        case .tags:
            let words = (value as? [String]) ?? (value as? String)?.split(whereSeparator: { ",\n".contains($0) }).map(String.init) ?? []
            let cleaned = words.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# \n\t")) }.filter { !$0.isEmpty }
            return cleaned.isEmpty ? nil : .list(cleaned)
        case .select:
            let raw = (value as? String) ?? (value as? NSNumber)?.stringValue ?? ""
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // Models sometimes answer with the label instead of the id.
            return options?.first { $0.value == trimmed || $0.title.caseInsensitiveCompare(trimmed) == .orderedSame }.map { .text($0.value) }
        case .text, .multiline:
            guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return .text(text)
        case .image:
            return nil
        }
    }

    /// Why this answer would be refused, before the server is asked.
    func problem(with value: PublishValue?, required: Bool) -> String? {
        let isEmpty: Bool
        switch value {
        case nil: isEmpty = true
        case .text(let text): isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .list(let list): isEmpty = list.isEmpty
        case .flag: isEmpty = false
        }
        if isEmpty { return required ? String(localized: "This field is required.") : nil }
        if case .text(let text) = value {
            // The server counts the way JavaScript does.
            if let maxLength, text.utf16.count > maxLength {
                return String(localized: "\(text.utf16.count) of \(maxLength) characters. Shorten it to publish.")
            }
            if let maxBytes, text.utf8.count > maxBytes {
                return String(localized: "This is too long by about \((text.utf8.count - maxBytes) * text.count / text.utf8.count + 1) characters.")
            }
            if let pattern, text.range(of: pattern, options: .regularExpression) == nil {
                return patternMessage ?? String(localized: "This text has characters that aren’t accepted here.")
            }
        }
        if case .list(let list) = value, let maxTotalLength, Self.tagLength(list) > maxTotalLength {
            return String(localized: "Tags add up to \(Self.tagLength(list)) of \(maxTotalLength) characters. Remove a few to publish.")
        }
        return nil
    }

    /// Commas between tags count, and so do the quotes around any with a space.
    static func tagLength(_ tags: [String]) -> Int {
        tags.reduce(max(0, tags.count - 1)) { $0 + $1.count + ($1.contains(" ") ? 2 : 0) }
    }
}

nonisolated struct PublishFormSchema: Codable, Hashable, Sendable {
    let title: String
    let required: [String]
    let properties: [String: PublishFieldSchema]
    let order: [String]?

    private enum CodingKeys: String, CodingKey { case title, required, properties, order = "x-order" }

    init(title: String, required: [String], properties: [String: PublishFieldSchema], order: [String]?) {
        self.title = title; self.required = required; self.properties = properties; self.order = order
    }

    /// Every field once, in the server's order; one it forgot to order goes last.
    var fields: [(id: String, schema: PublishFieldSchema)] {
        let listed = (order ?? []).filter { properties[$0] != nil }
        return (listed + properties.keys.filter { !listed.contains($0) }.sorted()).compactMap { id in
            properties[id].map { (id, $0) }
        }
    }

    var defaults: [String: PublishValue] { properties.compactMapValues(\.defaultValue) }

    func problems(in values: [String: PublishValue]) -> [String: String] {
        properties.reduce(into: [:]) { result, field in
            guard field.value.control != .image else { return }
            result[field.key] = field.value.problem(with: values[field.key], required: required.contains(field.key))
        }
    }
}
