// firebase's extension (`runtime: extension`): the four Firebase Console widgets run in their own process. Each is
// `FirebaseConsoleWidget` for one product, browser-based (`Work42HostBrowserWidget`, SDK 3.8.0): its `BrowserSurface` is a
// spot Work42 fills with the widget instance's own browser, signed in with the Browser widget's login. Only the Work42
// extension build compiles this file; the SwiftPM `Firebase` target (tests, SDK compat build) excludes it.
import ExtensionKit
import SwiftUI
import Work42Extension
import Work42PluginKit

/// `nonisolated` is required: ExtensionKit makes this class off the main actor (the widgets stay on it).
@main
nonisolated final class FirebaseExtension: Work42PluginExtension {
    required init() {}

    @MainActor var widgets: [ExtensionWidgetFactory] {
        FirebaseProduct.all.map { product in
            ExtensionWidgetFactory(product.widgetId) { FirebaseConsoleWidget(product: product) }
        }
    }
}
