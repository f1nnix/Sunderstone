// swift-tools-version: 6.2
// Konijn: everything but the app bundles lives here, so it builds and tests
// with `swift build` / `swift test` (macOS) and `xcodebuild test` on an iOS
// simulator. The Xcode project only wraps KonijnUI into Konijn.app.
//
// On iOS, KonijnUI and the AppKit half of KonijnEditor (EditorController,
// the AppKit text view) build empty (`#if os(macOS)`); KonijnMobileUI and
// the UIKit half (KonijnEditor/UIKit) build empty on macOS.
//
// Both apps run on the Rust core (KonijnUI on the Mac, KonijnMobileUI on
// iOS): the Swift sync, plugins and Dataview are gone (agents do the
// integrations now).
//
// The Rust core comes in through KonijnRust: run `core/build-apple.sh` first
// (macos/script/*.sh do). It builds Frameworks/KonijnRustFFI.xcframework and
// writes the UniFFI bindings to Sources/KonijnRust/KonijnRust.swift; both are
// generated and gitignored. The xcframework has a macOS slice, and iOS ones
// only when the Rust iOS targets are installed.
import PackageDescription

let strict: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
    name: "KonijnKit",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "KonijnUI", targets: ["KonijnUI"]),
        .library(name: "KonijnIntents", targets: ["KonijnIntents"]),
        .library(name: "KonijnMobileUI", targets: ["KonijnMobileUI"]),
    ],
    targets: [
        // The Rust core (core/konijn-ffi) as a static library, with its C header and module map.
        .binaryTarget(name: "KonijnRustFFI", path: "Frameworks/KonijnRustFFI.xcframework"),
        // The generated UniFFI bindings over it: Core, Host, Snapshot, and the editors' helpers.
        .target(
            name: "KonijnRust",
            dependencies: ["KonijnRustFFI"],
            // What the Rust standard library and the runtime's crates (notify, trash, chrono) call.
            linkerSettings: [
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreServices", .when(platforms: [.macOS])),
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
        // AppKit's drawing and text types on iOS too (UIKit underneath).
        .target(name: "KonijnPlatform", swiftSettings: strict),
        // Spacing, radii, opacities and motion shared by the macOS and iOS interfaces.
        .target(name: "KonijnDesign", swiftSettings: strict),
        // The TextKit 1 editor: Core/ on every platform, the AppKit view on
        // macOS, the UIKit one on iOS. Inter, the notes' typeface, comes
        // with it (Resources/Fonts, with its licence).
        .target(
            name: "KonijnEditor",
            dependencies: ["KonijnCore", "KonijnMarkdown", "KonijnHighlight", "KonijnPlatform"],
            resources: [.copy("Resources/Fonts")],
            swiftSettings: strict
        ),
        // App Intents: Konijn's actions for Shortcuts, Spotlight and Siri (both apps).
        .target(name: "KonijnIntents", swiftSettings: strict),
        // The iOS app's shell over the Rust core: the vault picker, the
        // notes, the open note, panes, the switcher, settings (iOS).
        .target(name: "KonijnMobileUI", dependencies: ["KonijnRust", "KonijnCore", "KonijnMarkdown", "KonijnEditor", "KonijnDesign", "KonijnIntents"], swiftSettings: strict),
        // The Mac app's shell over the Rust core: windows (native tabs),
        // sidebar, toolbar, switcher, settings, menus (macOS).
        .target(name: "KonijnUI", dependencies: ["KonijnRust", "KonijnCore", "KonijnMarkdown", "KonijnEditor", "KonijnIntents"], swiftSettings: strict),
        .testTarget(name: "KonijnMarkdownTests", dependencies: ["KonijnMarkdown"]),
        .testTarget(name: "KonijnHighlightTests", dependencies: ["KonijnHighlight"]),
        .testTarget(name: "KonijnCoreTests", dependencies: ["KonijnCore"]),
        .testTarget(name: "KonijnEditorTests", dependencies: ["KonijnEditor"]),
        .testTarget(name: "KonijnDesignTests", dependencies: ["KonijnDesign"]),
        // The Mac shell's own logic that needs no window (macOS).
        .testTarget(name: "KonijnUITests", dependencies: ["KonijnUI"]),
    ]
)
