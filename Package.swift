// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "whatsapp-fast",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "whatsapp-fast", targets: ["WhatsAppFast"])],
    targets: [
        .executableTarget(name: "WhatsAppFast"),
        .testTarget(name: "WhatsAppFastTests", dependencies: ["WhatsAppFast"])
    ]
)
