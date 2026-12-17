// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "wahtsapp-fast",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "wahtsapp-fast", targets: ["WhatsAppFast"])],
    targets: [
        .executableTarget(name: "WhatsAppFast"),
        .testTarget(name: "WhatsAppFastTests", dependencies: ["WhatsAppFast"])
    ]
)
