// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "mTerm",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "mTerm", targets: ["mTerm"]),
    ],
    dependencies: [
        // Fork of SwiftTerm with reflow made per-terminal configurable (off for
        // shell prompts, on for foreground programs), deferrable child PTY
        // resizes, configurable foreground/highlight colors for OSC 8 links,
        // manual selections that survive output while mouse tracking is off,
        // a saved cursor that survives lowering the scrollback limit,
        // Sixel/iTerm2 images that erasing or printing over their cells removes,
        // and adopting/releasing a PTY forked by the session host plus the
        // terminal-mode accessors its screen snapshots need.
        // The pinned revision is the tip of the fork's `mterm` branch. See the
        // dependency notes in CLAUDE.md before updating it.
        .package(url: "https://github.com/luanzt/SwiftTerm.git",
                 revision: "2e6e67d3aad895fcb6988dc4cfb30b41ea90cad6"),
        .package(url: "https://github.com/sparkle-project/Sparkle",
                 exact: "2.9.4"),
    ],
    targets: [
        .executableTarget(
            name: "mTerm",
            dependencies: [
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                .product(name: "Sparkle", package: "Sparkle"),
                "MTermSessionHost",
            ],
            // The Nerd Font that sidebar text falls back to (SidebarFont).
            resources: [.copy("Resources/JetBrainsMonoNerdFontMono-Regular.ttf")]),
        // Links the helper library so app-level tests can run a session helper
        // in-process on a temporary socket.
        .testTarget(name: "mTermTests", dependencies: ["mTerm", "MTermSessionHost"]),
        // The PTY-owning session helper: forks shells, keeps their master
        // descriptors while the app is closed, and hands them back over a
        // Unix socket. The library holds everything; the executable is thin.
        .target(
            name: "MTermSessionHost",
            dependencies: [
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ]),
        .executableTarget(
            name: "mterm-session-host",
            dependencies: ["MTermSessionHost"]),
        // Depends on the executable so its launcher test can start the real
        // helper binary from the build directory.
        .testTarget(
            name: "MTermSessionHostTests",
            dependencies: ["MTermSessionHost", "mterm-session-host"]),
    ])
