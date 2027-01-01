import CoreImage
import Foundation
import Observation

/// One thing the audience can answer. Votes, ratings and short messages are
/// counted by the server; the page that asks for them can look like anything.
nonisolated struct LiveAppField: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable { case choice, rating, text }
    struct Option: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var label: String
    }

    var id: String
    var kind: Kind
    var label: String
    var options: [Option] = []
}

/// Only the schema belongs to the show. The server keeps the viewers' entries.
nonisolated struct LiveAppTable: Codable, Equatable, Sendable {
    struct Column: Codable, Equatable, Identifiable, Sendable {
        enum Kind: String, Codable, Sendable { case number, boolean, choice, text }
        let id: String
        let label: String
        let kind: Kind
        var options: [String]?
    }
    let name: String
    let columns: [Column]
    var rankBy: String?

    var isValid: Bool {
        func valid(_ label: String, _ limit: Int) -> Bool {
            !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && label.utf16.count <= limit
        }
        guard valid(name, 60), (1...12).contains(columns.count), Set(columns.map(\.id)).count == columns.count else { return false }
        if let rankBy, !columns.contains(where: { $0.id == rankBy && $0.kind == .number }) { return false }
        return columns.allSatisfy { column in
            guard column.id.range(of: #"^[a-z][a-z0-9_]{0,31}$"#, options: .regularExpression) != nil,
                  !["constructor", "prototype"].contains(column.id), valid(column.label, 60) else { return false }
            let options = column.options ?? []
            if column.kind != .choice { return options.isEmpty }
            return (2...12).contains(options.count) && options.allSatisfy {
                valid($0, 48) && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines)
            } && Set(options).count == options.count
        }
    }
}

/// Cells use the same primitive JSON values in the generated page and in a graphic.
nonisolated struct LiveAppRows: Codable, Equatable, Sendable {
    enum Cell: Codable, Equatable, Sendable {
        case text(String), number(Double), boolean(Bool)

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let flag = try? value.decode(Bool.self) { self = .boolean(flag) }
            else if let number = try? value.decode(Double.self) { self = .number(number) }
            else { self = .text(try value.decode(String.self)) }
        }

        func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case .text(let text): try value.encode(text)
            case .number(let number): try value.encode(number)
            case .boolean(let flag): try value.encode(flag)
            }
        }
    }
    let total: Int
    let rows: [[String: Cell]]
}

