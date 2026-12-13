// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AmplifierMac", platforms: [.macOS("26.0")],
    products: [.executable(name: "Amplifier", targets: ["AmplifierApp"]),
               .executable(name: "AmplifierService", targets: ["AmplifierService"]),
               .executable(name: "AmplifierHostSetup", targets: ["HostSetupApp"]),
               .executable(name: "AmplifierPackageInstaller", targets: ["PackageInstaller"])],
    dependencies: [
        .package(
            url: "https://github.com/sparkle-project/Sparkle",
            exact: "2.10.0"
        )
    ],
    targets: [
        .target(name: "ClientCore"),
        .target(name: "WorkspaceKit", dependencies: ["ClientCore"]),
        .target(name: "HostProcess"),
        .executableTarget(name: "AmplifierService"),
        .target(name: "PackageInstallerKit", dependencies: ["HostSetupKit", "ClientCore", "HostProcess"]),
        .executableTarget(name: "PackageInstaller", dependencies: ["PackageInstallerKit"]),
        .target(name: "HostSetupKit", dependencies: ["ClientCore", "HostProcess"]),
        .executableTarget(name: "HostSetupApp", dependencies: ["HostSetupKit", "ClientCore"]),
        .executableTarget(name: "AmplifierApp", dependencies: ["ClientCore", "HostSetupKit", "PackageInstallerKit", "WorkspaceKit", .product(name: "Sparkle", package: "Sparkle", condition: .when(platforms: [.macOS]))],
                          resources: [.copy("Resources")],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"], .when(platforms: [.macOS]))]),
        .testTarget(name: "ClientCoreTests", dependencies: ["ClientCore"]),
        .testTarget(name: "WorkspaceKitTests", dependencies: ["WorkspaceKit", "ClientCore"]),
        .testTarget(name: "HostSetupKitTests", dependencies: ["HostSetupKit", "ClientCore"]),
        .testTarget(name: "PackageInstallerKitTests", dependencies: ["PackageInstallerKit", "ClientCore"], resources: [.copy("Fixtures")])
    ])
