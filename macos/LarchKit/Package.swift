// swift-tools-version: 6.2
// Larch for macOS: everything but the app bundle lives here, so it builds and
// tests with `swift build` / `swift test`. The Xcode project only wraps
// LarchUI into Larch.app.
import PackageDescription

let strict: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
    name: "LarchKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "LarchUI", targets: ["LarchUI"]),
        .library(name: "LarchIntents", targets: ["LarchIntents"]),
    ],
    targets: [
        // The Obsidian-flavoured Markdown model: parse, tasks, properties. Foundation only.
        .target(name: "LarchMarkdown", swiftSettings: strict),
        // Code-block syntax highlighting and TeX → Unicode. Foundation only.
        .target(name: "LarchHighlight", swiftSettings: strict),
        // Vault model, metadata, merge, dates, settings: Foundation only.
        .target(name: "LarchCore", dependencies: ["LarchMarkdown"], swiftSettings: strict),
        // Spacing, radii, opacities and motion shared by the macOS and iOS interfaces.
        .target(name: "LarchDesign", swiftSettings: strict),
        // The TextKit 1 editor.
        .target(name: "LarchEditor", dependencies: ["LarchCore", "LarchMarkdown", "LarchHighlight", "LarchDataview", "LarchDesign"], swiftSettings: strict),
        // Tasks ↔ Reminders.
        .target(name: "LarchSync", dependencies: ["LarchCore", "LarchMarkdown"], swiftSettings: strict),
        // JavaScriptCore plugins.
        .target(name: "LarchPlugins", dependencies: ["LarchCore", "LarchMarkdown"], resources: [.copy("JS")], swiftSettings: strict),
        // Dataview and DataviewJS queries (JavaScriptCore).
        .target(name: "LarchDataview", dependencies: ["LarchCore", "LarchMarkdown"], resources: [.copy("JS")], swiftSettings: strict),
        // App Intents: Larch's actions for Shortcuts, Spotlight and Siri (macOS now, iOS later).
        .target(name: "LarchIntents", swiftSettings: strict),
        // Windows, sidebar, palette, planner, settings, menus.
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
