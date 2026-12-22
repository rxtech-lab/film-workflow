import Foundation

nonisolated struct FlowcyUsageMeter: Decodable, Identifiable, Sendable {
    let key: String
    private let used: Decimal
    private let limit: Decimal?
    private let resetTimestamp: String?

    private enum CodingKeys: String, CodingKey {
        case key, used, limit
        case resetTimestamp = "resetsAt"
    }

    var id: String { key }
    var usedFraction: Double? {
        guard let limit else { return nil }
        guard limit > 0 else { return 1 }
        return NSDecimalNumber(decimal: min(max(used, 0), limit) / limit).doubleValue
    }
    var resetsAt: Date? {
        guard let resetTimestamp else { return nil }
        return try? Date(resetTimestamp, strategy: .iso8601)
    }
}

nonisolated struct FlowcyUsageResponse: Decodable, Sendable {
    // Validate the meter contract before calculating progress.
    private enum Unit: String, Decodable { case microUSD = "micro_usd" }
    private let unit: Unit
    private let meters: [FlowcyUsageMeter]

    var spendWindows: [FlowcyUsageMeter] {
        ["agent_cost_5h", "agent_cost_7d", "agent_cost_30d"].compactMap { key in
            meters.first { $0.key == key }
        }
    }
}
