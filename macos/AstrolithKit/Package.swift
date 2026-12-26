// swift-tools-version: 6.2
// Astrolith: everything but the app's own screens (../Astrolith) lives here, so it
// tests with `swift test` (macOS) and `xcodebuild test` on an iOS simulator.
//
// The app is UIKit, on the Mac through Catalyst: on macOS itself
// AstrolithBlockEditor and AstrolithFiles build empty.
//
// The Rust core comes in through AstrolithRust: run `core/build-apple.sh` first.
// It builds Frameworks/AstrolithRustFFI.xcframework and writes the UniFFI
// bindings to Sources/AstrolithRust/AstrolithRust.swift; both are generated and
// gitignored. The xcframework has slices for macOS and Mac Catalyst, and iOS
// ones only when the Rust iOS targets are installed.
import PackageDescription

let strict: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
    name: "AstrolithKit",
    defaultLocalization: "ru",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        // What the app is made of.
        .library(name: "AstrolithBlockEditor", targets: ["AstrolithBlockEditor", "AstrolithBlocks", "AstrolithFiles", "AstrolithCore", "AstrolithRust"]),
        // What the app and its share extension have in common.
        .library(name: "AstrolithShare", targets: ["AstrolithShare"]),
    ],
    targets: [
        // The Rust core (core/astrolith-ffi) as a static library, with its C header and module map.
        .binaryTarget(name: "AstrolithRustFFI", path: "Frameworks/AstrolithRustFFI.xcframework"),
        // The generated UniFFI bindings over it: Core, Host, Snapshot, and the editor's helpers.
        .target(
            name: "AstrolithRust",
            dependencies: ["AstrolithRustFFI"],
            // What the Rust standard library and the runtime's crates (notify, trash, chrono) call.
            linkerSettings: [
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreServices", .when(platforms: [.macOS, .macCatalyst])),
                .linkedFramework("Foundation"),
                .linkedLibrary("iconv"),
                .linkedLibrary("objc"),
            ]
        ),
        // The Obsidian-flavoured Markdown model: parse (Rust, over AstrolithRust), tasks, properties.
        .target(name: "AstrolithMarkdown", dependencies: ["AstrolithRust"], swiftSettings: strict),
        // Code-block syntax highlighting and TeX → Unicode (Rust, over AstrolithRust).
        .target(name: "AstrolithHighlight", dependencies: ["AstrolithRust"], swiftSettings: strict),
        // Vault locations and folders (iOS), the file presenter, disk helpers,
        // merge, settings, the keymap: Foundation only.
        .target(name: "AstrolithCore", dependencies: ["AstrolithMarkdown"], swiftSettings: strict),
        // The block editor's model (docs/tz-v1.md): a note as blocks, each
        // with its piece of the file; formatted text to and from Markdown;
        // Obsidian's bases. Also the texts of the whole interface, in the
        // languages it has.
        .target(name: "AstrolithBlocks", dependencies: ["AstrolithMarkdown"], resources: [.process("Localizable.xcstrings")], swiftSettings: strict),
        // The block editor's view (UIKit).
        .target(name: "AstrolithBlockEditor", dependencies: ["AstrolithBlocks", "AstrolithHighlight"], swiftSettings: strict),
        // The core's file system and watcher where it can't have its own:
        // iOS and Mac Catalyst.
        .target(name: "AstrolithFiles", dependencies: ["AstrolithRust", "AstrolithCore"], swiftSettings: strict),
        // What other apps share, on its way into the folder: Foundation only.
        .target(name: "AstrolithShare", swiftSettings: strict),
        .testTarget(name: "AstrolithMarkdownTests", dependencies: ["AstrolithMarkdown"]),
        .testTarget(name: "AstrolithHighlightTests", dependencies: ["AstrolithHighlight"]),
        .testTarget(name: "AstrolithCoreTests", dependencies: ["AstrolithCore"]),
        .testTarget(name: "AstrolithBlocksTests", dependencies: ["AstrolithBlocks"]),
        .testTarget(name: "AstrolithShareTests", dependencies: ["AstrolithShare"]),
    ]
)
