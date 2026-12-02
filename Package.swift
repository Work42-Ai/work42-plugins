// swift-tools-version: 6.2

import Foundation
import PackageDescription

let package = Package(
    name: "Work42Plugins",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "PluginLinkSupport", targets: ["PluginLinkSupport"]),
    ],
    targets: [
        .target(
            name: "PluginLinkSupport",
            path: ".",
            exclude: [
                "LICENSE",
                "README.md",
                "Tests",
                "default.profraw",
                // github's extension compiles at install time; its widgets are built below as `GitHub` when the SDK is
                // present. Only its Foundation-only link support is compiled here, so PluginLinkSupportTests run without an SDK.
                "github/README.md",
                "github/plugin.yaml",
                "github/skills",
                "github/tab-templates",
                "github/widgets",
                "github/extension/Sources/Extension.swift",
                "github/extension/Sources/GitHubPRWidget.swift",
                "github/extension/Sources/GitHubPRsWidget.swift",
                // jira ships no compiled LinkSupport any more: its extension compiles at install time, and its widgets
                // (link pattern included) are built below as `JiraWidgets` when the SDK is present.
                "jira",
                // task42 ships no compiled LinkSupport either: its extension compiles at install time, and its widgets are
                // built below as `Task42` when the SDK is present.
                "task42",
                // linear42 ships no compiled LinkSupport either: its extension compiles at install time, and its widgets
                // and sync agent are built below as `Linear` when the SDK is present.
                "linear42",
                // patrol42 ships no compiled LinkSupport (it reuses the github
                // plugin's widget) — its extension compiles at install time, and
                // its hook is built below as `Patrol42Hooks` when the SDK is present.
                "patrol42",
                // figma ships no compiled LinkSupport either: its extension compiles at install time, and its widget is
                // built below as `Figma` when the SDK is present.
                "figma",
                // firebase ships no compiled LinkSupport either: its extension compiles at install time, and its widgets
                // are built below as `Firebase` when the SDK is present.
                "firebase",
            ],
            sources: [
                "github/extension/Sources/GitHubLinkSupport.swift",
            ]
        ),
        .testTarget(
            name: "PluginLinkSupportTests",
            dependencies: ["PluginLinkSupport"],
            path: "Tests/PluginLinkSupportTests"
        ),
    ]
)

// patrol42's onCreate hook, figma's widget, jira's two widgets, github's two widgets, firebase's four widgets, task42's four widgets and linear42's five widgets (`<plugin>/extension/Sources`, minus `Extension.swift`, the extension's
// `@main`, which needs ExtensionKit) built against the public SDK's Work42PluginKit: their tests, and the compat check that
// they compile against the SDK checkout. `WORK42_SDK_PATH` selects the checkout; otherwise the sibling `work42-sdk` next to this repository is
// used. Without one these targets do not exist and nothing new is resolved.
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let work42SDKRoot = ProcessInfo.processInfo.environment["WORK42_SDK_PATH"]
    .flatMap { $0.isEmpty ? nil : $0 }
    ?? "\(packageRoot)/../work42-sdk"
let hasSDK = FileManager.default.fileExists(atPath: "\(work42SDKRoot)/Work42PluginKit/Package.swift")
    && FileManager.default.fileExists(atPath: "\(work42SDKRoot)/Work42UI/Package.swift")

