import ExtensionFoundation
import Foundation
import RxCodeExtensionSDK

@main struct FlowcyCutExtension: AppExtension {
    var configuration: some AppExtensionConfiguration {
        ExtensionService.configuration(scenes: [], test: Self.runTest, fetchUsage: nil, modelAdapter: nil, tool: PlanVideoProvider.handle)
    }

    static func runTest(_ input: String) -> String {
        guard input == "plan-video" else { return "Unknown section" }
        return "Plan Video · Technical / Editorial / Product walkthrough · Generate Video requires host approval"
    }
}
