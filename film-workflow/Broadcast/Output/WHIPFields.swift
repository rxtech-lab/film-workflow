import SwiftUI

struct WHIPFields: View {
    @Binding var url: String
    @Binding var token: String

    var body: some View {
        // Never reuse a saved token on an edited endpoint.
        SecureField("WHIP URL", text: Binding(get: { url }, set: { value in
            if url != value { token = "" }
            url = value
        }), prompt: Text("https://server/live/whip"))
        .accessibilityIdentifier("broadcast.whip.url")
        #if os(iOS)
        .keyboardType(.URL)
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        #endif
        if let endpoint = try? WHIPDestination(url: url.trimmingCharacters(in: .whitespacesAndNewlines), token: ""),
           let host = endpoint.url.host() {
            LabeledContent("Server", value: host)
        }
        SecureField("Bearer token", text: $token, prompt: Text("Bearer token (optional)"))
            .accessibilityIdentifier("broadcast.whip.token")
            #if os(iOS)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            #endif
    }
}