if hasSDK {
    // Exactly what `work42 plugin build` passes swiftc, so the hook means the same thing in both builds.
    let pluginSettings: [SwiftSetting] = [
        .enableUpcomingFeature("ExistentialAny"),
        .defaultIsolation(MainActor.self),
    ]
    package.dependencies += [
        .package(path: "\(work42SDKRoot)/Work42PluginKit"),
        .package(path: "\(work42SDKRoot)/Work42UI"),
        .package(path: "\(work42SDKRoot)/Work42Extension"),
    ]
    package.targets += [
        .target(
            name: "Patrol42Hooks",
            dependencies: [.product(name: "Work42PluginKit", package: "Work42PluginKit")],
            path: "patrol42/extension/Sources",
            exclude: ["Extension.swift"],
            swiftSettings: pluginSettings
        ),
        .testTarget(
            name: "Patrol42HooksTests",
            dependencies: ["Patrol42Hooks", .product(name: "Work42PluginKit", package: "Work42PluginKit")],
            path: "Tests/Patrol42HooksTests",
            swiftSettings: pluginSettings
        ),
        .target(
            name: "Figma",
            // Work42UI too: the widget's views use its tokens (`DT`) and `BrowserTab`, which Work42PluginKit re-exports.
            dependencies: [
                .product(name: "Work42PluginKit", package: "Work42PluginKit"),
                .product(name: "Work42UI", package: "Work42UI"),
            ],
            path: "figma/extension/Sources",
            exclude: ["Extension.swift"],
            swiftSettings: pluginSettings
        ),
        .testTarget(
            name: "FigmaTests",
            dependencies: [
                "Figma",
                .product(name: "Work42PluginKit", package: "Work42PluginKit"),
                // The handshake description Work42 reads from the extension (hostBrowser, link intents).
                .product(name: "Work42Extension", package: "Work42Extension"),
            ],
            path: "Tests/FigmaTests",
            swiftSettings: pluginSettings
        ),
        .target(
            name: "JiraWidgets",
            dependencies: [.product(name: "Work42PluginKit", package: "Work42PluginKit"),
                           .product(name: "Work42UI", package: "Work42UI")],
            path: "jira/extension/Sources",
            exclude: ["Extension.swift"],
            swiftSettings: pluginSettings
        ),
        .testTarget(
            name: "JiraWidgetsTests",
            dependencies: ["JiraWidgets", .product(name: "Work42PluginKit", package: "Work42PluginKit")],
            path: "Tests/JiraWidgetsTests",
            swiftSettings: pluginSettings
        ),
        .target(
            name: "GitHub",
            // GitHubLinkSupport.swift is compiled once, by PluginLinkSupport (SwiftPM refuses one file in two targets), and
            // imported from there (`#if canImport(PluginLinkSupport)` in GitHubPRWidget.swift). The install-time build
            // compiles all of github/extension/Sources as one module, where no import is needed.
            dependencies: [
                "PluginLinkSupport",
                .product(name: "Work42PluginKit", package: "Work42PluginKit"),
                .product(name: "Work42UI", package: "Work42UI"),
            ],
            path: "github/extension/Sources",
            exclude: ["Extension.swift", "GitHubLinkSupport.swift"],
            swiftSettings: pluginSettings
        ),
        .testTarget(
            name: "GitHubTests",
            dependencies: [
                "GitHub",
                .product(name: "Work42PluginKit", package: "Work42PluginKit"),
                // The handshake description Work42 reads from the extension (hostBrowser, link intents, intents).
                .product(name: "Work42Extension", package: "Work42Extension"),
            ],
            path: "Tests/GitHubTests",
            swiftSettings: pluginSettings
        ),
        .target(
            name: "Firebase",
            dependencies: [
                .product(name: "Work42PluginKit", package: "Work42PluginKit"),
                .product(name: "Work42UI", package: "Work42UI"),
            ],
            path: "firebase/extension/Sources",
            exclude: ["Extension.swift"],
            swiftSettings: pluginSettings
        ),
        .testTarget(
            name: "FirebaseTests",
            dependencies: [
                "Firebase",
                .product(name: "Work42PluginKit", package: "Work42PluginKit"),
                .product(name: "Work42Extension", package: "Work42Extension"),
            ],
            path: "Tests/FirebaseTests",
            swiftSettings: pluginSettings
        ),
        .target(
            name: "Task42",
            dependencies: [
                .product(name: "Work42PluginKit", package: "Work42PluginKit"),
                .product(name: "Work42UI", package: "Work42UI"),
            ],
            path: "task42/extension/Sources",
            exclude: ["Extension.swift"],
            swiftSettings: pluginSettings
        ),
        .testTarget(
            name: "Task42Tests",
            dependencies: [
                "Task42",
                .product(name: "Work42PluginKit", package: "Work42PluginKit"),
                // The handshake description Work42 reads from the extension (intents with audience and per-viewer state).
                .product(name: "Work42Extension", package: "Work42Extension"),
            ],
            path: "Tests/Task42Tests",
            swiftSettings: pluginSettings
        ),
        .target(
            name: "Linear",
            dependencies: [
                .product(name: "Work42PluginKit", package: "Work42PluginKit"),
                .product(name: "Work42UI", package: "Work42UI"),
            ],
            path: "linear42/extension/Sources",
            exclude: ["Extension.swift"],
            swiftSettings: pluginSettings
        ),
        .testTarget(
            name: "LinearTests",
            dependencies: [
                "Linear",
                .product(name: "Work42PluginKit", package: "Work42PluginKit"),
                // The handshake description Work42 reads from the extension (hostBrowser, link intents, intents) and the
                // intent state it pushes (`ExtensionIntentState`).
                .product(name: "Work42Extension", package: "Work42Extension"),
            ],
            path: "Tests/LinearTests",
            swiftSettings: pluginSettings
        ),
    ]
}
