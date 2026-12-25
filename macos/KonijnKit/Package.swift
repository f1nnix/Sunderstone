// swift-tools-version: 6.2
// Konijn: everything but the app's own screens (../Blocks) lives here, so it
// tests with `swift test` (macOS) and `xcodebuild test` on an iOS simulator.
//
// The app is UIKit, on the Mac through Catalyst: on macOS itself
// KonijnBlockEditor and KonijnFiles build empty.
//
// The Rust core comes in through KonijnRust: run `core/build-apple.sh` first.
// It builds Frameworks/KonijnRustFFI.xcframework and writes the UniFFI
// bindings to Sources/KonijnRust/KonijnRust.swift; both are generated and
// gitignored. The xcframework has slices for macOS and Mac Catalyst, and iOS
// ones only when the Rust iOS targets are installed.
import PackageDescription

let strict: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
    name: "KonijnKit",
    defaultLocalization: "ru",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        // What the app is made of.
        .library(name: "KonijnBlockEditor", targets: ["KonijnBlockEditor", "KonijnBlocks", "KonijnFiles", "KonijnCore", "KonijnRust"]),
    ],
    targets: [
        // The Rust core (core/konijn-ffi) as a static library, with its C header and module map.
        .binaryTarget(name: "KonijnRustFFI", path: "Frameworks/KonijnRustFFI.xcframework"),
        // The generated UniFFI bindings over it: Core, Host, Snapshot, and the editor's helpers.
        .target(
            name: "KonijnRust",
            dependencies: ["KonijnRustFFI"],
            // What the Rust standard library and the runtime's crates (notify, trash, chrono) call.
            linkerSettings: [
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreServices", .when(platforms: [.macOS, .macCatalyst])),
                .linkedFramework("Foundation"),
                .linkedLibrary("iconv"),
                .linkedLibrary("objc"),
            ]
        ),
        // The Obsidian-flavoured Markdown model: parse (Rust, over KonijnRust), tasks, properties.
        .target(name: "KonijnMarkdown", dependencies: ["KonijnRust"], swiftSettings: strict),
        // Code-block syntax highlighting and TeX → Unicode (Rust, over KonijnRust).
        .target(name: "KonijnHighlight", dependencies: ["KonijnRust"], swiftSettings: strict),
        // Vault locations and folders (iOS), the file presenter, disk helpers,
        // merge, settings, the keymap: Foundation only.
        .target(name: "KonijnCore", dependencies: ["KonijnMarkdown"], swiftSettings: strict),
        // The block editor's model (docs/tz-v1.md): a note as blocks, each
        // with its piece of the file; formatted text to and from Markdown;
        // Obsidian's bases. Also the texts of the whole interface, in the
        // languages it has.
        .target(name: "KonijnBlocks", dependencies: ["KonijnMarkdown"], resources: [.process("Localizable.xcstrings")], swiftSettings: strict),
        // The block editor's view (UIKit).
        .target(name: "KonijnBlockEditor", dependencies: ["KonijnBlocks", "KonijnHighlight"], swiftSettings: strict),
        // The core's file system and watcher where it can't have its own:
        // iOS and Mac Catalyst.
        .target(name: "KonijnFiles", dependencies: ["KonijnRust", "KonijnCore"], swiftSettings: strict),
        .testTarget(name: "KonijnMarkdownTests", dependencies: ["KonijnMarkdown"]),
        .testTarget(name: "KonijnHighlightTests", dependencies: ["KonijnHighlight"]),
        .testTarget(name: "KonijnCoreTests", dependencies: ["KonijnCore"]),
        .testTarget(name: "KonijnBlocksTests", dependencies: ["KonijnBlocks"]),
    ]
)