/// What the director or the operator asks the server to host.
nonisolated struct LiveAppDraft: Codable, Equatable, Sendable {
    static let maximumPage = 100_000
    static let maximumOptions = 12
    var title: String
    var fields: [LiveAppField]
    /// A designed page. Without one the server shows its own voting form.
    var page: String?
    var table: LiveAppTable?

    static func vote(_ question: String, options: [String], title: String? = nil) -> Self? {
        var seen = Set<String>()
        let labels = options.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        let question = String(question.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
        guard !question.isEmpty, (2...maximumOptions).contains(labels.count) else { return nil }
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Self(title: String((name.isEmpty ? question : name).prefix(80)), fields: [
            LiveAppField(id: "vote", kind: .choice, label: question, options: labels.enumerated().map {
                .init(id: "option\($0.offset + 1)", label: $0.element)
            })
        ])
    }
}

/// A hosted app. The project keeps it so a show can be reopened between rehearsals.
nonisolated struct LiveApp: Codable, Equatable, Identifiable, Sendable {
    enum Status: String, Codable, Sendable { case open, closed }
    let id: String
    let code: String
    let url: String
    var title: String
    var status: Status
    var fields: [LiveAppField]
    var table: LiveAppTable?
    /// The staged graphics made for this app. Known to the project, not to the server.
    var artwork: Artwork?
    struct Artwork: Codable, Equatable, Sendable {
        var results: UUID
        var code: UUID
    }

    /// Project files can come from anywhere, and the code becomes part of a request.
    var isValid: Bool {
        code.range(of: #"^[A-Za-z0-9]{6,16}$"#, options: .regularExpression) != nil
            && id.range(of: #"^[A-Za-z0-9-]{8,64}$"#, options: .regularExpression) != nil && link != nil
            && table?.isValid != false
    }

    var link: URL? {
        guard let url = URL(string: url), let host = url.host,
              url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1"].contains(host)) else { return nil }
        return url
    }

    /// Everything at zero, before the first poll arrives.
    var empty: LiveAppData {
        LiveAppData(title: title, url: url, open: status == .open, total: 0, fields: fields.map { field in
            .init(id: field.id, kind: field.kind, label: field.label, total: 0, average: 0,
                  options: field.options.map { .init(id: $0.id, label: $0.label, count: 0, share: 0) })
        }, table: table.map { _ in LiveAppRows(total: 0, rows: []) })
    }

    /// Made-up answers, to check that a design draws them before it is staged.
    var sample: LiveAppData {
        var data = empty
        data.total = 1234
        if let table {
            var row: [String: LiveAppRows.Cell] = [:]
            for column in table.columns {
                switch column.kind {
                case .number: row[column.id] = .number(42)
                case .choice: row[column.id] = column.options?.first.map(LiveAppRows.Cell.text)
                case .boolean: row[column.id] = .boolean(true)
                case .text: break
                }
            }
            data.table = .init(total: data.total, rows: row.isEmpty ? [] : [row])
        }
        for index in data.fields.indices {
            data.fields[index].total = 1234
            data.fields[index].average = 4.2
            let weights = data.fields[index].options.indices.map { Double($0 + 1) }
            let sum = max(1, weights.reduce(0, +))
            for option in data.fields[index].options.indices {
                data.fields[index].options[option].share = weights[option] / sum
                data.fields[index].options[option].count = Int(1234 * weights[option] / sum)
            }
        }
        return data
    }
}

/// The numbers a graphic can show. Compositions receive them as the `live` prop.
nonisolated struct LiveAppData: Codable, Equatable, Sendable {
    struct Option: Codable, Equatable, Sendable {
        var id: String
        var label: String
        var count: Int
        var share: Double
    }
    struct Field: Codable, Equatable, Sendable {
        var id: String
        var kind: LiveAppField.Kind
        var label: String
        var total: Int
        var average: Double
        var options: [Option]
    }

    var title: String
    var url: String
    var open: Bool
    var total: Int
    var fields: [Field]
    var table: LiveAppRows?

    /// `live.options` is the first vote, so a simple graphic needs no lookup.
    private struct Props: Encodable {
        struct Live: Encodable {
            let title, url: String
            let open: Bool
            let total: Int
            let options: [Option]
            let fields: [Field]
            let table: LiveAppRows?
        }
        let live: Live
    }

    static func props(_ data: LiveAppData?) throws -> String {
        guard let data else { return "{}" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(Props(live: .init(
            title: data.title, url: data.url, open: data.open, total: data.total,
            options: data.fields.first { $0.kind == .choice }?.options ?? [], fields: data.fields, table: data.table
        ))), as: UTF8.self)
    }

    /// Bars and counters move from what was on screen to the new result.
    func blended(from old: LiveAppData?, progress: Double) -> LiveAppData {
        guard let old else { return self }
        func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * progress }
        func mix(_ a: Int, _ b: Int) -> Int { Int(mix(Double(a), Double(b)).rounded()) }
        var data = self
        data.total = mix(old.total, total)
        for index in data.fields.indices {
            guard let previous = old.fields.first(where: { $0.id == fields[index].id }) else { continue }
            data.fields[index].total = mix(previous.total, fields[index].total)
            data.fields[index].average = mix(previous.average, fields[index].average)
            for option in data.fields[index].options.indices {
                let new = fields[index].options[option]
                guard let before = previous.options.first(where: { $0.id == new.id }) else { continue }
                data.fields[index].options[option].count = mix(before.count, new.count)
                data.fields[index].options[option].share = mix(before.share, new.share)
            }
        }
        return data
    }
}

/// Something a viewer wrote. Only the operator can read these.
nonisolated struct LiveAppMessage: Decodable, Equatable, Sendable {
    let fieldId: String
    let text: String
    let at: String

    var date: Date? { try? Date(at, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)) }
}

/// The audience half of the FlowcyCut backend. Creating and changing an app needs
/// the operator's account. Results are public, like the page itself.
nonisolated struct LiveAppAPI: Sendable {
    typealias Transport = @Sendable (_ method: String, _ path: String, _ body: Data?) async throws -> Data
    let send: Transport
    let fetch: @Sendable (_ code: String) async throws -> Data

    private struct Envelope: Decodable { let app: LiveApp }
    private struct Inbox: Decodable { let messages: [LiveAppMessage] }
    private struct Change: Encodable {
        var status: LiveApp.Status?
        var reset: Bool?
    }

    func create(_ draft: LiveAppDraft) async throws -> LiveApp {
        try app(await send("POST", "apps", JSONEncoder().encode(draft)))
    }

    func setStatus(_ status: LiveApp.Status, of app: LiveApp) async throws -> LiveApp {
        try self.app(await send("PATCH", "apps/\(app.id)", JSONEncoder().encode(Change(status: status))))
    }

    func reset(_ app: LiveApp) async throws -> LiveApp {
        try self.app(await send("PATCH", "apps/\(app.id)", JSONEncoder().encode(Change(reset: true))))
    }

    func delete(_ app: LiveApp) async throws { _ = try await send("DELETE", "apps/\(app.id)", nil) }

    /// The latest hundred, newest first.
    func messages(_ app: LiveApp) async throws -> [LiveAppMessage] {
        do { return try JSONDecoder().decode(Inbox.self, from: await send("GET", "apps/\(app.id)", nil)).messages }
        catch let error as DecodingError { throw BackendError.decoding(error) }
    }

    func results(_ code: String) async throws -> LiveAppData {
        do { return try JSONDecoder().decode(LiveAppData.self, from: await fetch(code)) }
        catch let error as DecodingError { throw BackendError.decoding(error) }
    }

    /// Owner-only data, including private text. Never feed it to the public results poller.
    func entries(_ app: LiveApp, offset: Int) async throws -> LiveAppRows {
        let body = try await send("GET", "apps/\(app.id)/table/\(offset)", nil)
        do { return try JSONDecoder().decode(LiveAppRows.self, from: body) }
        catch { throw BackendError.decoding(error) }
    }

    private func app(_ data: Data) throws -> LiveApp {
        let app: LiveApp
        do { app = try JSONDecoder().decode(Envelope.self, from: data).app }
        catch { throw BackendError.decoding(error) }
        guard app.isValid else { throw BackendError.server(0, String(localized: "The server returned an unusable link.")) }
        return app
    }

    static func hosted(_ client: BackendClient) -> LiveAppAPI {
        LiveAppAPI(send: { method, path, body in
            try await client.data("api/v1/live/" + path, method: method, body: body,
                                  contentType: body == nil ? nil : "application/json")
        }, fetch: { code in
            // No account or device details: anyone with the link can read this.
            var request = URLRequest(url: BackendConfig.apiBaseURL.appending(path: "api/v1/live/results/\(code)"),
                                     cachePolicy: .reloadIgnoringLocalCacheData)
            request.timeoutInterval = 8
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { throw BackendError.server(status, nil) }
            return data
        })
    }
}

/// Polls the results of the show's apps while the desk is open.
@MainActor @Observable
final class LiveAppFeed {
    private(set) var results: [String: LiveAppData] = [:]
    /// Set while results can't be read. The last numbers stay on screen.
    private(set) var problems: [String: String] = [:]
    @ObservationIgnored let api: LiveAppAPI
    @ObservationIgnored var changed: (String, LiveAppData) -> Void = { _, _ in }
    /// Seconds between polls: quick on air, slow while the desk is only being prepared.
    @ObservationIgnored var interval = 5.0
    @ObservationIgnored private var polls: [String: (status: LiveApp.Status, task: Task<Void, Never>)] = [:]

    init(api: LiveAppAPI) { self.api = api }

    func follow(_ apps: [LiveApp]) {
        let codes = Set(apps.map(\.code))
        for (code, poll) in polls where !codes.contains(code) {
            poll.task.cancel()
            polls[code] = nil
            results[code] = nil
            problems[code] = nil
        }
        for app in apps where polls[app.code]?.status != app.status {
            polls[app.code]?.task.cancel()
            if results[app.code] == nil { results[app.code] = app.empty }
            polls[app.code] = (app.status, Task { [weak self] in await self?.poll(app) })
        }
    }

    func stop() {
        polls.values.forEach { $0.task.cancel() }
        polls = [:]
    }

    /// Fetches once, for a result that should not wait for the next poll.
    func refresh(_ app: LiveApp) async {
        do {
            let data = try await api.results(app.code)
            guard polls[app.code] != nil, !Task.isCancelled else { return }
            if results[app.code] != data {
                results[app.code] = data
                changed(app.code, data)
            }
            if problems[app.code] != nil { problems[app.code] = nil }
        } catch {
            if !Task.isCancelled, polls[app.code] != nil { problems[app.code] = error.localizedDescription }
        }
    }

    private func poll(_ app: LiveApp) async {
        var delay = interval
        while !Task.isCancelled {
            await refresh(app)
            let failed = problems[app.code] != nil
            // A closed app has its final result.
            if app.status == .closed && !failed { return }
            delay = failed ? min(10, max(1, delay * 2)) : interval
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        }
    }
}

/// The square modules of a QR code, without the quiet zone.
nonisolated enum LiveAppCode {
    static func modules(_ text: String) -> [[Bool]]? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let image = filter.outputImage else { return nil }
        let size = Int(image.extent.width)
        guard size > 0, size < 200 else { return nil }
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        CIContext(options: [.useSoftwareRenderer: true]).render(
            image, toBitmap: &pixels, rowBytes: size * 4, bounds: image.extent, format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
        )
        let rows = (0..<size).map { y in (0..<size).map { x in pixels[(y * size + x) * 4] < 128 } }
        guard let top = rows.firstIndex(where: { $0.contains(true) }), let bottom = rows.lastIndex(where: { $0.contains(true) }),
              let left = rows[top].firstIndex(of: true) else { return nil }
        let count = bottom - top + 1
        guard left + count <= size else { return nil }
        return rows[top...bottom].map { Array($0[left..<(left + count)]) }
    }

    /// Dark runs as one SVG path, one unit per module.
    static func path(_ modules: [[Bool]]) -> String {
        var path = ""
        for (y, row) in modules.enumerated() {
            var x = 0
            while x < row.count {
                guard row[x] else { x += 1; continue }
                let start = x
                while x < row.count, row[x] { x += 1 }
                path += "M\(start) \(y)h\(x - start)v1h-\(x - start)z"
            }
        }
        return path
    }
}
