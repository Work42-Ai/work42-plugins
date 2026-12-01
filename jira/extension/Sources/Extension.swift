// jira's extension (`runtime: extension`): the Jira issue widget and the Jira Board widget run in their own process. Both are
// browser-based (`Work42HostBrowserWidget`, SDK 3.8.0): each `BrowserSurface` is a spot Work42 fills with the widget instance's
// own browser, signed in with the Browser widget's login. Only the Work42 extension build compiles this file; the SwiftPM
// `JiraWidgets` target (tests, SDK compat build) excludes it.
import ExtensionKit
import SwiftUI
import Work42Extension
import Work42PluginKit

/// `nonisolated` is required: ExtensionKit makes this class off the main actor (the widgets stay on it).
@main
nonisolated final class JiraExtension: Work42PluginExtension {
    required init() {}

    @MainActor var widgets: [ExtensionWidgetFactory] {
        [
            ExtensionWidgetFactory("jira") { JiraWidget() },
            ExtensionWidgetFactory("jira-my-issues") { JiraBoardWidget() },
        ]
    }
}
