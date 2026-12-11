// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Thermo",
    platforms: [.macOS(.v13)],
    targets: [
        // AppleSMC access via IOKit. C because the SMC call takes an exact 80-byte struct.
        .target(name: "SMC", linkerSettings: [.linkedFramework("IOKit")]),
        .executableTarget(
            name: "thermod",
            dependencies: ["SMC"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
