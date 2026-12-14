// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "KrakenWireSmoke",
    platforms: [.macOS(.v14)],
    dependencies: [.package(url: "https://github.com/apple/swift-protobuf.git", exact: "1.43.0")],
    targets: [
        .executableTarget(
            name: "KrakenWireSmoke",
            dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")],
            path: ".",
            exclude: [
                "Kraken.xcodeproj", "Kraken/AttachmentCamera.swift", "Kraken/ChatControls.swift",
                "Kraken/Info.plist", "Kraken/KrakenApp.swift", "Kraken/Resources", "Tests/smoke.sh", "Tests/LeaseSchedule.swift",
            ],
            sources: [
                "Kraken/ChatCatalog.swift", "Kraken/KrakenWire.swift", "Kraken/Transcript.swift",
                "Kraken/KrakenAuth.swift", "Kraken/KrakenStore.swift", "Kraken/OwnerTicket.swift",
                "Kraken/frame.pb.swift", "Kraken/WorkspaceLease.swift", "Tests/WireSmoke.swift",
            ],
            swiftSettings: [.define("KRAKEN_WIRE_SMOKE")]
        )
    ]
)
