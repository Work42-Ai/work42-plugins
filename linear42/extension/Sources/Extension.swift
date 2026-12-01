// linear42's extension (`runtime: extension`): the five widgets and the Issue widget's Linear sync agent run in their own
// process. Every widget is browser-based (`Work42HostBrowserWidget`, SDK 3.8.0): each `BrowserSurface` is a spot Work42 fills
// with the widget instance's own browser, signed in with the Browser widget's login. linear42 has no session hooks (the old
// onCreate hook that made a linked to-do is gone). Only the Work42 extension build compiles this file; the SwiftPM `Linear`
// target (tests, SDK compat build) excludes it.
import ExtensionKit
import SwiftUI
import Work42Extension
import Work42PluginKit

/// `nonisolated` is required: ExtensionKit makes this class off the main actor (the widgets stay on it).
@main
nonisolated final class Linear42Extension: Work42PluginExtension {
    required init() {}

    @MainActor var widgets: [ExtensionWidgetFactory] {
        [
            ExtensionWidgetFactory("linear-issue") { LinearIssueWidget() },
            ExtensionWidgetFactory("linear-spec") { LinearSpecWidget() },
            ExtensionWidgetFactory("linear-testing") { LinearTestingWidget() },
            ExtensionWidgetFactory("linear-qa") { LinearQAWidget() },
            ExtensionWidgetFactory("linear-my-issues") { LinearMyIssuesWidget() },
        ]
    }
}
