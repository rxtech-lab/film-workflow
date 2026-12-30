import Foundation
import Testing

@testable import film_workflow

@MainActor
@Suite("Isolated credentials for automated tests")
struct TestCredentialsTests {
    @Test("Provider, MCP and stream settings round-trip using only process memory")
    func isolatedSettings() throws {
        let store = try #require(TestCredentials.shared)
        let account = UUID().uuidString
        let previousKey = store[.provider("openAIKey")]
        let previousToken = store[.mcpToken]
        defer {
            store[.provider("openAIKey")] = previousKey
            store[.mcpToken] = previousToken
            store[.stream(account)] = nil
        }

        let config = try AppConfig.loadFromKeychain()
        var edited = config
        edited.openAIKey = UUID().uuidString
        try edited.saveChanges(since: config)
        #expect(store[.provider("openAIKey")] == edited.openAIKey)
        #expect(try AppConfig.loadFromKeychain().openAIKey == edited.openAIKey)

        let token = try MCPSettings.regenerateToken()
        #expect(store[.mcpToken] == token)
        #expect(try MCPSettings.loadToken() == token)

        try BroadcastKeychain.save("test-stream", account: account)
        #expect(store[.stream(account)] == "test-stream")
        #expect(try BroadcastKeychain.read(account: account) == "test-stream")
        #expect(TestCredentials()[.mcpToken] == nil)
    }
}
