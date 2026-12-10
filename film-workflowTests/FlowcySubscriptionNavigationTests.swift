import Foundation
import Testing

@testable import film_workflow

@MainActor
struct FlowcySubscriptionNavigationTests {
    @Test func subscriptionRefusalOpensFlowcyBillingOnceForConcurrentFailures() async throws {
        let navigation = FlowcySubscriptionNavigation()
        let now = Date()
        var destinations: [URL] = []
        let open: (URL) -> Bool = { url in destinations.append(url); return true }
        let denied = Data(#"{"code":"flowcy_subscription_required"}"#.utf8)
        let response = try #require(HTTPURLResponse(url: BackendConfig.flowcyBaseURL, statusCode: 402,
                                                  httpVersion: nil, headerFields: nil))
        for _ in 0..<2 {
            do {
                try await BackendClient.flowcy.validate(data: denied, response: response) {
                    navigation.showPlans(now: now, open: open)
                }
                Issue.record("Expected a subscription failure")
            } catch BackendError.flowcySubscriptionRequired {}
        }
        #expect(destinations == [BackendConfig.flowcyBaseURL.appending(path: "dashboard/settings/billing")])
    }

    @Test func allowanceAndServiceFailuresKeepTheCurrentScreen() async throws {
        for status in [401, 403, 402, 429, 503] {
            let response = try #require(HTTPURLResponse(url: BackendConfig.flowcyBaseURL, statusCode: status,
                                                      httpVersion: nil, headerFields: nil))
            await #expect(throws: BackendError.self) {
                try await BackendClient.flowcy.validate(data: Data(#"{"error":"Request failed"}"#.utf8), response: response) {
                    Issue.record("Unexpected billing navigation")
                }
            }
        }
    }

    @Test func openAIChatErrorsDistinguishUnavailableModelAndUsageLimits() async throws {
        let url = BackendConfig.flowcyBaseURL.appending(path: "api/v1/chat/completions")
        let unavailable = try #require(HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil))
        do {
            try await BackendClient.flowcy.validate(
                data: Data(#"{"error":{"type":"invalid_request_error","message":"Agent model is not available","code":null}}"#.utf8),
                response: unavailable)
            Issue.record("Expected a model refusal")
        } catch BackendError.modelUnavailable {}

        let limited = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: nil))
        do {
            try await BackendClient.flowcy.validate(
                data: Data(#"{"error":{"type":"rate_limit_error","message":"5-hour usage allowance reached","code":"agent_cost_5h"}}"#.utf8),
                response: limited) { Issue.record("A usage limit must not open billing") }
            Issue.record("Expected a limit error")
        } catch BackendError.server(429, let message) {
            #expect(message == "5-hour usage allowance reached")
        }
    }

    @Test func chatStagesImagesAndKeepsTheOriginalToolHistory() async throws {
        let dataURL = "data:image/png;base64,AQID"
        let image: [String: Any] = ["type": "image_url", "image_url": ["url": dataURL]]
        let original: [[String: Any]] = [
            ["role": "assistant", "tool_calls": [["id": "call_1", "type": "function",
             "function": ["name": "preview", "arguments": "{}"]]]],
            ["role": "tool", "tool_call_id": "call_1", "content": "Frame rendered"],
            ["role": "user", "content": [["type": "text", "text": "Two frames"], image, image]],
        ]
        let tools = (0..<150).map { ["type": "function", "function": ["name": "tool_\($0)"]] as [String: Any] }
        let body = try JSONSerialization.data(withJSONObject: ["messages": original, "tools": tools])
        let id = UUID().uuidString
        let prepared = try await FlowcyChatTransport.uploadingImages(in: body) { data, mime in
            #expect(data == Data([1, 2, 3]))
            #expect(mime == "image/png")
            return "ai-media/video-inputs/account/\(id)"
        }
        let result = try #require(try JSONSerialization.jsonObject(with: prepared) as? [String: Any])
        let messages = try #require(result["messages"] as? [[String: Any]])
        #expect(messages.count == original.count)
        #expect((messages[0] as NSDictionary).isEqual(to: original[0]))
        #expect((messages[1] as NSDictionary).isEqual(to: original[1]))
        #expect((result["tools"] as? NSArray)?.isEqual(to: tools) == true)
        let parts = try #require(messages[2]["content"] as? [[String: Any]])
        for part in parts.dropFirst() {
            #expect((part["image_url"] as? [String: String])?["url"] == "flowcy-upload:\(id)")
        }
        #expect(prepared.range(of: Data("base64".utf8)) == nil)
    }
}
