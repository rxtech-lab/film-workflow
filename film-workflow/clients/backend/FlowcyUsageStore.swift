import Foundation
import Observation
import RxAuthSwift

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

@MainActor
@Observable
final class FlowcyUsageStore {
    static let shared = FlowcyUsageStore()

    private(set) var meters: [FlowcyUsageMeter]?
    private(set) var error: String?
    var isLoading: Bool { currentRequest != nil }

    private var accountID: String?
    private var currentRequest: UUID?
    private let currentAccount: @MainActor () -> String?
    private let loadUsage: () async throws -> FlowcyUsageResponse

    init(currentAccount: @escaping @MainActor () -> String? = { AuthManager.shared.currentUser?.id },
         loadUsage: @escaping () async throws -> FlowcyUsageResponse = {
             try await BackendClient.flowcy.get("api/v1/agent/usage")
         }) {
        self.currentAccount = currentAccount
        self.loadUsage = loadUsage
    }

    func refresh() async {
        guard let account = currentAccount() else { reset(); return }
        if account != accountID { reset() }
        accountID = account
        let request = UUID()
        currentRequest = request
        error = nil

        let result: Result<FlowcyUsageResponse, Error>
        do { result = .success(try await loadUsage()) }
        catch { result = .failure(error) }

        guard currentRequest == request else { return }
        currentRequest = nil
        guard currentAccount() == account else { reset(); return }
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let usage):
            meters = usage.spendWindows
        case .failure(let failure):
            if failure is CancellationError || (failure as? URLError)?.code == .cancelled { return }
            meters = nil
            error = failure.localizedDescription
        }
    }

    func reset() {
        currentRequest = nil
        accountID = nil
        meters = nil
        error = nil
    }
}
