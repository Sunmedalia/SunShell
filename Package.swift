// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SunShell",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TaskShellCore", targets: ["TaskShellCore"]),
        .executable(name: "SunShell", targets: ["TaskShellApp"]),
        .executable(name: "SunShellAskPass", targets: ["TaskShellAskPass"])
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.15.0"),
        .package(url: "https://github.com/orlandos-nl/Citadel.git", exact: "0.12.1"),
        .package(url: "https://github.com/Wellz26/swift-nio-ssh.git", exact: "0.3.6"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.101.2"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1")
    ],
    targets: [
        .target(name: "TaskShellCore"),
        .target(
            name: "TaskShellCitadel",
            dependencies: [
                "TaskShellCore",
                .product(name: "Citadel", package: "Citadel"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto")
            ]
        ),
        .executableTarget(
            name: "TaskShellApp",
            dependencies: ["TaskShellCore", "TaskShellCitadel", .product(name: "SwiftTerm", package: "SwiftTerm")],
            resources: [.process("Resources")]
        ),
        .executableTarget(name: "TaskShellAskPass", dependencies: ["TaskShellCore"]),
        .testTarget(name: "TaskShellCoreTests", dependencies: ["TaskShellCore", "TaskShellCitadel"]),
        .testTarget(name: "TaskShellAppTests", dependencies: ["TaskShellApp", "TaskShellCore"])
    ]
)
