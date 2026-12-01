// FirebaseConsoleWidget.swift — one Firebase product's Console pages in an independent widget.
//
// Every Firebase widget is this class with a different `FirebaseProduct`. Its view is a BrowserSurface with
// one tab per project in the shared list (~/.work42/firebase/config.json), each opened on this product's
// Console page, and a small Liquid Glass "Projects" button in a bar under the browser that opens the
// project selection window.
//
//   • Runs in the plugin's extension (SDK 3.8.0). Work42 draws the widget instance's own browser over the
//     surface's spot (`Work42HostBrowserWidget`), so nothing may be drawn over the surface: SwiftUI there is
//     hidden under the browser. The Projects button sits in a bar under it and the selection window is a sheet.
//   • The project list is the file, never widget or session storage. Each widget instance keeps its own
//     FirebaseProjectStore and follows the file, so nothing relies on a shared singleton. The extension is
//     sandboxed; plugin.yaml's `file_access` grants it ~/.work42/firebase.
//   • Tabs get stable ids per project, so an unchanged list never reloads a page, and the widget keeps its
//     own selected tab. The tab rules live in FirebaseTabs (pure, tested).
//   • Console links for this product open here: the host reveals the widget and calls `openLink`. A listed
//     project's tab shows the exact URL; an unlisted project gets a temporary tab that is never saved.
//   • Closing a tab with × hides that project in this widget only; hidden tabs return when the shared
//     list changes or Work42 restarts. The browser chrome's + opens the selection window.
//   • dataStoreKey "browser" shares cookies with the Browser widget, so signing in once covers every
//     Firebase widget. That is the Console's Google sign-in, not the Firebase CLI's login.

import AppKit
import Observation
import SwiftUI
import Work42PluginKit

@Observable
@MainActor
final class FirebaseConsoleWidget: Work42Widget, Work42HostBrowserWidget {

    /// Work42 draws this widget's browser: one spot ("main"), the Browser widget's login ("browser").
    static var hostBrowser: HostBrowserDeclaration { HostBrowserDeclaration() }

    /// The `BrowserSurface` cache key, and the spot id Work42 fills (`hostBrowser.spotIDs`). Work42 caches the spot under
    /// the widget id.
    static let browserCacheKey = "main"

    let product: FirebaseProduct
    let store: FirebaseProjectStore

    var id: String { product.widgetId }
    var title: String { product.title }
    var icon: String { product.icon }
    var iconImageData: Data? { product.iconPNG }

    /// This product's Console pages, for any project. Other Firebase products stay with the Browser.
    var linkIntents: [WidgetLinkIntentSpec] {
        [WidgetLinkIntentSpec(matchers: [.regex(product.linkPattern)]) { [weak self] url in
            self?.openLink(url)
        }]
    }

    /// A link inside this widget's page for the same project and product navigates in place.
    func isSamePage(_ url: URL, as pageURL: URL) -> Bool {
        FirebaseProduct.isSamePage(url, pageURL)
    }

    /// Projects whose tab this widget hid with ×.
    private(set) var hidden: Set<String> = []
    /// A link tab for a project that isn't in the shared list. Never written to the file.
    private(set) var temporary: FirebaseTemporaryTab?
    /// The open selection window's model, nil when it is closed.
    var selectionModel: FirebaseProjectPickerModel?

    @ObservationIgnored private(set) var services: SessionServices?
    /// The browser as it is now (its tabs and the one in front), kept from `services.browser.tabs`. Empty until the surface exists.
    @ObservationIgnored private var browserState = BrowserTabsState()
    @ObservationIgnored private var browserTasks: [Task<Void, Never>] = []
    /// The last browser call, so the next one starts after it and the tabs end as the last call said.
    @ObservationIgnored private var pendingBrowserCall: Task<Void, Never>?
    /// Tab id per tab key, stable for the widget's lifetime so tabs keep their page and selection.
    @ObservationIgnored private var tabIDs: [String: UUID] = [:]
    /// The title last pushed to each tab, so a page's own title isn't overwritten by every sync.
    @ObservationIgnored private var titles: [String: String] = [:]
    @ObservationIgnored private var lastListedIds: [String] = []
    /// A link to show as soon as the surface exists (the host can call `openLink` before the view mounts).
    @ObservationIgnored private var pendingLink: FirebaseLinkAction?
    /// Exact URLs for tabs created from a link, until the tab exists.
    @ObservationIgnored private var linkURLs: [String: URL] = [:]

    init(product: FirebaseProduct, store: FirebaseProjectStore = FirebaseProjectStore()) {
        self.product = product
        self.store = store
    }

    // MARK: Lifecycle

