// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "RxFilmTemplates",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FilmTemplateKit", targets: ["FilmTemplateKit"]),
        .library(name: "JSONRenderUI", targets: ["JSONRenderUI"]),
        .library(name: "FilmTemplateUI", targets: ["FilmTemplateUI"]),
    ],
    targets: [
        .target(
            name: "FilmTemplateKit",
            swiftSettings: [.enableUpcomingFeature("MemberImportVisibility")]
        ),
        // A SwiftUI renderer for the json-render spec format. The agent emits a
        // spec, the app renders it; nothing here knows about films.
        .target(
            name: "JSONRenderUI",
            swiftSettings: [
                .defaultIsolation(MainActor.self),
                .enableUpcomingFeature("MemberImportVisibility"),
            ]
        ),
        .target(
            name: "FilmTemplateUI",
            dependencies: ["FilmTemplateKit"],
            swiftSettings: [
                .defaultIsolation(MainActor.self),
                .enableUpcomingFeature("MemberImportVisibility"),
            ]
        ),
        .testTarget(name: "FilmTemplateKitTests", dependencies: ["FilmTemplateKit"]),
        .testTarget(name: "JSONRenderUITests", dependencies: ["JSONRenderUI"]),
    ]
)
