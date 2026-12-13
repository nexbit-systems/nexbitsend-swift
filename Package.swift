// swift-tools-version:5.9
// Nexbit Send for iOS, macOS and server-side Swift on Linux. No dependencies.
import PackageDescription

let package = Package(
    name: "NexbitSend",
    platforms: [.iOS(.v15), .macOS(.v12), .tvOS(.v15), .watchOS(.v8)],
    products: [
        .library(name: "NexbitSend", targets: ["NexbitSend"]),
    ],
    targets: [
        .target(name: "NexbitSend"),
        .testTarget(name: "NexbitSendTests", dependencies: ["NexbitSend"]),
    ]
)
