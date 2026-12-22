// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KestrelRemoteDaemon",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "kestrel-remote", targets: ["kestrel-remote"])
    ],
    dependencies: [
        .package(path: "../KestrelEngine")
    ],
    targets: [
        .executableTarget(
            name: "kestrel-remote",
            dependencies: [
                .product(name: "KestrelRemoteProto", package: "KestrelEngine"),
                .product(name: "KestrelSearch", package: "KestrelEngine"),
                .product(name: "KestrelBuffer", package: "KestrelEngine"),
                .product(name: "KestrelRemote", package: "KestrelEngine"),
            ],
            path: "Sources/kestrel-remote"
        ),
        .testTarget(
            name: "KestrelRemoteDaemonTests",
            dependencies: [
                "kestrel-remote",
                .product(name: "KestrelRemoteProto", package: "KestrelEngine"),
                .product(name: "KestrelRemote", package: "KestrelEngine"),
            ],
            path: "Tests/KestrelRemoteDaemonTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
