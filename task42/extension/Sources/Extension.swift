// task42's extension (`runtime: extension`): the Spec, Subtasks, QA and Testing Plan widgets run in their own process. No
// session hooks: 1.0.x's onCreate hook only seeded the session's linked To-Do, and the To-Dos feature is being removed.
// Only the Work42 extension build compiles this file; the SwiftPM `Task42` target (tests, SDK compat build) excludes it.
import ExtensionKit
import SwiftUI
import Work42Extension
import Work42PluginKit

/// `nonisolated` is required: ExtensionKit makes this class off the main actor (the widgets stay on it).
@main
nonisolated final class Task42Extension: Work42PluginExtension {
    required init() {}

    @MainActor var widgets: [ExtensionWidgetFactory] {
        [
            ExtensionWidgetFactory("spec") { SpecWidget() },
            ExtensionWidgetFactory("subtasks") { SubtasksWidget() },
            ExtensionWidgetFactory("qa") { QAWidget() },
            ExtensionWidgetFactory("testing-plan") { TestingPlanWidget() },
        ]
    }
}
