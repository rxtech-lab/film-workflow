import Foundation
import Testing
import FilmCoreProtocol
@testable import FilmCore

@MainActor
struct FlowcySessionTests {
    @Test func budgetCountsReservationsOnceAndCannotBeRaised() throws {
        let session = try FlowcySession(["maxCredits": .int(12)])
        let limit = try session.budget(.int(500))
        #expect(limit == 12)
        try session.reserve("a", credits: 8, limit: limit)
        try session.reserve("a", credits: 8, limit: limit)
        do {
            try session.reserve("b", credits: 5, limit: limit)
            Issue.record("Unexpected over-budget reservation")
        } catch let error as RPCError {
            #expect(error.code == -32011)
            #expect(error.data?["shortfall"]?.int == 1)
        }
        session.release("a")
        try session.reserve("b", credits: 5, limit: limit)
        #expect(throws: RPCError.self) { _ = try session.budget(.int(-1)) }
    }

    @Test func tokenOwnershipAndModelDefaultsStayPerClient() async throws {
        let first = try FlowcySession(["auth": .object(["mode": .string("host")]),
                                       "models": .object(["image": .string("test-model")])])
        let second = try FlowcySession(["auth": .object(["mode": .string("env")])])
        #expect(first.preferences.subscriptionImageModel == "test-model")
        #expect(throws: RPCError.self) { try second.setToken("host-only") }
        let client = first.client
        try first.setToken("replacement")
        #expect(first.client !== client)
        #expect(first.client !== second.client)
        #expect(throws: RPCError.self) { _ = try FlowcySession(["auth": .object(["mode": .string("unknown")])]) }
        #expect(throws: RPCError.self) {
            _ = try FlowcySession(["auth": .object(["mode": .string("env")]),
                                   "flowcyBaseURL": .string("https://untrusted.invalid")])
        }
        await #expect(throws: BackendError.self) { try await FixedCoreToken(value: "injected").refresh() }
    }

    @Test func twoWorkerLocksCannotCoexist() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let lease = try MLXWorkerLock(directory: directory)
            defer { withExtendedLifetime(lease) {} }
            #expect(throws: LocalVideoGenError.self) { _ = try MLXWorkerLock(directory: directory) }
        }
        _ = try MLXWorkerLock(directory: directory)
    }
}
