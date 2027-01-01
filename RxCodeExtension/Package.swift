// swift-tools-version: 6.2
import PackageDescription
import Foundation

let rxcode = ProcessInfo.processInfo.environment["RXCODE_ROOT"] ?? "../../RxCode"
let package = Package(
    name: "FlowcyCutAcceptance",
    platforms: [.macOS("26.2")],
    dependencies: [.package(name: "RxCode", path: rxcode + "/Packages")],
    targets: [
        .testTarget(name: "FlowcyCutAcceptanceTests", dependencies: [
            .product(name: "RxCodeCore", package: "RxCode"),
            .product(name: "RxCodeExtensionSDK", package: "RxCode"),
            .product(name: "RxCodeExtensionBuild", package: "RxCode"),
            .product(name: "RxCodeExtensionDistribution", package: "RxCode"),
        ], path: ".", exclude: ["Extension.swift", "Fixture", "Resources", "README.md", "extension.json",
                               "motion-revision", "portable-renderer.patch", "RELEASE.md"], sources: ["Sources", "Tests"])
    ]
)
