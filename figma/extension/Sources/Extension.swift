// figma's extension (`runtime: extension`): the Figma widget runs in its own process. Only the Work42 extension build
// compiles this file; the SwiftPM `Figma` target (tests, SDK compat build) excludes it.
import ExtensionKit
import SwiftUI
import Work42Extension
import Work42PluginKit

/// `nonisolated` is required: ExtensionKit makes this class off the main actor (the widget stays on it).
@main
nonisolated final class FigmaExtension: Work42PluginExtension {
    required init() {}

    @MainActor var widgets: [ExtensionWidgetFactory] {
        [
            ExtensionWidgetFactory("figma") { FigmaWidget() },
        ]
    }
}
