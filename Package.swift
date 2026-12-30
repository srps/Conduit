// swift-tools-version: 6.4
import PackageDescription

let nioProducts: [Target.Dependency] = [
    .product(name: "NIOCore", package: "swift-nio"),
    .product(name: "NIOPosix", package: "swift-nio"),
    .product(name: "NIOHTTP1", package: "swift-nio"),
    .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
]

let package = Package(
    name: "Conduit",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        // ProxyKernel is intentionally not a published library product: it has no
        // `public` API surface and is consumed only within this package. It will be
        // promoted to a library product if/when a stable external API is offered.
        .executable(name: "Conduit", targets: ["Conduit"]),
        .executable(name: "ConduitDaemon", targets: ["ConduitDaemon"]),
        .executable(name: "ConduitHelper", targets: ["ConduitHelper"]),
        .executable(name: "pm-proxy", targets: ["pm-proxy"]),
        .executable(name: "pm-dns", targets: ["pm-dns"]),
        .executable(name: "pm-tunnel", targets: ["pm-tunnel"]),
        .executable(name: "pm-sim", targets: ["pm-sim"]),
        .executable(name: "pmctl", targets: ["pmctl"]),
        .executable(name: "ConduitUpdater", targets: ["ConduitUpdater"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.1"),
        // Only `ConduitUpdater` links it; see `UpdaterContract` for why Sparkle
        // stays out of the app process (#111).
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.11.1"),
    ],
    targets: [
        .target(
            name: "ConduitShared",
            path: "Sources/ConduitShared",
            exclude: ["AGENTS.md"]
        ),
        // Foundation-only typed runtime events (decision 0013). Not a kernel
        // type: the control wire projects these values without importing the
        // kernel, and the kernel's `RuntimeEvent` carries them.
        .target(
            name: "RuntimeEvents",
            path: "Sources/RuntimeEvents"
        ),
        // `ProxyKernel` is the portable, Apple-framework-free core; per-pillar
        // code lives in `ProxyAuth` / `ProxyPAC` / `PlatformMac`, and
        // cross-target protocols in `Sources/ProxyKernel/Abstractions/`. The
        // dependency graph is documented in `docs/design-module-split.md`.
        //
        // `ConduitShared` and `RuntimeEvents` are the first-party dependencies.
        // `ConduitShared` is there for `DomainNameSyntax` — the single
        // domain-name grammar, which the config boundary and the helper's input
        // validation both have to agree on. `ConduitShared` has no dependencies
        // of its own, so this adds no cycle and no framework. The inverse would
        // have dragged NIO into the root-privileged helper. `RuntimeEvents` has
        // no dependencies either. Wire-contract *types* still stay out of the
        // kernel — that is `ProxyControlBridge`'s job and it is unchanged.
        .target(
            name: "ProxyKernel",
            dependencies: nioProducts + ["ConduitShared", "RuntimeEvents"],
            path: "Sources/ProxyKernel",
            exclude: ["AGENTS.md"],
            resources: [.process("Resources")]
        ),
        .target(
            name: "ProxyControlBridge",
            dependencies: ["ProxyKernel", "ConduitShared", "RuntimeEvents"],
            path: "Sources/ProxyControlBridge"
        ),
        .target(
            name: "ProxyAuth",
            dependencies: ["ProxyKernel"],
            path: "Sources/ProxyAuth",
            exclude: ["AGENTS.md"]
        ),
        .target(
            name: "ProxyPAC",
            dependencies: ["ProxyKernel"],
            path: "Sources/ProxyPAC"
        ),
        // The helper's 0049 policy without its SystemConfiguration session, shared by
        // ConduitHelper, PlatformMac's FakeMachine and pm-sim. The kernel never imports it.
        .target(
            name: "HelperSupport",
            dependencies: ["ConduitShared", "ProxyKernel"],
            path: "Sources/HelperSupport",
            exclude: ["AGENTS.md"]
        ),
        .target(
            name: "PlatformMac",
            dependencies: ["ProxyKernel", "ConduitShared", "RuntimeEvents", "HelperSupport"],
            path: "Sources/PlatformMac",
            exclude: ["AGENTS.md"]
        ),
        // The shared runtime host (decisions 0013 and 0031). The app hosts it in
        // process over its framed clients; ConduitDaemon, the tests and `pm-sim`
        // depend on it too; the updater must not. `pm-sim` uses it only for
        // headless actual-host scenarios with explicitly injected effects and
        // owned scratch state (decision 0033).
        .target(
            name: "ConduitControl",
            dependencies: ["ProxyKernel", "ProxyControlBridge", "ConduitShared", "RuntimeEvents"],
            path: "Sources/ConduitControl",
            exclude: ["AGENTS.md"]
        ),
        .target(
            name: "ConduitRuntime",
            dependencies: ["ConduitControl", "ProxyKernel", "ProxyControlBridge", "ProxyAuth", "ProxyPAC", "PlatformMac", "ConduitShared", "RuntimeEvents", .product(name: "NIOConcurrencyHelpers", package: "swift-nio")],
            path: "Sources/ConduitRuntime",
            exclude: ["AGENTS.md"]
        ),
        .executableTarget(
            name: "Conduit",
            dependencies: ["ConduitControl", "ConduitRuntime", "ProxyKernel", "ProxyControlBridge", "ProxyAuth", "ProxyPAC", "PlatformMac", "ConduitShared", "RuntimeEvents"],
            path: "Sources/Conduit",
            exclude: ["AGENTS.md"]
        ),
        .executableTarget(
            name: "pm-dns",
            dependencies: ["ProxyKernel"],
            path: "Sources/pm-dns"
        ),
        // Nested in Conduit.app by bundle-app.sh with Sparkle.framework in its
        // own Contents/Frameworks, hence the rpath.
        .executableTarget(
            name: "ConduitUpdater",
            dependencies: ["ConduitShared", "PlatformMac", .product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/ConduitUpdater",
            exclude: ["AGENTS.md"],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .executableTarget(
            name: "pm-proxy",
            dependencies: ["ConduitControl", "ProxyKernel", "ProxyControlBridge", "ProxyAuth", "ProxyPAC", "ConduitShared"],
            path: "Sources/pm-proxy"
        ),
        .executableTarget(
            name: "ConduitDaemon",
            dependencies: ["ConduitRuntime", "ProxyKernel", "ProxyControlBridge", "ProxyAuth", "ProxyPAC", "PlatformMac", "ConduitShared", "RuntimeEvents", .product(name: "NIOConcurrencyHelpers", package: "swift-nio")],
            path: "Sources/ConduitDaemon",
            exclude: ["AGENTS.md"]
        ),
        .executableTarget(
            name: "pm-sim",
            dependencies: ["ProxyKernel", "ProxyAuth", "ProxyPAC", "ProxyControlBridge", "ConduitShared", "PlatformMac", "RuntimeEvents", "ConduitControl", "ConduitRuntime", "HelperSupport"] + nioProducts,
            path: "Sources/pm-sim"
        ),
        .executableTarget(
            name: "pm-tunnel",
            dependencies: ["ProxyKernel", "ProxyAuth"],
            path: "Sources/pm-tunnel"
        ),
        .executableTarget(
            name: "pmctl",
            dependencies: ["ConduitShared"],
            path: "Sources/pmctl"
        ),
        .executableTarget(
            name: "pm-vpn-check",
            dependencies: [
                "ConduitShared",
                "ProxyKernel",
                "PlatformMac",
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
            ],
            path: "Sources/pm-vpn-check"
        ),
        .executableTarget(
            name: "pm-auth-check",
            path: "Sources/pm-auth-check"
        ),
        .executableTarget(
            name: "pm-tls-check",
            dependencies: ["PlatformMac"],
            path: "Sources/pm-tls-check"
        ),
        .executableTarget(
            name: "ConduitHelper",
            dependencies: ["ConduitShared", "ProxyKernel", "HelperSupport"],
            path: "Sources/ConduitHelper",
            exclude: ["AGENTS.md"]
        ),
        .testTarget(
            name: "ConduitTests",
            dependencies: [
                "Conduit",
                "ProxyKernel",
                "ProxyControlBridge",
                "ProxyAuth",
                "ProxyPAC",
                "PlatformMac",
                "ConduitShared",
                "HelperSupport",
                "RuntimeEvents",
                "ConduitDaemon",
                "ConduitControl",
                "ConduitRuntime",
                "pm-vpn-check",
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ],
            path: "Tests/ConduitTests"
        ),
    ]
)
