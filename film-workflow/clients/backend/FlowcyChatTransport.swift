import Foundation

nonisolated enum FlowcyChatTransport {
    static func complete(_ body: Data) async throws -> Data {
        let request = try await uploadingImages(in: body) { data, mimeType in
            try await BackendMediaUpload.image(data, mimeType: mimeType).objectKey
        }
        return try await BackendClient.flowcy.data(
            "api/v1/chat/completions", method: "POST", body: request,
            contentType: "application/json", idempotencyKey: "chat:\(UUID().uuidString)"
        )
    }

    /// The SDK represents image attachments and tool previews as data URLs.
    /// Stage them directly in object storage before sending the chat request.
    static func uploadingImages(in body: Data, upload: (Data, String) async throws -> String) async throws -> Data {
        guard body.range(of: Data(#""image_url""#.utf8)) != nil else { return body }
        guard var payload = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              var messages = payload["messages"] as? [[String: Any]] else { throw OpenAIError.invalidResponse }
        var references: [String: String] = [:]
        for index in messages.indices where messages[index]["role"] as? String == "user" {
            guard var parts = messages[index]["content"] as? [[String: Any]] else { continue }
            for part in parts.indices where parts[part]["type"] as? String == "image_url" {
                guard var image = parts[part]["image_url"] as? [String: Any],
                      let url = image["url"] as? String else { throw OpenAIError.invalidResponse }
                if let cached = references[url] {
                    image["url"] = cached
                } else {
                    guard url.hasPrefix("data:image/"), let comma = url.firstIndex(of: ","),
                          url[..<comma].hasSuffix(";base64"),
                          let bytes = Data(base64Encoded: String(url[url.index(after: comma)...])) else {
                        throw BackendError.badRequest("Flowcy chat requires a local image attachment.")
                    }
                    let mimeType = String(url[..<comma].dropFirst(5).dropLast(7))
                    let key = try await upload(bytes, mimeType)
                    guard let id = key.split(separator: "/").last, UUID(uuidString: String(id)) != nil else {
                        throw BackendError.badRequest("Flowcy returned an invalid image upload reference.")
                    }
                    let reference = "flowcy-upload:\(id)"
                    references[url] = reference
                    image["url"] = reference
                }
                parts[part]["image_url"] = image
            }
            messages[index]["content"] = parts
        }
        guard !references.isEmpty else { return body }
        payload["messages"] = messages
        return try JSONSerialization.data(withJSONObject: payload)
    }
}
