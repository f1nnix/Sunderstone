// swift-tools-version: 6.2
// Konijn: everything but the app bundles lives here, so it builds and tests
// with `swift build` / `swift test` (macOS) and `xcodebuild test` on an iOS
// simulator. The Xcode project only wraps KonijnUI into Konijn.app.
//
// On iOS, KonijnUI and the AppKit half of KonijnEditor (EditorController,
// View/) build empty (`#if os(macOS)`) until their UIKit counterparts exist.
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
        // The Obsidian-flavoured Markdown model: parse, tasks, properties. Foundation only.
        .target(name: "KonijnMarkdown", swiftSettings: strict),
        // Code-block syntax highlighting and TeX → Unicode. Foundation only.
        .target(name: "KonijnHighlight", swiftSettings: strict),
        // Vault model, metadata, merge, dates, settings: Foundation only.
        .target(name: "KonijnCore", dependencies: ["KonijnMarkdown"], swiftSettings: strict),
        // AppKit's drawing and text types on iOS too (UIKit underneath).
        .target(name: "KonijnPlatform", swiftSettings: strict),
        // Spacing, radii, opacities and motion shared by the macOS and iOS interfaces.
        .target(name: "KonijnDesign", swiftSettings: strict),
        // The TextKit 1 editor: Core/ on every platform, the AppKit view on macOS.
        .target(name: "KonijnEditor", dependencies: ["KonijnCore", "KonijnMarkdown", "KonijnHighlight", "KonijnDataview", "KonijnDesign", "KonijnPlatform"], swiftSettings: strict),
        // Tasks ↔ Reminders.
        .target(name: "KonijnSync", dependencies: ["KonijnCore", "KonijnMarkdown"], swiftSettings: strict),
        // JavaScriptCore plugins.
        .target(name: "KonijnPlugins", dependencies: ["KonijnCore", "KonijnMarkdown"], resources: [.copy("JS")], swiftSettings: strict),
        // Dataview and DataviewJS queries (JavaScriptCore).
        .target(name: "KonijnDataview", dependencies: ["KonijnCore", "KonijnMarkdown"], resources: [.copy("JS")], swiftSettings: strict),
        // App Intents: Konijn's actions for Shortcuts, Spotlight and Siri (macOS now, iOS later).
        .target(name: "KonijnIntents", swiftSettings: strict),
        // Settings rows both apps show (SwiftUI): appearance, editing, plugins' settings.
        .target(name: "KonijnSettingsUI", dependencies: ["KonijnCore", "KonijnEditor", "KonijnPlugins"], swiftSettings: strict),
        // The iOS app: vault picker, notes, the open note, plugins, settings (iOS).
        .target(name: "KonijnMobileUI", dependencies: ["KonijnCore", "KonijnMarkdown", "KonijnEditor", "KonijnDesign", "KonijnPlugins", "KonijnDataview", "KonijnSettingsUI", "KonijnIntents"], swiftSettings: strict),
        // Windows, sidebar, palette, planner, settings, menus (macOS).
        .target(name: "KonijnUI", dependencies: ["KonijnCore", "KonijnMarkdown", "KonijnEditor", "KonijnSync", "KonijnPlugins", "KonijnDataview", "KonijnIntents", "KonijnDesign", "KonijnSettingsUI"], swiftSettings: strict),
        .testTarget(name: "KonijnMarkdownTests", dependencies: ["KonijnMarkdown"]),
        .testTarget(name: "KonijnHighlightTests", dependencies: ["KonijnHighlight"]),
        .testTarget(name: "KonijnCoreTests", dependencies: ["KonijnCore"]),
        .testTarget(name: "KonijnEditorTests", dependencies: ["KonijnEditor"]),
        .testTarget(name: "KonijnSyncTests", dependencies: ["KonijnSync"]),
        .testTarget(name: "KonijnPluginsTests", dependencies: ["KonijnPlugins"]),
        .testTarget(name: "KonijnDataviewTests", dependencies: ["KonijnDataview"]),
        .testTarget(name: "KonijnUITests", dependencies: ["KonijnUI"]),
        .testTarget(name: "KonijnDesignTests", dependencies: ["KonijnDesign"]),
    ]
)
