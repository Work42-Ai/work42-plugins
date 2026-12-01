// patrol42's extension (`runtime: extension`): no widgets (the review surface is the github plugin's widget:github),
// only the onCreate session hook, which Work42 runs here when a Code Review session is created. Only the Work42
// extension build compiles this file; the SwiftPM `Patrol42Hooks` target (tests, SDK compat build) excludes it.
import ExtensionKit
import SwiftUI
import Work42Extension
import Work42PluginKit

/// `nonisolated` is required: ExtensionKit makes this class off the main actor (the hooks stay on it).
@main
nonisolated final class Patrol42Extension: Work42PluginExtension {
    required init() {}

    @MainActor var widgets: [ExtensionWidgetFactory] { [] }

    @MainActor var sessionHooks: (any Work42SessionHooks)? { Patrol42Hooks() }
}
