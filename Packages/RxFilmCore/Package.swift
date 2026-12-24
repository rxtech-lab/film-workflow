// swift-tools-version: 6.2
import PackageDescription

let motion: [Target.Dependency] = [
    "FilmCoreProtocol",
    .product(name: "VideoEditorCore", package: "RxVideoEditor"),
    .product(name: "VideoEffectsCore", package: "RxVideoEditor"),
    .product(name: "MotionSwift", package: "MotionSwift"),
    .product(name: "MotionCompiler", package: "MotionSwift"),
]
let package = Package(
    name: "RxFilmCore",
    platforms: [.macOS("26.2")],
    products: [
        .library(name: "FilmCoreProtocol", targets: ["FilmCoreProtocol"]),
        .library(name: "FilmMotionRuntime", targets: ["FilmMotionRuntime"]),
        .library(name: "FilmCore", targets: ["FilmCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/rxtech-lab/RxVideoEditor", .upToNextMinor(from: "0.1.0")),
        .package(path: "../RxFilmTemplates"),
        .package(path: "../RxMLXVideo"),
        .package(url: "https://github.com/rxtech-lab/MotionSwift.git", from: "1.0.0"),
        .package(url: "https://github.com/rxtech-lab/RxAuthSwift", exact: "1.3.1"),
        .package(url: "https://github.com/argmaxinc/WhisperKit", from: "1.1.0"),
    ],
    targets: [
        .target(name: "FilmCoreProtocol"),
        .target(name: "FilmMotionRuntime", dependencies: motion),
        .target(name: "FilmCore", dependencies: motion + [
            "FilmMotionRuntime",
            .product(name: "FilmTemplateKit", package: "RxFilmTemplates"),
            .product(name: "MLXVideoProtocol", package: "RxMLXVideo"),
            .product(name: "RxAuthSwift", package: "RxAuthSwift"),
            .product(name: "WhisperKit", package: "WhisperKit"),
        ], swiftSettings: [.enableUpcomingFeature("BareSlashRegexLiterals"), .define("FILM_CORE"), .defaultIsolation(MainActor.self)]),
        .testTarget(name: "FilmCoreProtocolTests", dependencies: ["FilmCoreProtocol"]),
        .testTarget(name: "FilmCoreTests", dependencies: motion + ["FilmCore", "FilmMotionRuntime"]),
    ],
    swiftLanguageModes: [.v5]
)
