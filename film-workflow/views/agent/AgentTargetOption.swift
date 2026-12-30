import Foundation
/// One library item the agent can be pointed at, and the `@kind:name` token
/// that names it in the composer. The kind is spelled the way the library
/// spells it (`narration`, `image`), not the way the target enum does.
struct AgentTargetOption: Identifiable, Hashable {
    let kind: AgentTargetKind
    let projectUUID: UUID
    let name: String

    var id: String { "\(kindName):\(projectUUID.uuidString)" }
    var kindName: String { kind.footageKind?.rawValue ?? kind.rawValue }
    var token: String { "@\(kindName):\(name)" }
}
