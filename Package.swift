// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "wahtsapp-lite",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "wahtsapp-lite", targets: ["WhatsAppLite"])],
    targets: [
        .executableTarget(name: "WhatsAppLite"),
        .testTarget(name: "WhatsAppLiteTests", dependencies: ["WhatsAppLite"])
    ]
)