    func activate(services: SessionServices) {
        self.services = services
        observeBrowser(services.browser)
        store.start()
    }

    func deactivate() {
        store.stop()
        closeSelection()
        services = nil
        browserTasks.forEach { $0.cancel() }
        browserTasks = []
        pendingBrowserCall?.cancel()
        pendingBrowserCall = nil
        browserState = BrowserTabsState()
        tabIDs = [:]
        titles = [:]
        lastListedIds = []
        hidden = []
        temporary = nil
        pendingLink = nil
        linkURLs = [:]
        BrowserSurfaceCache.shared.teardown(key: Self.browserCacheKey)
    }

    func makeView(services: SessionServices) -> AnyView {
        AnyView(FirebaseConsoleView(widget: self))
    }

    /// This product's Console pages as a browser, or nil while the project list is invalid or empty. The view and the host's
    /// headless resolve are both made from this, so a device that opens the tab the Mac never showed gets the same tabs.
    var browserSurface: BrowserSurfaceDeclaration? {
        if case .invalid = store.state { return nil }
        guard let first = descriptors.first else { return nil }
        return BrowserSurfaceDeclaration(
            spec: BrowserSurfaceSpec(url: first.url, selector: "", dataStoreKey: "browser",
                                     title: product.title, icon: product.icon),
            cacheKey: Self.browserCacheKey)
    }

    // MARK: Tabs

    /// The tabs to show right now.
    var descriptors: [FirebaseTabDescriptor] {
        FirebaseTabs.descriptors(for: product, listed: store.projects, hidden: hidden, temporary: temporary, overrides: linkURLs)
    }

    /// Called when the shared list may have changed (store change, appearance).
    func storeChanged() {
        let ids = store.projects.map(\.projectId)
        hidden = FirebaseTabs.hiddenAfterListChange(hidden: hidden, previousIds: lastListedIds, currentIds: ids)
        lastListedIds = ids
        syncTabs()
    }

    /// Follows the widget's own browser through services.browser: its state, and the tab bar ("+" opens the selection window,
    /// "×" hides the project).
    private func observeBrowser(_ browser: any BrowserTabsService) {
        browserTasks.forEach { $0.cancel() }
        browserTasks = [
            Task { @MainActor [weak self] in
                for await state in browser.tabs { self?.browserChanged(state) }
            },
            Task { @MainActor [weak self] in
                for await event in browser.events {
                    switch event {
                    case .newTabRequested: self?.openSelection()
                    case .tabClosed(let id): self?.tabClosed(id)
                    @unknown default: break
                    }
                }
            },
        ]
    }

    /// The browser's state moved. When the surface has just come into being (its tabs went from none to some), match its tabs to
    /// `descriptors` and show a link that was waiting for it.
    private func browserChanged(_ state: BrowserTabsState) {
        let surfaceAppeared = browserState.tabs.isEmpty && !state.tabs.isEmpty
        browserState = state
        guard surfaceAppeared else { return }
        syncTabs()
        applyPendingLink()
    }

    /// A new surface seeds one tab for its first URL. Adopt it as the first tab so that page isn't loaded twice.
    private func adoptSeededTab() {
        guard browserState.tabs.count == 1, let seeded = browserState.tabs.first, let first = descriptors.first,
              tabIDs[first.key] == nil, seeded.url == first.url else { return }
        tabIDs[first.key] = seeded.id
    }

    /// Runs `call` on this widget's browser after the previous one finished. A failure (no browser yet) changes nothing.
    private func enqueue(_ call: @escaping @MainActor (any BrowserTabsService) async throws -> Void) {
        guard let browser = services?.browser else { return }
        let previous = pendingBrowserCall
        pendingBrowserCall = Task { @MainActor in
            await previous?.value
            try? await call(browser)
        }
    }

    /// Makes the browser's tabs match `descriptors`. Tabs are only replaced when the set of tab ids changes,
    /// and existing tabs are kept as they are, so the page and address the user is on survive a sync.
    private func syncTabs() {
        let wanted = descriptors
        guard !wanted.isEmpty else { return }   // the surface is replaced by a message; it re-syncs when it appears again
        adoptSeededTab()
        let ids = wanted.map { tabID(for: $0.key) }
        let current = browserState.tabs
        if current.map(\.id) != ids {
            let tabs = zip(wanted, ids).map { descriptor, id in
                current.first { $0.id == id }
                    ?? BrowserTab(id: id, url: descriptor.url, title: descriptor.title, icon: product.icon)
            }
            enqueue { try await $0.setTabs(tabs) }
        }
        for (descriptor, id) in zip(wanted, ids) where titles[descriptor.key] != descriptor.title {
            let key = descriptor.key, title = descriptor.title
            // Remembered once the browser took it, so a call made before the browser existed is tried again.
            enqueue { [weak self] browser in
                try await browser.updateTab(id, title: title, url: nil, icon: nil)
                self?.titles[key] = title
            }
        }
    }

