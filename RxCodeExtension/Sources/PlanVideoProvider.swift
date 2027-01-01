import Foundation
import RxCodeExtensionSDK

/// Only opaque host-issued identifiers cross the process boundary. A reply
/// acknowledges work immediately, even if the picker or job lasts minutes.
enum PlanVideoProvider {
    static func handle(_ name: String, _ arguments: [String: String], _ host: RxCodeHost) async throws -> String {
        guard let value = arguments["id"], let id = UUID(uuidString: value) else {
            throw ExtensionCallError.invalidRequest
        }
        let result: PlanReply
        switch name {
        case "planVideo.pick":
            result = try await host.ui.showModelPicker(section: id)
        case "planVideo.selected":
            result = try await host.ui.selection(id)
        case "planVideo.start":
            result = try await host.agents.startJob(approval: id)
        case "planVideo.speech":
            guard let index = arguments["scene"].flatMap(Int.init) else { throw ExtensionCallError.invalidRequest }
            let provider = RxCodeFlowcyProvider(host: host)
            guard case .job(let approved, _) = try await provider.generateSpeech(
                .init(job: id, scene: index, text: "", voice: "", language: "")
            ) else { throw ExtensionCallError.invalidRequest }
            result = .pending(approved)
        case "planVideo.status":
            result = try await host.agents.jobStatus(id)
        default:
            throw ExtensionCallError.invalidRequest
        }
        return String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
    }
}
