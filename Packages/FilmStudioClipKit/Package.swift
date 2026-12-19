// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FilmStudioClipKit",
    platforms: [.macOS("26.2")],
    products: [.library(name: "FilmStudioClipKit", targets: ["FilmStudioClipKit"])],
    targets: [
        .target(name: "FilmStudioClipKit"),
        .testTarget(name: "FilmStudioClipKitTests", dependencies: ["FilmStudioClipKit"]),
    ]
)
