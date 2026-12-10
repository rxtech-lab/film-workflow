import XCTest
@testable import RxAgentManagement

final class AgentManagementTests: XCTestCase {
    func testPackagePinningAndValidation() throws {
        XCTAssertEqual(try AgentManagementService.pinnedPackage("@zed-industries/claude-agent-acp@latest", version: "1.2.3", npm: true), "@zed-industries/claude-agent-acp@1.2.3")
        XCTAssertEqual(try AgentManagementService.pinnedPackage("agent==0.1.0", version: "2.0.0", npm: false), "agent==2.0.0")
        for value in ["../outside", "", "--prefix", "https://example.com/tool"] {
            XCTAssertThrowsError(try AgentManagementService.pinnedPackage(value, version: "1.2.3", npm: true))
        }
        XCTAssertThrowsError(try AgentManagementService.validateComponent("../outside"))
    }

    func testRegistryDecodesUnknownFieldsAndDistributions() throws {
        let json = #"{"agents":[{"id":"test","name":"Test","version":"1.0.0","description":"Test agent","unknown":true,"distribution":{"npx":{"package":"agent@1.0.0","args":["--acp"]}}}]}"#
        let registry = try JSONDecoder().decode(AgentRegistry.self, from: Data(json.utf8))
        XCTAssertEqual(registry.agents.first?.distribution.npx?.args, ["--acp"])
        XCTAssertTrue(registry.agents[0].canInstall)
        XCTAssertThrowsError(try JSONDecoder().decode(AgentRegistry.self, from: Data(#"{"agents":[{"id":"incomplete"}]}"#.utf8)))
    }

    func testPersistenceAndExternalFileProtection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = AgentManagementService(root: root)
        let empty = try await service.load()
        XCTAssertTrue(empty.isEmpty)
        let client = ManagedACPClient(name: "Test", command: "/usr/bin/true")
        try await service.save([client])
        let loaded = try await service.load()
        XCTAssertEqual(loaded, [client])
        let outside = ManagedACPClient(name: "External", command: "/bin/sh", managedDirectory: "/bin")
        do { try await service.removeFiles(for: outside); XCTFail("Must reject external directory") }
        catch { XCTAssertTrue(FileManager.default.fileExists(atPath: "/bin/sh")) }
    }

    func testRemovalCanCleanPreviousVersionsWithoutTouchingOtherClients() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let first = root.appendingPathComponent("tools/test/first")
        let second = root.appendingPathComponent("tools/test/second")
        let other = root.appendingPathComponent("tools/other/first")
        for directory in [first, second, other] { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        let service = AgentManagementService(root: root)
        let client = ManagedACPClient(name: "Test", command: second.path, registryID: "test", managedDirectory: second.path)
        try await service.removeFiles(for: client, includingPreviousVersions: true)
        XCTAssertFalse(fm.fileExists(atPath: first.path))
        XCTAssertFalse(fm.fileExists(atPath: second.path))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
    }

    func testCommandDrainsLargeOutputAndReportsFailure() async throws {
        let output = try await AgentCommand.run("/usr/bin/seq", arguments: ["1", "50000"], path: "/usr/bin:/bin")
        XCTAssertEqual(output.status, 0)
        XCTAssertEqual(output.output.utf8.count, 64 * 1024)
        let failed = try await AgentCommand.run("/usr/bin/false", arguments: [], path: "/usr/bin:/bin", allowFailure: true)
        XCTAssertNotEqual(failed.status, 0)
    }

    func testCommandTimeout() async throws {
        do {
            _ = try await AgentCommand.run("/bin/sleep", arguments: ["10"], path: "/usr/bin:/bin", timeout: 0.1)
            XCTFail("Expected a bounded timeout")
        } catch { XCTAssertTrue(error.localizedDescription.contains("timed out")) }
    }

    func testShellQuoting() {
        XCTAssertEqual(AgentManagementService.quote("a'b $(touch /tmp/test)"), "'a'\\''b $(touch /tmp/test)'")
    }
}

private final class RuntimeRegistryFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        let document: String
        if url.lastPathComponent.first?.isNumber == true {
            let version = url.lastPathComponent
            document = #"{"version":"\#(version)","dist":{"tarball":"https://registry.npmjs.org/test.tgz"}}"#
        } else {
            document = #"{"versions":{"1.2.0":{},"1.11.0":{},"2.0.0-beta.1":{}}}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: Data(document.utf8))
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

extension AgentManagementTests {
    func testManagedUpdateUsesStablePathAndPreservesPreviousInstallOnFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RuntimeRegistryFixture.self]
        let service = AgentManagementService(root: root, session: URLSession(configuration: config))
        let versions = try await service.runtimeVersions(.codex)
        XCTAssertEqual(versions, ["1.11.0", "1.2.0"])

        // Model the package-manager fallback using a local executable and registry metadata.
        let npm = root.appendingPathComponent("npm")
        let installer = """
            #!/bin/sh
            test "$1" = install && test "$2" = --prefix || exit 1
            prefix=$3
            for package do :; done
            test "$package" != '@openai/codex@3.0.0' || exit 1
            mkdir -p "$prefix/node_modules/.bin"
            printf '%s' "$package" > "$prefix/node_modules/.bin/codex"
            chmod 755 "$prefix/node_modules/.bin/codex"
            """
        try installer.write(to: npm, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: npm.path)
        let path = root.path + ":/usr/bin:/bin"
        let first = try await service.installRuntime(.codex, path: path, version: "1.0.0")
        let updated = try await service.installRuntime(.codex, path: path, version: "2.0.0")
        XCTAssertEqual(first, updated)
        do {
            _ = try await service.installRuntime(.codex, path: path, version: "3.0.0")
            XCTFail("A failed npm installation should surface its failure.")
        } catch {
            XCTAssertEqual(try String(contentsOfFile: first, encoding: .utf8), "@openai/codex@2.0.0")
        }
    }

    func testACPRegistryUpgradeKeepsClientIdentityAndPreviousLaunchPath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let service = AgentManagementService(root: root)
        // The npm path is injected so this regression test never needs a network or account.
        let npm = root.appendingPathComponent("npm")
        try FileManager.default.createSymbolicLink(at: npm, withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        let path = root.path + ":/usr/bin:/bin"
        func entry(_ version: String) throws -> AgentRegistryEntry {
            let json = #"{"id":"agent","name":"Agent","version":"\#(version)","description":"","distribution":{"npx":{"package":"agent"}}}"#
            return try JSONDecoder().decode(AgentRegistryEntry.self, from: Data(json.utf8))
        }
        try await service.installClient(entry("1.0.0"), path: path)
        let initial = try await service.load()
        let first = try XCTUnwrap(initial.first)
        var edited = first
        edited.enabled = false
        let disabled = edited
        let custom = ManagedACPClient(name: "Custom", command: "/bin/sh")
        async let saveCustom: Void = service.saveClient(custom)
        async let disable: Void = service.saveClient(disabled)
        _ = try await (saveCustom, disable)
        try await service.installClient(entry("2.0.0"), path: path)
        let updated = try await service.load()
        let second = try XCTUnwrap(updated.first { $0.registryID == "agent" })
        XCTAssertEqual(Set(updated.map(\.id)), [first.id, custom.id])
        XCTAssertFalse(second.enabled)
        XCTAssertEqual(second.version, "2.0.0")
        XCTAssertNotEqual(second.command, first.command)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: first.command))
        try await service.removeClient(second)
        let remaining = try await service.load()
        XCTAssertEqual(remaining, [custom])
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.command))
    }
}
