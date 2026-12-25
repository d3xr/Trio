// swift-tools-version:5.9
// Trio++ CGM module. On Apple platforms it has no dependencies; Xcode links its
// products into the Trio target. On Linux, small shims stand in for Apple
// frameworks so that the imported drivers compile and run in unit tests.
import PackageDescription

#if os(Linux)
let shimNames = ["CoreBluetooth", "CommonCrypto", "Security", "os", "CryptoKit"]
let platformDependencies: [Package.Dependency] = [
    .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.12.3")
]
let shimTargets: [Target] = [
    .target(name: "CoreBluetooth", path: "LinuxShims/CoreBluetooth"),
    .target(name: "os", path: "LinuxShims/os"),
    .target(name: "Security", path: "LinuxShims/Security"),
    .target(name: "CryptoKit", dependencies: [.product(name: "Crypto", package: "swift-crypto")], path: "LinuxShims/CryptoKit"),
    .target(name: "CommonCrypto", dependencies: [
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "_CryptoExtras", package: "swift-crypto")
    ], path: "LinuxShims/CommonCrypto")
]
let shimDependencies: [Target.Dependency] = shimNames.map { .target(name: $0) }
#else
let platformDependencies: [Package.Dependency] = []
let shimTargets: [Target] = []
let shimDependencies: [Target.Dependency] = []
#endif

let package = Package(
    name: "TrioPlusCGM",
    platforms: [.iOS("17.6"), .macOS("14.0")],
    products: [
        .library(name: "TrioPlusCGMCore", targets: ["TrioPlusCGMCore"]),
        .library(name: "XDripDrivers", targets: ["XDripDrivers"])
    ],
    dependencies: platformDependencies,
    targets: shimTargets + [
        .target(name: "TrioPlusCGMCore"),
        .target(
            name: "XDripDrivers",
            dependencies: ["TrioPlusCGMCore"] + shimDependencies,
            exclude: [
                // NFC wake needs a CoreNFC entitlement and is not offered by Trio++.
                "Vendor/Ottai/Core/OttaiNFCWake.swift"
            ]
        ),
        .testTarget(name: "TrioPlusCGMCoreTests", dependencies: ["TrioPlusCGMCore"]),
        .testTarget(name: "XDripDriversTests", dependencies: ["XDripDrivers", "TrioPlusCGMCore"] + shimDependencies)
    ]
)
