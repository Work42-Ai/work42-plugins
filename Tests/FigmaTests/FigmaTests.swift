import Foundation
import Testing
import Work42Extension
import Work42PluginKit
@testable import Figma

// MARK: - Stubs

nonisolated struct StubComposer: WidgetComposerService {
    func insert(text: String) async throws {}
    func attach(sourceLabel: String, excerpt: String, body: String) async throws {}
    func clearCommentableSelection() async throws {}
}

nonisolated struct StubShell: WidgetShellService {
    func run(command: String) async throws -> WidgetShellResult {
        Issue.record("figma must not run shell commands (got \(command))")
        return WidgetShellResult(stdout: "", stderr: "", exitCode: 1)
    }
}

nonisolated struct StubIntents: WidgetIntentsService {
    func execute(id: String, params: [String: WidgetJSONValue]) async throws {}
}

nonisolated struct StubPill: WidgetPillService {
    func present(widgetId: String, sessionId: String) async throws {}
    func dismiss(widgetId: String) async throws {}
    func isPresented(widgetId: String) async throws -> Bool { false }
}

/// Session storage in memory. `set` writes the widget's own namespace ("figma"), as Work42's does.
nonisolated final class MemoryStorage: WidgetStorageService, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: WidgetJSONValue] = [:]

    init(_ values: [String: WidgetJSONValue] = [:]) { self.values = values }

    subscript(key: String) -> WidgetJSONValue? {
        get { lock.withLock { values[key] } }
        set { lock.withLock { values[key] = newValue } }
    }

    func get(namespace: String, key: String) async throws -> WidgetJSONValue? { self["\(namespace)/\(key)"] }
    func list(namespace: String) async throws -> [String: WidgetJSONValue] { [:] }
    func set(key: String, value: WidgetJSONValue) async throws { self["figma/\(key)"] = value }
    func delete(key: String) async throws { self["figma/\(key)"] = nil }
}

/// Storage on a session-less surface: every call throws, as Work42's does on Home.
nonisolated struct UnavailableStorage: WidgetStorageService {
    private var error: WidgetServiceError { WidgetServiceError(message: "no task", suggestion: nil) }
    func get(namespace: String, key: String) async throws -> WidgetJSONValue? { throw error }
    func list(namespace: String) async throws -> [String: WidgetJSONValue] { throw error }
    func set(key: String, value: WidgetJSONValue) async throws { throw error }
    func delete(key: String) async throws { throw error }
}

/// The widget's browser as Work42 holds it: the tabs it was last given, the tab in front, and a way to press + and ×.
nonisolated final class RecordingBrowser: BrowserTabsService, @unchecked Sendable {
    private let lock = NSLock()
    private var _tabs: [BrowserTab] = []
    private var _tabIDs: [UUID] = []
    private var _selected: UUID?
    private var _setTabsCalls = 0
    private let eventStream: AsyncStream<BrowserEvent>
    private let eventContinuation: AsyncStream<BrowserEvent>.Continuation

    init() {
        (eventStream, eventContinuation) = AsyncStream.makeStream(of: BrowserEvent.self)
    }

    var currentTabs: [BrowserTab] { lock.withLock { _tabs } }
    var selected: UUID? { lock.withLock { _selected } }
    var setTabsCalls: Int { lock.withLock { _setTabsCalls } }

    func send(_ event: BrowserEvent) { eventContinuation.yield(event) }

    func setTabs(_ tabs: [BrowserTab]) async throws {
        let ids = await MainActor.run { tabs.map(\.id) }   // BrowserTab is main-actor isolated
        lock.withLock { _tabs = tabs; _tabIDs = ids; _setTabsCalls += 1 }
    }

    func selectTab(_ id: UUID) async throws {
        try lock.withLock {
            guard _tabIDs.contains(id) else {
                throw WidgetServiceError(message: "no such tab", suggestion: nil)
            }
            _selected = id
        }
    }

    func updateTab(_ id: UUID, title: String?, url: URL?, icon: String?) async throws {}
    var tabs: AsyncStream<BrowserTabsState> { AsyncStream { $0.finish() } }
    var events: AsyncStream<BrowserEvent> { eventStream }
}

// MARK: - Helpers

private func services(storage: any WidgetStorageService, sessionId: String? = "s1") -> SessionServices {
    SessionServices(composer: StubComposer(), shell: StubShell(), intents: StubIntents(), storage: storage, pill: StubPill(),
                    sessionId: sessionId)
}

private func linksValue(_ urls: [String]) -> WidgetJSONValue {
    FigmaLink.encode(urls.map { FigmaLink(url: $0, name: figmaDisplayName(from: $0)) })
}

/// Waits (at most 2 s) until `condition` holds: tab calls run on queued main-actor tasks.
private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

private let fileA = "https://www.figma.com/design/AbC123/My-Design?node-id=1-2"
private let fileB = "https://www.figma.com/file/XyZ789/Second-File"

