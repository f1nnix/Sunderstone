// swift-tools-version: 6.2
// Safire for macOS: everything but the app bundle lives here, so it builds and
// tests with `swift build` / `swift test`. The Xcode project only wraps
// SafireUI into Safire.app.
import PackageDescription

let strict: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
    name: "SafireKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "SafireUI", targets: ["SafireUI"]),
        .library(name: "SafireIntents", targets: ["SafireIntents"]),
    ],
    targets: [
        // The Obsidian-flavoured Markdown model: parse, tasks, properties. Foundation only.
        .target(name: "SafireMarkdown", swiftSettings: strict),
        // Code-block syntax highlighting and TeX → Unicode. Foundation only.
        .target(name: "SafireHighlight", swiftSettings: strict),
        // Vault model, metadata, merge, dates, settings: Foundation only.
        .target(name: "SafireCore", dependencies: ["SafireMarkdown"], swiftSettings: strict),
        // Spacing, radii, opacities and motion shared by the macOS and iOS interfaces.
        .target(name: "SafireDesign", swiftSettings: strict),
        // The TextKit 1 editor.
        .target(name: "SafireEditor", dependencies: ["SafireCore", "SafireMarkdown", "SafireHighlight", "SafireDataview", "SafireDesign"], swiftSettings: strict),
        // Tasks ↔ Reminders.
        .target(name: "SafireSync", dependencies: ["SafireCore", "SafireMarkdown"], swiftSettings: strict),
        // JavaScriptCore plugins.
        .target(name: "SafirePlugins", dependencies: ["SafireCore", "SafireMarkdown"], resources: [.copy("JS")], swiftSettings: strict),
        // Dataview and DataviewJS queries (JavaScriptCore).
        .target(name: "SafireDataview", dependencies: ["SafireCore", "SafireMarkdown"], resources: [.copy("JS")], swiftSettings: strict),
        // App Intents: Safire's actions for Shortcuts, Spotlight and Siri (macOS now, iOS later).
        .target(name: "SafireIntents", swiftSettings: strict),
        // Windows, sidebar, palette, planner, settings, menus.
        .target(name: "SafireUI", dependencies: ["SafireCore", "SafireMarkdown", "SafireEditor", "SafireSync", "SafirePlugins", "SafireDataview", "SafireIntents", "SafireDesign"], swiftSettings: strict),
        .testTarget(name: "SafireMarkdownTests", dependencies: ["SafireMarkdown"]),
        .testTarget(name: "SafireHighlightTests", dependencies: ["SafireHighlight"]),
        .testTarget(name: "SafireCoreTests", dependencies: ["SafireCore"]),
        .testTarget(name: "SafireEditorTests", dependencies: ["SafireEditor"]),
        .testTarget(name: "SafireSyncTests", dependencies: ["SafireSync"]),
        .testTarget(name: "SafirePluginsTests", dependencies: ["SafirePlugins"]),
        .testTarget(name: "SafireDataviewTests", dependencies: ["SafireDataview"]),
        .testTarget(name: "SafireUITests", dependencies: ["SafireUI"]),
        .testTarget(name: "SafireDesignTests", dependencies: ["SafireDesign"]),
    ]
)