    private func selectTab(_ id: UUID) {
        enqueue { try await $0.selectTab(id) }
    }

    private func tabID(for key: String) -> UUID {
        if let existing = tabIDs[key] { return existing }
        let created = UUID()
        tabIDs[key] = created
        return created
    }

    /// × on a tab. The browser has already removed it; remember to keep it hidden.
    private func tabClosed(_ tabId: UUID) {
        guard let key = tabIDs.first(where: { $0.value == tabId })?.key else { return }
        if key.hasPrefix(FirebaseTabs.temporaryPrefix) {
            temporary = nil
            tabIDs[key] = nil
            titles[key] = nil
        } else {
            hidden.insert(key)
        }
    }

    // MARK: Links

    /// Called by the host when a Console link for this product was clicked.
    func openLink(_ url: URL) {
        let action = FirebaseTabs.linkAction(for: url, product: product, listed: store.projects)
        guard action != .ignore else { return }
        pendingLink = action
        applyPendingLink()
    }

    /// Shows the pending link now, or leaves it pending until the surface mounts.
    private func applyPendingLink() {
        guard let action = pendingLink else { return }
        switch action {
        case .ignore:
            pendingLink = nil
        case .selectListed(let projectId, let url):
            hidden.remove(projectId)
            guard !browserState.tabs.isEmpty else { return }
            syncTabs()
            // The SDK can't load a URL into an existing tab, so a tab that isn't already on the link gets
            // replaced by a new one carrying it.
            if browserState.tabs.first(where: { $0.id == tabID(for: projectId) })?.url != url {
                tabIDs[projectId] = UUID()
                titles[projectId] = nil
                linkURLs[projectId] = url
                syncTabs()
            }
            linkURLs[projectId] = nil
            selectTab(tabID(for: projectId))
            pendingLink = nil
        case .openTemporary(let tab):
            let key = FirebaseTabs.temporaryKey(tab.projectId)
            let changed = temporary != tab
            temporary = tab
            guard !browserState.tabs.isEmpty else { return }
            if changed, tabIDs[key] != nil {
                tabIDs[key] = UUID()
                titles[key] = nil
            }
            syncTabs()
            selectTab(tabID(for: key))
            pendingLink = nil
        }
    }

    // MARK: Project selection window

    func openSelection() {
        guard selectionModel == nil, let services else { return }
        let shell = services.shell
        selectionModel = FirebaseProjectPickerModel(
            run: { command in
                let result = try await shell.run(command: command)
                return FirebaseShellResult(stdout: result.stdout, stderr: result.stderr, exitCode: result.exitCode)
            },
            store: store)
    }

    func closeSelection() {
        selectionModel?.cancel()   // a no-op once saved
        selectionModel = nil
    }
}

// MARK: - View

@MainActor
private struct FirebaseConsoleView: View {
    let widget: FirebaseConsoleWidget

    var body: some View {
        // The Projects button is in a bar UNDER the browser, never over it: Work42 stacks its browser above the
        // surface's frame, so anything drawn there would be hidden.
        VStack(spacing: 0) {
            content
            HStack {
                Spacer()
                FirebaseProjectsPill { widget.openSelection() }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .sheet(isPresented: Binding(get: { widget.selectionModel != nil }, set: { if !$0 { widget.closeSelection() } })) {
            if let model = widget.selectionModel {
                FirebaseProjectSelectionSheet(model: model) { widget.closeSelection() }
            }
        }
        .onChange(of: widget.store.state) { _, _ in widget.storeChanged() }
        .onAppear {
            widget.store.reload()
            widget.storeChanged()
        }
    }

    @ViewBuilder
    private var content: some View {
        if case .invalid(let why) = widget.store.state {
            message(why)
        } else if let declaration = widget.browserSurface {
            BrowserSurface(declaration)
        } else {
            message(FirebaseTabs.emptyMessage(listedCount: widget.store.projects.count))
        }
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 360)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The small button under the browser that opens the project selection: the Firebase flame and "Projects" on
/// untinted Liquid Glass (`glassCapsuleSurface`, with a material fallback before macOS 26).
private struct FirebaseProjectsPill: View {
    let action: () -> Void

    private static let mark = NSImage(data: FirebaseBrand.firebaseMarkPNG)

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let mark = Self.mark {
                    Image(nsImage: mark)
                        .resizable()
                        .frame(width: 14, height: 14)
                }
                Text("Projects")
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .glassCapsuleSurface()
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Open Projects Selection")
    }
}