/// Activates a fresh widget on `storage` with `browser` as its `services.browser`, and waits for the first load.
private func activated(storage: any WidgetStorageService, browser: RecordingBrowser) async -> FigmaWidget {
    BrowserTabsRegistry.resolve = { _ in browser }
    let widget = FigmaWidget()
    widget.activate(services: services(storage: storage))
    await widget.loadAndSyncLinks()
    return widget
}

// MARK: - URL helpers

@Suite("Figma URL helpers")
struct FigmaURLTests {
    @Test("display names come from the path after the file key, else the host")
    func displayNames() {
        #expect(figmaDisplayName(from: fileA) == "My Design")
        #expect(figmaDisplayName(from: "https://www.figma.com/board/K/Team-Board") == "Team Board")
        #expect(figmaDisplayName(from: "https://www.figma.com/proto/K/Flow-1") == "Flow 1")
        #expect(figmaDisplayName(from: "https://www.figma.com/files/recent") == "www.figma.com")
    }

    @Test("figma.com and its subdomains only")
    func figmaHosts() {
        #expect(isFigmaURL(fileA))
        #expect(isFigmaURL("https://figma.com/design/K/N"))
        #expect(!isFigmaURL("https://notfigma.com/design/K/N"))
        #expect(!isFigmaURL("https://example.com/figma.com/design/K/N"))
    }

    @Test("the link-intent pattern claims file, design, board and proto links")
    func linkPattern() throws {
        let regex = try Regex(figmaURLPattern)
        for url in [fileA, fileB, "https://www.figma.com/board/K/B", "http://figma.com/proto/K/P"] {
            #expect(url.contains(regex), "\(url)")
        }
        for url in ["https://www.figma.com/files/recent", "https://example.com/design/K/N"] {
            #expect(!url.contains(regex), "\(url)")
        }
    }

    @Test("figma/links round-trips, a missing name is null, junk entries are skipped")
    func linksCodec() {
        let links = [FigmaLink(url: fileA, name: "A"), FigmaLink(url: fileB, name: nil)]
        #expect(FigmaLink.decode(from: FigmaLink.encode(links)) == links)
        #expect(FigmaLink.decode(from: .array([.string("x"), .object(["name": .string("no url")])])) == [])
        #expect(FigmaLink.decode(from: .object([:])) == [])
    }
}

// MARK: - Extension description (what Work42 reads in the handshake)

@MainActor
@Suite("Figma extension description")
struct FigmaDescriptionTests {
    @Test("the widget is a Work42HostBrowserWidget with spot \"main\" on the shared \"browser\" login")
    func hostBrowser() {
        #expect(FigmaWidget.hostBrowser == HostBrowserDeclaration(spotIDs: ["main"], dataStoreKey: "browser"))
        #expect(FigmaWidget.hostBrowser.spotIDs == [FigmaWidget.spotID])
        #expect(FigmaWidget.hostBrowser.dataStoreKey == HostBrowserDeclaration.sharedDataStoreKey)
    }

    @Test("the handshake keeps the widget id, title and its one link intent, and carries hostBrowser")
    func description() {
        let description = ExtensionWidgetDescription(describing: FigmaWidget())
        #expect(description.id == "figma")
        #expect(description.title == "Figma")
        #expect(description.icon == "square.on.square.dashed")
        #expect(description.linkIntents.count == 1)
        #expect(description.linkIntents.first?.count == 1)
        #expect(description.hostBrowser == HostBrowserDeclaration())
        // A fresh instance has no file, so the 3.7.x session-less path never claims the widget.
        #expect(description.isBrowserBacked == false)
        #expect(description.hasBackgroundAgent == false)
        #expect(description.mcps == nil)
    }
}

// MARK: - Widget behaviour

@MainActor
@Suite("Figma widget", .serialized)
struct FigmaWidgetTests {
    init() { BrowserTabsRegistry.resolve = nil }

    @Test("no attached file: no surface (the empty-state form shows) and no tabs")
    func emptyState() async {
        let browser = RecordingBrowser()
        let widget = await activated(storage: MemoryStorage(), browser: browser)
        #expect(widget.links.isEmpty)
        #expect(widget.browserSurface == nil)
        #expect(widget.displayedURLs.isEmpty)
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(browser.currentTabs.isEmpty)
        widget.deactivate()
    }

    @Test("storage unavailable (Home): stays in the empty state")
    func homeSurface() async {
        let browser = RecordingBrowser()
        let widget = await activated(storage: UnavailableStorage(), browser: browser)
        #expect(widget.links.isEmpty && widget.browserSurface == nil)
        #expect(await widget.attach(urlString: fileA) != nil)   // the write fails and says so
        widget.deactivate()
    }

    @Test("attached files: one tab per file, and a surface on spot \"main\" with the shared login and the full page")
    func attachedTabs() async throws {
        let browser = RecordingBrowser()
        let storage = MemoryStorage(["figma/links": linksValue([fileA, fileB])])
        let widget = await activated(storage: storage, browser: browser)

        #expect(await eventually { browser.currentTabs.map(\.url?.absoluteString) == [fileA, fileB] })
        #expect(browser.currentTabs.map(\.title) == ["My Design", "Second File"])

        let surface = try #require(widget.browserSurface)
        #expect(surface.cacheKey == "main")
        #expect(surface.spec.dataStoreKey == "browser")
        #expect(surface.spec.selector == "")
        #expect(surface.spec.title == "Figma")
        guard case .url(let first) = surface.spec.source else { Issue.record("expected a fixed URL"); return }
        #expect(first.absoluteString == fileA)
        widget.deactivate()
    }

