// swift-tools-version:5.9
import PackageDescription

// SwiftPM links executables with clang `--sysroot <SDK>`, but with Xcode 27.0 and Swift 6.4,
// clang derives the linker's `-platform_version` SDK from `-isysroot` or the `SDKROOT`
// environment variable, not `--sysroot`, falling back to the deployment target (`sdk 13.0` when measured on 23 Sep 2026).
// macOS gates the modern UI design (Liquid Glass popovers, glass button bezels) on the linked
// SDK field in `LC_BUILD_VERSION`, so a plain SwiftPM link draws in the legacy design.
//
// Passing `-isysroot` via `-Xclang-linker` restores the true SDK version at link time.
// The SDK path is extracted from `Context.environment["SDKROOT"]`. The `/usr/bin/swift` xcrun shim
// is the route this build relies on, because it always sets `SDKROOT`. A route that does not
// supply `SDKROOT` (for example, the toolchain's `swift` called by path with nothing set) omits
// the flag, which is required because a placeholder path causes clang to warn and fall back to 13.0 (the deployment target then)
// anyway; `build.sh`'s SDK check then catches it loudly.
//
// Measured 23 Sep 2026, `scratch/sdk-link-time-2026-09-23/MEASUREMENTS.md`.
//
// Rejected alternatives:
// - `$(SDKROOT)` inside `unsafeFlags`: rejected by the SwiftPM manifest parser.
// - Hardcoded `-platform_version macos 14.0 27.0`: silently goes stale on the next Xcode release.
let linkedSDK: [LinkerSetting] = Context.environment["SDKROOT"].map {
    [.unsafeFlags(["-Xclang-linker", "-isysroot", "-Xclang-linker", $0])]
} ?? []

let package = Package(
    name: "quota-finch",
    platforms: [.macOS(.v14)],
    targets: [
        // All logic lives here so it can be imported by tests. The executable is a
        // thin shell — an executable target with top-level code cannot be tested.
        .target(name: "UsageBarCore", path: "Sources/UsageBarCore"),
        .executableTarget(
            name: "usage-bar-renderer",
            dependencies: [
                "UsageBarCore",
                "UsageBarDomain",
                "UsageBarProviders",
                "UsageBarRuntime"
            ],
            path: "Sources/usage-bar-renderer",
            linkerSettings: linkedSDK
        ),
        .executableTarget(
            name: "quota-finch",
            dependencies: ["UsageBarRuntime"],
            path: "Sources/quota-finch",
            linkerSettings: linkedSDK
        ),
        // The new multi-provider layering. UsageBarCore above is the old
        // Claude-only implementation and stays running until the composition
        // root is routed across — see the spec's deletion order.
        .target(
            name: "UsageBarDomain",
            path: "Sources/UsageBarDomain",
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
        .target(
            name: "UsageBarProviders",
            dependencies: ["UsageBarDomain"],
            path: "Sources/UsageBarProviders",
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
        .target(
            name: "CZstd",
            path: "Sources/CZstd",
            exclude: ["LICENSE", "README.md"]
        ),
        .target(
            name: "UsageBarRuntime",
            dependencies: ["UsageBarDomain", "UsageBarProviders", "CZstd"],
            path: "Sources/UsageBarRuntime",
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
        .target(
            name: "UsageBarClaudeDesktopHelperSupport",
            dependencies: [
                "UsageBarDomain",
                "UsageBarProviders",
                "UsageBarRuntime",
            ],
            path: "Sources/UsageBarClaudeDesktopHelperSupport",
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
        .executableTarget(
            name: "claude-desktop-helper",
            dependencies: [
                "UsageBarClaudeDesktopHelperSupport",
            ],
            path: "Sources/claude-desktop-helper",
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")],
            linkerSettings: linkedSDK
        ),
        .testTarget(
            name: "UsageBarCoreTests",
            dependencies: ["UsageBarCore"],
            path: "Tests/UsageBarCoreTests"
        ),
        .testTarget(
            name: "UsageBarDomainTests",
            dependencies: ["UsageBarDomain", "UsageBarProviders", "UsageBarRuntime"],
            path: "Tests/UsageBarDomainTests"
        ),
        .testTarget(
            name: "UsageBarClaudeDesktopHelperSupportTests",
            dependencies: [
                "UsageBarDomain",
                "UsageBarProviders",
                "UsageBarRuntime",
                "UsageBarClaudeDesktopHelperSupport",
            ],
            path: "Tests/UsageBarClaudeDesktopHelperSupportTests"
        ),
    ]
)
