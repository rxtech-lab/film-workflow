import Foundation
import Testing

@testable import film_workflow

@MainActor
struct FlowcyUsageStoreTests {
    private static let payload = """
        {"unit":"micro_usd","meters":[
          {"key":"agent_cost_30d","used":1000001,"limit":null,"remaining":null,"resetsAt":null},
          {"key":"agent_cost_5h","used":120000,"limit":3000000,"remaining":2880000,
           "periodStart":"2026-11-10T00:00:00.000Z","resetsAt":"2026-11-10T05:00:00.000Z"},
          {"key":"agent_cost_7d","used":0,"limit":0,"remaining":0,"resetsAt":null}
        ]}
        """

    @Test func decodesAndOrdersUsageProgress() async throws {
        let store = FlowcyUsageStore(currentAccount: { "account" }) {
            try JSONDecoder().decode(FlowcyUsageResponse.self, from: Data(Self.payload.utf8))
        }
        await store.refresh()
        let meters = try #require(store.meters)
        #expect(meters.map(\.key) == ["agent_cost_5h", "agent_cost_7d", "agent_cost_30d"])
        #expect(meters[0].usedFraction == 0.04)
        #expect(meters[0].resetsAt == Date(timeIntervalSince1970: 1794286800))
        #expect(meters[1].usedFraction == 1)
        #expect(meters[2].usedFraction == nil)
        #expect(meters[2].resetsAt == nil)
    }

    @Test func finiteWindowProgressStaysBetweenEmptyAndFull() throws {
        for (used, expected) in [(0, 0.0), (100, 1.0), (125, 1.0)] {
            let data = Data(#"{"key":"agent_cost_5h","used":\#(used),"limit":100}"#.utf8)
            let meter = try JSONDecoder().decode(FlowcyUsageMeter.self, from: data)
            #expect(meter.usedFraction == expected)
        }
    }

    @Test func aBillingFailureIsDistinctFromZeroUsage() async {
        let store = FlowcyUsageStore(currentAccount: { "account" }) {
            throw BackendError.server(503, "Billing usage is unavailable")
        }
        await store.refresh()
        #expect(store.meters == nil)
        #expect(store.error == "Billing usage is unavailable")
        #expect(!store.isLoading)
    }

    @Test func switchingAccountsDropsThePreviousResponse() async {
        var account: String? = "first"
        let store = FlowcyUsageStore(currentAccount: { account }) {
            account = "second"
            return try JSONDecoder().decode(FlowcyUsageResponse.self, from: Data(Self.payload.utf8))
        }
        await store.refresh()
        #expect(store.meters == nil)
        #expect(store.error == nil)
        #expect(!store.isLoading)
    }

    @Test func unknownBillingUnitIsRejected() {
        let data = Data(#"{"unit":"usd","meters":[]}"#.utf8)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(FlowcyUsageResponse.self, from: data)
        }
    }
}
