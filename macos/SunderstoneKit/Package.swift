// swift-tools-version: 6.2
// Sunderstone: everything but the app's own screens (../Sunderstone) lives here, so it
// tests with `swift test` (macOS) and `xcodebuild test` on an iOS simulator.
//
// The app is UIKit, on the Mac through Catalyst: on macOS itself
// SunderstoneBlockEditor and SunderstoneFiles build empty.
//
// The Rust core comes in through SunderstoneRust: run `core/build-apple.sh` first.
// It builds Frameworks/SunderstoneRustFFI.xcframework and writes the UniFFI
// bindings to Sources/SunderstoneRust/SunderstoneRust.swift; both are generated and
// gitignored. The xcframework has slices for macOS and Mac Catalyst, and iOS
// ones only when the Rust iOS targets are installed.
import PackageDescription

let strict: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
    name: "SunderstoneKit",
    defaultLocalization: "ru",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        // What the app is made of.
        .library(name: "SunderstoneBlockEditor", targets: ["SunderstoneBlockEditor", "SunderstoneBlocks", "SunderstoneFiles", "SunderstoneCore", "SunderstoneRust"]),
        // What the app and its share extension have in common.
        .library(name: "SunderstoneShare", targets: ["SunderstoneShare"]),
    ],
    targets: [
        // The Rust core (core/sunderstone-ffi) as a static library, with its C header and module map.
        .binaryTarget(name: "SunderstoneRustFFI", path: "Frameworks/SunderstoneRustFFI.xcframework"),
        // The generated UniFFI bindings over it: Core, Host, Snapshot, and the editor's helpers.
        .target(
            name: "SunderstoneRust",
            dependencies: ["SunderstoneRustFFI"],
            // What the Rust standard library and the runtime's crates (notify, trash, chrono) call.
            linkerSettings: [
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreServices", .when(platforms: [.macOS, .macCatalyst])),
                .linkedFramework("Foundation"),
                .linkedLibrary("iconv"),
                .linkedLibrary("objc"),
            ]
        ),
        // The Obsidian-flavoured Markdown model: parse (Rust, over SunderstoneRust), tasks, properties.
        .target(name: "SunderstoneMarkdown", dependencies: ["SunderstoneRust"], swiftSettings: strict),
        // Code-block syntax highlighting and TeX → Unicode (Rust, over SunderstoneRust).
        .target(name: "SunderstoneHighlight", dependencies: ["SunderstoneRust"], swiftSettings: strict),
        // Vault locations and folders (iOS), the file presenter, disk helpers,
        // merge, settings, the keymap: Foundation only.
        .target(name: "SunderstoneCore", dependencies: ["SunderstoneMarkdown"], swiftSettings: strict),
        // The block editor's model (docs/tz-v1.md): a note as blocks, each
        // with its piece of the file; formatted text to and from Markdown;
        // Obsidian's bases. Also the texts of the whole interface, in the
        // languages it has.
        .target(name: "SunderstoneBlocks", dependencies: ["SunderstoneMarkdown"], resources: [.process("Localizable.xcstrings")], swiftSettings: strict),
        // The block editor's view (UIKit).
        .target(name: "SunderstoneBlockEditor", dependencies: ["SunderstoneBlocks", "SunderstoneHighlight"], swiftSettings: strict),
        // The core's file system and watcher where it can't have its own:
        // iOS and Mac Catalyst.
        .target(name: "SunderstoneFiles", dependencies: ["SunderstoneRust", "SunderstoneCore"], swiftSettings: strict),
        // What other apps share, on its way into the folder: Foundation only.
        .target(name: "SunderstoneShare", swiftSettings: strict),
        .testTarget(name: "SunderstoneMarkdownTests", dependencies: ["SunderstoneMarkdown"]),
        .testTarget(name: "SunderstoneHighlightTests", dependencies: ["SunderstoneHighlight"]),
        .testTarget(name: "SunderstoneCoreTests", dependencies: ["SunderstoneCore"]),
        .testTarget(name: "SunderstoneBlocksTests", dependencies: ["SunderstoneBlocks"]),
        .testTarget(name: "SunderstoneShareTests", dependencies: ["SunderstoneShare"]),
    ]
)
