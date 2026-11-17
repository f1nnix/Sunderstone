// swift-tools-version: 6.2
// Larch: everything but the app bundles lives here, so it builds and tests
// with `swift build` / `swift test` (macOS) and `xcodebuild test` on an iOS
// simulator. The Xcode project only wraps LarchUI into Larch.app.
//
// On iOS, LarchUI and the AppKit half of LarchEditor (EditorController,
// View/) build empty (`#if os(macOS)`) until their UIKit counterparts exist.
import PackageDescription

let strict: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
    name: "LarchKit",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "LarchUI", targets: ["LarchUI"]),
        .library(name: "LarchIntents", targets: ["LarchIntents"]),
        .library(name: "LarchMobileUI", targets: ["LarchMobileUI"]),
    ],
    targets: [
        // The Obsidian-flavoured Markdown model: parse, tasks, properties. Foundation only.
        .target(name: "LarchMarkdown", swiftSettings: strict),
        // Code-block syntax highlighting and TeX → Unicode. Foundation only.
        .target(name: "LarchHighlight", swiftSettings: strict),
        // Vault model, metadata, merge, dates, settings: Foundation only.
        .target(name: "LarchCore", dependencies: ["LarchMarkdown"], swiftSettings: strict),
        // AppKit's drawing and text types on iOS too (UIKit underneath).
        .target(name: "LarchPlatform", swiftSettings: strict),
        // Spacing, radii, opacities and motion shared by the macOS and iOS interfaces.
        .target(name: "LarchDesign", swiftSettings: strict),
        // The TextKit 1 editor: Core/ on every platform, the AppKit view on macOS.
        .target(name: "LarchEditor", dependencies: ["LarchCore", "LarchMarkdown", "LarchHighlight", "LarchDataview", "LarchDesign", "LarchPlatform"], swiftSettings: strict),
        // Tasks ↔ Reminders.
        .target(name: "LarchSync", dependencies: ["LarchCore", "LarchMarkdown"], swiftSettings: strict),
        // JavaScriptCore plugins.
        .target(name: "LarchPlugins", dependencies: ["LarchCore", "LarchMarkdown"], resources: [.copy("JS")], swiftSettings: strict),
        // Dataview and DataviewJS queries (JavaScriptCore).
        .target(name: "LarchDataview", dependencies: ["LarchCore", "LarchMarkdown"], resources: [.copy("JS")], swiftSettings: strict),
        // App Intents: Larch's actions for Shortcuts, Spotlight and Siri (macOS now, iOS later).
        .target(name: "LarchIntents", swiftSettings: strict),
        // The iOS app: vault picker, notes, the open note (iOS).
        .target(name: "LarchMobileUI", dependencies: ["LarchCore", "LarchMarkdown", "LarchEditor", "LarchDesign"], swiftSettings: strict),
        // Windows, sidebar, palette, planner, settings, menus (macOS).
        .target(name: "LarchUI", dependencies: ["LarchCore", "LarchMarkdown", "LarchEditor", "LarchSync", "LarchPlugins", "LarchDataview", "LarchIntents", "LarchDesign"], swiftSettings: strict),
        .testTarget(name: "LarchMarkdownTests", dependencies: ["LarchMarkdown"]),
        .testTarget(name: "LarchHighlightTests", dependencies: ["LarchHighlight"]),
        .testTarget(name: "LarchCoreTests", dependencies: ["LarchCore"]),
        .testTarget(name: "LarchEditorTests", dependencies: ["LarchEditor"]),
        .testTarget(name: "LarchSyncTests", dependencies: ["LarchSync"]),
        .testTarget(name: "LarchPluginsTests", dependencies: ["LarchPlugins"]),
        .testTarget(name: "LarchDataviewTests", dependencies: ["LarchDataview"]),
        .testTarget(name: "LarchUITests", dependencies: ["LarchUI"]),
        .testTarget(name: "LarchDesignTests", dependencies: ["LarchDesign"]),
    ]
)
