#if os(macOS)
import XCTest
import RxAgentSDK
@testable import film_workflow

@MainActor
final class ACPAccountSessionTests: XCTestCase {
    private func fixture(logout: Bool) throws -> (ACPClient, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("agent.py")
        let source = """
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get('method')
            if method == 'initialize':
                result = {
                    'protocolVersion': 1, 'authMethods': [
                        {'id': 'browser', 'name': 'Browser account'},
                        {'id': 'terminal', 'name': 'Terminal account', '_meta': {'terminal-auth': {'command': 'example-agent', 'args': ['auth', 'login'], 'env': {'EXAMPLE': '1'}}}},
                        {'id': 'key', 'name': 'API key', 'type': 'env_var', 'vars': [{'name': 'EXAMPLE_KEY'}]}
                    ],
                    'agentCapabilities': {'auth': {'logout': {}}} if \(logout ? "True" : "False") else {}
                }
            elif method == 'session/new':
                result = {'sessionId': 'probe', 'models': {'availableModels': [{'modelId': 'fixture-model', 'name': 'Fixture Model'}]}}
            else:
                result = {}
            print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}), flush=True)
        """
        try source.write(to: script, atomically: true, encoding: .utf8)
        return (ACPClient(command: "/usr/bin/python3", args: [script.path], displayName: "Fixture", id: .acp("fixture")), root)
    }

    func testDiscoversAdvertisedMethodsAndSignsInAndOut() async throws {
        let (client, root) = try fixture(logout: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let info = try await client.authenticationOptions(timeout: .seconds(5))
        XCTAssertTrue(info.supportsLogout)
        XCTAssertEqual(info.methods.map(\.id), ["browser", "terminal", "key"])
        try await client.authenticate(methodID: "browser", timeout: .seconds(5))
        let terminal = try await client.signOut(timeout: .seconds(5))
        XCTAssertNil(terminal)
    }

    func testRejectsLogoutWhenNotAdvertised() async throws {
        let (client, root) = try fixture(logout: false)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await client.signOut(timeout: .seconds(5))
            XCTFail("Must not call unsupported logout")
        } catch let error as ACPAuthenticationError {
            XCTAssertEqual(error, .logoutUnsupported)
        }
    }

    func testDiscoversModelsWithTheSDK() async throws {
        let (client, root) = try fixture(logout: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let models = await client.availableModels(workingDirectory: root)
        XCTAssertEqual(models.map(\.id), ["fixture-model"])
        XCTAssertEqual(models.first?.displayName, "Fixture Model")
    }

    func testNamedAccountsDoNotShareSessions() throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = AgentClientManager(store: .init(file: root.appending(path: "clients.json")))
        let store = AgentManagementStore(manager: manager)
        let installation = ACPInstallation(registryID: "fixture", name: "Fixture",
                                           launch: .custom(command: "/usr/bin/true", args: []))
        var profile = ACPClientProfile(installation: installation)
        let method = ACPAuthMethod(id: "browser", name: "Browser")
        let work = ClientAccount(name: "Work")
        let personal = ClientAccount(name: "Personal")
        profile.recordSignIn(method: method, supportsLogout: true, account: personal)
        profile.recordSignIn(method: method, supportsLogout: true, account: work)
        try manager.saveProfile(profile)
        let selected = try XCTUnwrap(store.selected)
        let client = try store.client(for: selected)
        XCTAssertEqual(client.sessionScope, manager.store.accountDirectory(for: work).standardizedFileURL.path)
        let thread = film_workflow.AgentThread()
        try thread.selectACPClient(selected)
        AgentTranscriptStore.recordAccount(client, thread: thread)
        thread.setProviderSessionID("scoped-session", for: .acp)
        let hydrated = AgentTranscriptStore.load(thread)
        XCTAssertEqual(hydrated.sessionScopes[client.id], client.sessionScope)
        XCTAssertEqual(hydrated.resumeID(for: client.id), "scoped-session")
        let revision = store.revision
        try manager.selectAccount(personal.id, for: client.id)
        XCTAssertGreaterThan(store.revision, revision)
        let other = try store.client(for: selected)
        XCTAssertNotEqual(other.sessionScope, client.sessionScope)
        XCTAssertThrowsError(try AgentTranscriptStore.validateAccounts([other], thread: thread))
        XCTAssertNoThrow(try AgentTranscriptStore.validateAccounts([client], thread: thread))
        thread.clearProviderSessionIDs()
        XCTAssertNoThrow(try AgentTranscriptStore.validateAccounts([other], thread: thread))
    }

