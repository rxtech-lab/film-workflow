// swift-tools-version: 6.2
import PackageDescription

// Local video generation on Apple silicon.
//
// - MLXVideoProtocol: the JSON-lines contract between Film Studio and its
//   MLXVideoWorker helper. Foundation only, so the app links it without MLX.
// - WanMLX: a Swift port of the Wan 2.1 text-to-video pipeline from
//   ml-explore/mlx-examples (video/wan2.1 @ 796f5b5), loading the original
//   Hugging Face checkpoints directly.
let package = Package(
    name: "RxMLXVideo",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "MLXVideoProtocol", targets: ["MLXVideoProtocol"]),
        .library(name: "WanMLX", targets: ["WanMLX"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.33.1"),
    ],
    targets: [
        .target(name: "MLXVideoProtocol"),
        .target(
            name: "WanMLX",
            dependencies: [
                "MLXVideoProtocol",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "MLXRandom", package: "mlx-swift"),
                .product(name: "MLXFast", package: "mlx-swift"),
            ]
        ),
        .testTarget(name: "MLXVideoProtocolTests", dependencies: ["MLXVideoProtocol"]),
        .testTarget(name: "WanMLXTests", dependencies: ["WanMLX"], resources: [.copy("Fixtures")]),
    ]
)
