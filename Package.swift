// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TaskShell",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TaskShellCore", targets: ["TaskShellCore"]),
        .executable(name: "TaskShell", targets: ["TaskShellApp"]),
        .executable(name: "TaskShellAskPass", targets: ["TaskShellAskPass"])
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.14.0"),
        .package(url: "https://github.com/orlandos-nl/Citadel.git", exact: "0.12.1")
    ],
    targets: [
        .target(name: "TaskShellCore"),
        .target(
            name: "TaskShellCitadel",
            dependencies: ["TaskShellCore", .product(name: "Citadel", package: "Citadel")]
        ),
        .executableTarget(
            name: "TaskShellApp",
            dependencies: ["TaskShellCore", "TaskShellCitadel", .product(name: "SwiftTerm", package: "SwiftTerm")],
            resources: [.process("Resources")]
        ),
        .executableTarget(name: "TaskShellAskPass", dependencies: ["TaskShellCore"]),
        .testTarget(name: "TaskShellCoreTests", dependencies: ["TaskShellCore"])
    ]
)