    @Test("attach validates the URL, writes figma/links and adds a tab; attaching twice is a no-op")
    func attach() async {
        let browser = RecordingBrowser()
        let storage = MemoryStorage()
        let widget = await activated(storage: storage, browser: browser)

        #expect(await widget.attach(urlString: "  ") == "URL cannot be empty.")
        #expect(await widget.attach(urlString: "ftp://www.figma.com/design/K/N")?.hasPrefix("Not a valid URL") == true)
        #expect(await widget.attach(urlString: "https://example.com/design/K/N")?.hasPrefix("Not a Figma URL") == true)
        #expect(storage["figma/links"] == nil)

        #expect(await widget.attach(urlString: "  \(fileA)\n") == nil)
        #expect(storage["figma/links"] == linksValue([fileA]))
        #expect(await eventually { browser.currentTabs.map(\.url?.absoluteString) == [fileA] })

        #expect(await widget.attach(urlString: fileA) == nil)
        #expect(widget.links.count == 1)
        widget.deactivate()
    }

    @Test("+ in the tab bar opens the attach sheet; × detaches the file from figma/links")
    func tabBarEvents() async throws {
        let browser = RecordingBrowser()
        let storage = MemoryStorage(["figma/links": linksValue([fileA, fileB])])
        let widget = await activated(storage: storage, browser: browser)
        #expect(await eventually { browser.currentTabs.count == 2 })

        browser.send(.newTabRequested)
        #expect(await eventually { widget.showingAttachForm })

        let tabA = try #require(browser.currentTabs.first { $0.url?.absoluteString == fileA })
        browser.send(.tabClosed(tabA.id))
        #expect(await eventually { storage["figma/links"] == linksValue([fileB]) })
        #expect(await eventually { browser.currentTabs.map(\.url?.absoluteString) == [fileB] })
        widget.deactivate()
    }

    @Test("an opened Figma link shows as a transient tab in front, is not stored, and × just drops it")
    func openLink() async throws {
        let browser = RecordingBrowser()
        let storage = MemoryStorage(["figma/links": linksValue([fileA])])
        let widget = await activated(storage: storage, browser: browser)
        let opened = try #require(URL(string: fileB))

        try await widget.linkIntents[0].perform(opened)
        #expect(await eventually { browser.currentTabs.map(\.url?.absoluteString) == [fileA, fileB] })
        #expect(await eventually { browser.selected == widget.stableTabID(for: fileB) })
        #expect(storage["figma/links"] == linksValue([fileA]))

        browser.send(.tabClosed(widget.stableTabID(for: fileB)))
        #expect(await eventually { browser.currentTabs.map(\.url?.absoluteString) == [fileA] })
        #expect(widget.openedLinkURL == nil)
        #expect(storage["figma/links"] == linksValue([fileA]))
        widget.deactivate()
    }

    @Test("opening an already attached file selects its tab without adding one")
    func openAttached() async throws {
        let browser = RecordingBrowser()
        let widget = await activated(storage: MemoryStorage(["figma/links": linksValue([fileA, fileB])]), browser: browser)
        try await widget.linkIntents[0].perform(try #require(URL(string: fileA)))
        #expect(await eventually { browser.selected == widget.stableTabID(for: fileA) })
        #expect(browser.currentTabs.count == 2)
        widget.deactivate()
    }

    @Test("a file attached out of band (an agent's storage_set) appears as a new tab and comes to the front")
    func refreshFromStorage() async {
        let browser = RecordingBrowser()
        let storage = MemoryStorage(["figma/links": linksValue([fileA])])
        let widget = await activated(storage: storage, browser: browser)
        #expect(await eventually { browser.currentTabs.count == 1 })

        await widget.refreshFromStorage()   // unchanged: no tab churn
        try? await Task.sleep(nanoseconds: 50_000_000)
        let callsBefore = browser.setTabsCalls

        storage["figma/links"] = linksValue([fileA, fileB])
        await widget.refreshFromStorage()
        #expect(await eventually { browser.currentTabs.map(\.url?.absoluteString) == [fileA, fileB] })
        #expect(await eventually { browser.selected == widget.stableTabID(for: fileB) })
        #expect(browser.setTabsCalls > callsBefore)
        widget.deactivate()
    }

    @Test("deactivate stops answering the tab bar and forgets the opened link")
    func deactivate() async throws {
        let browser = RecordingBrowser()
        let widget = await activated(storage: MemoryStorage(["figma/links": linksValue([fileA])]), browser: browser)
        widget.openLink(try #require(URL(string: fileB)))
        widget.deactivate()
        #expect(widget.openedLinkURL == nil)
        browser.send(.newTabRequested)
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(widget.showingAttachForm == false)
    }
}