    func testLocalChatUsesInstalledRuntimeAndSelectedWeights() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let runtime = root.appending(component: "server")
        let source = """
        #!/usr/bin/python3
        import http.server, json, os, sys
        def arg(key): return sys.argv[sys.argv.index(key)+1]
        assert arg('--host') == '127.0.0.1'
        weights = arg('--model')
        assert os.path.exists(weights) and os.environ['HF_HUB_OFFLINE'] == '1'
        mlx = os.path.isdir(weights)
        model = weights if mlx else arg('--alias')
        class Handler(http.server.BaseHTTPRequestHandler):
            def reply(self, obj):
                self.send_response(200)
                self.end_headers()
                self.wfile.write(json.dumps(obj).encode())
            def do_GET(self):
                assert self.path == '/v1/models'
                self.reply({'data':[{'id':model}]})
            def do_POST(self):
                assert self.path == '/v1/chat/completions'
                body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                assert body['model'] == ('default_model' if mlx else model)
                self.reply({'choices':[{'message':{'role':'assistant','content':'offline reply'},'finish_reason':'stop'}]})
        server = http.server.HTTPServer((arg('--host'), int(arg('--port'))), Handler)
        server.timeout = 10
        server.handle_request()
        server.handle_request()
        """
        try source.write(to: runtime, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtime.path)
        let models = [RxCodeChatModel(id: "fixture/gguf", title: "GGUF", weights: runtime, runtime: runtime, isMLX: false),
                      RxCodeChatModel(id: "fixture/mlx", title: "MLX", weights: root, runtime: runtime, isMLX: true)]
        let client = try XCTUnwrap(RxCodeChatModel.client(models: models, id: "test-local"))
        for model in models {
            let request = AgentSendRequest(threadID: AgentThreadID(), prompt: "hello", workingDirectory: root, model: model.id)
            var reply = ""
            for await event in client.send(request) {
                switch event {
                case .textDelta(let text): reply += text
                case .failed(let error): XCTFail(String(describing: error))
                default: break
                }
            }
            XCTAssertEqual(reply, "offline reply")
        }
    }

    func testRxCodeIndexOnlyOffersRunnableLocalChatModels() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appending(path: "RxLab/Models/RxCode")
        let llama = root.appending(path: "RxCode/llama.cpp/b1/llama-b1/llama-server")
        let fm = FileManager.default
        try fm.createDirectory(at: llama.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: llama, withDestinationURL: URL(filePath: "/usr/bin/true"))
        try fm.createDirectory(at: files.appending(path: "org__model"), withIntermediateDirectories: true)
        let model = files.appending(path: "org__model/chat.gguf")
        try Data("fixture".utf8).write(to: model)
        let index = """
        {"installed":[
          {"repoID":"org/model","alias":"Fixture","files":["chat.gguf"]},
          {"repoID":"org/model","files":["missing.gguf"]},
          {"repoID":"org/model","files":["chat.gguf"],"huggingFaceMetadata":{"pipelineTag":"text-classification"}},
          {"repoID":"org/model","files":["../../outside.gguf"]}
        ]}
        """
        try Data(index.utf8).write(to: files.appending(path: "models.json"))
        let found = RxCodeChatModel.installed(in: root)
        XCTAssertEqual(found.map(\.title), ["Fixture"])
        XCTAssertEqual(found.first?.weights.path, model.resolvingSymlinksInPath().path)
        let client = try XCTUnwrap(RxCodeChatModel.client(models: found, id: "test-local"))
        let options = await client.availableModels()
        XCTAssertEqual(options.map(\.id), ["org/model/chat.gguf"])
        try fm.removeItem(at: llama)
        XCTAssertTrue(RxCodeChatModel.installed(in: root).isEmpty)
    }
}
#endif
