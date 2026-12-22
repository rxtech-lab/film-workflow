import Foundation
import Testing
import FilmCoreProtocol

@Test func requestsPreserveIDsAndNull() throws {
    let id = JSONValue.int(9_007_199_254_740_993)
    let request = RPCRequest("document.snapshot", id: id)
    #expect(try RPCRequest.parse(JSONEncoder().encode(request)).id == id)
    let notification = try RPCRequest.parse(Data(#"{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":3}}"#.utf8))
    #expect(notification.id == nil)
    let result = RPCResponse(id: .null, result: .null)
    let reply = try JSONDecoder().decode(RPCResponse.self, from: JSONEncoder().encode(result))
    #expect(reply.result == .null)
    #expect(reply.error == nil)
    #expect(throws: RPCError.self) { try RPCRequest.parse(Data("[]".utf8)) }
    #expect(throws: RPCError.self) { try RPCRequest.parse(Data("broken".utf8)) }
}

@Test func schemasAndNamesAreUnique() {
    let methods = FilmMethod.all
    #expect(Set(methods.map(\.name)).count == methods.count)
    #expect(Set(methods.map(\.command)).count == methods.count)
    #expect(Set(methods.map(\.toolName)).count == methods.count)
    #expect(FilmMethod.named("sequence.closeGap")?.command == ["sequence", "close-gap"])
    #expect(FilmMethod.named("caption.listSegments")?.toolName == "caption_list_segments")
    #expect(FilmMethod.kebab("expectedSequenceRevision") == "expected-sequence-revision")
    #expect(FilmMethod.kebab("sequenceID") == "sequence-id")
    #expect(FilmMethod.schema["methods"]?.array?.count == methods.count)
    #expect(FilmProtocol.isCompatible("1.9.0"))
    #expect(!FilmProtocol.isCompatible("2.0.0"))
    #expect(!FilmProtocol.isCompatible("1.01.0"))
    #expect(!FilmProtocol.isCompatible("1.+1.0"))
    #expect(!FilmMethod.tools.contains { $0.name == "document.applyChanges" })
}

@Test func schemaValidationAppliesToRawRPCAndMCP() throws {
    let generate = try #require(FilmMethod.named("generate.image"))
    let id = JSONValue.string(UUID().uuidString)
    try generate.validate(["footageID": id, "estimate": .bool(true)])
    #expect(throws: RPCError.self) { try generate.validate(["footageID": id, "estimate": .string("true")]) }
    #expect(throws: RPCError.self) { try generate.validate(["estimate": .bool(true)]) }
    let snapshot = try #require(FilmMethod.named("document.snapshot"))
    try snapshot.validate(["entityIDs": .array([id])])
    #expect(throws: RPCError.self) { try snapshot.validate(["entityIDs": .array([.int(1)])]) }
    let initialize = try #require(FilmMethod.named("initialize"))
    #expect(throws: RPCError.self) { try initialize.validate(["auth": .object(["mode": .bool(false)])]) }
    #expect(throws: RPCError.self) { try initialize.validate(["auth": .object(["accessToken": .string("t")])]) }
    #expect(throws: RPCError.self) {
        try initialize.validate(["auth": .object(["mode": .string("env"), "accessToken": .string("t")])])
    }
    try initialize.validate(["auth": .object(["mode": .string("host"), "accessToken": .string("t")])])
    try initialize.validate([:])
}

@Test func packageLockSurvivesStaleRecords() throws {
    let package = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: package) }
    do {
        let first = try FilmPackageLock(package: package)
        defer { withExtendedLifetime(first) {} }
        #expect(FilmLockHolder.read(package: package)?.pid == getpid())
        #expect(!first.holder.host.isEmpty)
        #expect(FilmLockHolder.read(package: package)?.host == FilmProtocol.localHostName)
        do {
            _ = try FilmPackageLock(package: package)
            Issue.record("Duplicate ownership")
        } catch let error as RPCError {
            #expect(error.exitCode == 3)
            #expect(error.data?["pid"]?.int == Int(getpid()))
        }
    }
    _ = try FilmPackageLock(package: package)
}

@Test func exitCodes() {
    #expect(RPCError.invalidParams("x").exitCode == 2)
    #expect(RPCError.locked(nil).exitCode == 3)
    #expect(RPCError(-32010, "auth.required").exitCode == 4)
    #expect(RPCError(-32011, "billing.required").exitCode == 5)
    #expect(RPCError.cancelled.exitCode == 6)
}
