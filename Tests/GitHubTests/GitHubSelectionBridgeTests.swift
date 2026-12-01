// GitHubSelectionBridgeTests.swift — the PR browser's comment label and same-PR links across the extension boundary
// (SDK 3.9.0, WOR-947 / WOR-936.8, the rest of WOR-935).
//
// The real widget view hands its `selectionResolver` to the spot Work42 draws (so the spot says `hasSelectionResolver`), the
// resolver's labels and fallbacks, and the SDK's real host link and extension runtime asking `extension.resolveSelection`
// and `extension.isSamePage` of the github extension, with their bounds.

import AppKit
import Foundation
import SwiftUI
import Testing
import Work42PluginKit
@testable import Work42Extension
@testable import GitHub

// MARK: - Fakes

/// A `gh` that does not answer until `release()`: a `gh pr diff` slower than Work42's bound. Then it fails.
nonisolated final class GatedShell: WidgetShellService, @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var open = false
    private var count = 0

    var calls: Int { lock.withLock { count } }

    func run(command: String) async throws -> WidgetShellResult {
        await withCheckedContinuation { continuation in
            let now = lock.withLock {
                count += 1
                if open { return true }
                waiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
        return WidgetShellResult(stdout: "", stderr: "too late", exitCode: 1)
    }

    func release() {
        let pending = lock.withLock { open = true; defer { waiters = [] }; return waiters }
        for waiter in pending { waiter.resume() }
    }
}

/// A shell Work42 refused (no `run-commands`): every call throws.
nonisolated struct RefusedShell: WidgetShellService {
    func run(command: String) async throws -> WidgetShellResult {
        throw WidgetServiceError(message: "not permitted: run-commands")
    }
}

nonisolated struct NoComposer: WidgetComposerService {
    func insert(text: String) async throws {}
    func attach(sourceLabel: String, excerpt: String, body: String) async throws {}
    func clearCommentableSelection() async throws {}
}

nonisolated struct NoIntents: WidgetIntentsService {
    func execute(id: String, params: [String: WidgetJSONValue]) async throws {}
}

/// What `BrowserSurfaceSpot` tells Work42Extension about the spot it draws: the resolver it was built with, then the report.
@MainActor
final class SpotRecorder {
    var handed: [(spotId: String, resolver: WebSelectionResolver?)] = []
    var reports: [(spotId: String, url: URL?)] = []

    var reporter: HostBrowserSpotReporter {
        HostBrowserSpotReporter(
            report: { [weak self] spotId, spec, _ in self?.reports.append((spotId: spotId, url: spec?.url)) },
            selectionResolver: { [weak self] spotId, resolver in self?.handed.append((spotId: spotId, resolver: resolver)) })
    }
}

/// Work42 and the github extension over memory, as the 3.9.0 app runs them: the SDK's real host link and extension runtime.
@MainActor
final class GitHubExtensionPair {
    let link: ExtensionHostLink
    let runtime: Work42ExtensionRuntime
    /// The scenes the runtime tracks (it holds them weakly, as the extension's scene views do).
    private var scenes: [ExtensionSceneSpots] = []

    init() {
        let runtime = Work42ExtensionRuntime(widgets: [ExtensionWidgetFactory("github") { GitHubPRWidget() },
                                                       ExtensionWidgetFactory("github-prs") { GitHubPRsWidget() }],
                                             sessionHooks: nil)
        self.runtime = runtime
        let link = ExtensionHostLink(transport: ClosureExtensionTransport { data, reply in
            Task { @MainActor in reply(await runtime.handle(encoded: data)) }
        })
        link.server.authorizeCall = { _, _ in }
        self.link = link
        let channel = ExtensionChannel(transport: ClosureExtensionTransport { data, reply in
            Task { @MainActor in reply(await link.handleIncoming(data)) }
        })
        link.server.push = { event in channel.deliver(event) }
        runtime.connect(channel)
    }

    /// A scene of `widgetId` in session s1 whose surface reported spot "main" with `resolver`, as `BrowserSurfaceSpot` does.
    func showSpot(widgetId: String = "github", resolver: WebSelectionResolver?) {
        let spots = ExtensionSceneSpots()
        spots.attached(widgetId: widgetId, sessionId: "s1", surface: nil)
        spots.setSelectionResolver(resolver, spotId: "main")
        runtime.track(spots)
        scenes.append(spots)
    }

    func isSamePage(_ url: String, as page: String, widgetId: String = "github") async -> Bool {
        await link.isSamePage(URL(string: url)!, as: URL(string: page)!, widgetId: widgetId, sessionId: "s1")
    }
}

// MARK: - Helpers

private let pullRequest = "https://github.com/work42-ai/work42/pull/7"
private let pageTitle = "Show the badge by yan · Pull Request #7 · work42-ai/work42"

/// `gh pr diff 7` for one file: new-side lines 10–15, two of them added (12 and 13).
private let diff = """
diff --git a/Sources/App/Widget.swift b/Sources/App/Widget.swift
index 1111111..2222222 100644
--- a/Sources/App/Widget.swift
+++ b/Sources/App/Widget.swift
@@ -10,4 +10,6 @@ struct Widget {
     let id: String
     let title: String
+    let icon: String
+    let badge: Int?
     var body: some View {
         Text(title)
"""

private func succeeded(_ stdout: String) -> WidgetShellResult { WidgetShellResult(stdout: stdout, stderr: "", exitCode: 0) }
private let signedOut = WidgetShellResult(stdout: "", stderr: "To get started with GitHub CLI, please run:  gh auth login",
                                          exitCode: 4)

private func services(_ shell: any WidgetShellService) -> SessionServices {
    SessionServices(composer: NoComposer(), shell: shell, intents: NoIntents(), storage: MemoryStorage([:]), pill: NoPill(),
                    sessionId: "s1")
}

@MainActor
private func selection(_ text: String = "let icon: String\nlet badge: Int?", page: String? = pullRequest + "/files",
                       path: String? = "Sources/App/Widget.swift") -> WebSelection {
    WebSelection(text: text, viewRect: CGRect(x: 10, y: 20, width: 200, height: 32), pageURL: page.flatMap(URL.init(string:)),
                 pageTitle: pageTitle, domContext: path.map { ["path": $0] } ?? [:])
}

/// Turns the main run loop once, so AppKit lays out and SwiftUI delivers geometry changes.
private func spinRunLoop() { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }

/// Waits (at most 3 s) until `condition` holds, turning the run loop.
@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<300 {
        if condition() { return true }
        spinRunLoop()
        await Task.yield()
    }
    return condition()
}

/// Draws `view` the way an extension scene does when Work42 draws its browsers: with a spot reporter in the environment.
/// The window is never ordered on screen.
@MainActor
func drawAsExtensionScene(_ view: AnyView, reporter: HostBrowserSpotReporter) -> NSWindow {
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let hosting = NSHostingView(rootView: view.environment(\.hostBrowserSpotReporter, reporter))
    hosting.frame = window.contentLayoutRect
    window.contentView = hosting
    hosting.layoutSubtreeIfNeeded()
    return window
}

// MARK: - The precise label (QA 8)

@Suite("github on SDK 3.9.0: the PR browser's comment label", .serialized)
@MainActor
struct GitHubSelectionLabelTests {

    @Test("the PR browser hands its resolver to the spot Work42 draws, before the report: the spot says it has one")
    func viewHandsResolverToTheSpot() async throws {
        let widget = GitHubPRWidget()
        widget.openLink(URL(string: pullRequest)!)
        let recorder = SpotRecorder()
        let shell = ScriptedShell([("gh pr diff", succeeded(diff))])
        let window = drawAsExtensionScene(widget.makeView(services: services(shell)), reporter: recorder.reporter)
        defer { window.close() }

        #expect(await eventually { !recorder.reports.isEmpty })
        let handed = try #require(recorder.handed.first)
        #expect(handed.spotId == GitHubPRWidget.browserCacheKey && recorder.reports.first?.spotId == "main")
        #expect(recorder.reports.first?.url?.absoluteString == pullRequest)
        let resolver = try #require(handed.resolver, "the github spot must carry a resolver (hasSelectionResolver: true)")

        // It is the widget's own resolver: it runs gh through the scene's services and labels the selection.
        let label = await resolver(selection())
        #expect(label?.sourceLabel == "PR #7 · Sources/App/Widget.swift:L12–L13")
        #expect(shell.commands.count == 1 && shell.commands[0].hasSuffix("gh pr diff 7 --repo 'work42-ai/work42'"))
    }

    @Test("a selection in the diff gets \"PR #N · path:Lx–Ly\" (one line: \"Lx\"), the excerpt stays the raw text")
    func preciseLabel() async {
        let resolver = makeGitHubSelectionResolver(services: services(ScriptedShell([("gh pr diff", succeeded(diff))])))
        #expect(await resolver(selection())?.sourceLabel == "PR #7 · Sources/App/Widget.swift:L12–L13")
        #expect(await resolver(selection("    let badge: Int?"))?.sourceLabel == "PR #7 · Sources/App/Widget.swift:L13")
        // A context line on the new side, without a DOM hint: the only file that has it.
        #expect(await resolver(selection("Text(title)", path: nil))?.sourceLabel == "PR #7 · Sources/App/Widget.swift:L15")
        #expect(await resolver(selection())?.excerpt == nil, "the raw selection is kept as the excerpt")
    }

    @Test("gh signed out, missing or refused: \"PR #N · File.swift\" from the DOM hint, else \"PR #N\"; never an error")
    func degradesWithoutGh() async {
        for shell in [ScriptedShell([("gh pr diff", signedOut)]) as any WidgetShellService,
                      ScriptedShell([("gh", WidgetShellResult(stdout: "", stderr: "gh: command not found", exitCode: 127))]),
                      RefusedShell()] {
            let resolver = makeGitHubSelectionResolver(services: services(shell))
            #expect(await resolver(selection())?.sourceLabel == "PR #7 · Widget.swift")
            #expect(await resolver(selection(path: nil))?.sourceLabel == "PR #7")
        }
        // gh answers, but the selection is not in the diff (a PR comment, the description).
        let resolver = makeGitHubSelectionResolver(services: services(ScriptedShell([("gh pr diff", succeeded(diff))])))
        #expect(await resolver(selection("Looks good to me", path: nil))?.sourceLabel == "PR #7")
        #expect(await resolver(selection("Looks good to me"))?.sourceLabel == "PR #7 · Widget.swift")
    }

    @Test("not a PR page, or a malformed or unsafe URL: nil (the page-title label), and gh is never run")
    func nonPRPagesDecline() async {
        let shell = ScriptedShell([("gh pr diff", succeeded(diff))])
        let resolver = makeGitHubSelectionResolver(services: services(shell))
        for page in ["https://github.com/work42-ai/work42", "https://github.com/work42-ai/work42/issues/7",
                     "https://github.com/work42-ai/work42/pulls", "https://github.com/work42-ai/work42/pull/abc",
                     "https://github.com/work42-ai/work42/pull/0", "https://github.com/work42-ai/work42/pull/-3",
                     "https://example.com/work42-ai/work42/pull/7", "https://github.com.evil.com/work42-ai/work42/pull/7",
                     "https://github.com/o$(touch%20/tmp/pwned)/r/pull/7", "https://github.com/../r/pull/7",
                     "about:blank", "not a url"] {
            #expect(await resolver(selection(page: page)) == nil, "\(page)")
        }
        #expect(await resolver(selection(page: nil)) == nil, "no page URL")
        #expect(shell.commands.isEmpty, "\(shell.commands)")
    }

    @Test("the gh command is rebuilt from the validated ref: query, fragment and sub-route never reach the shell")
    func commandIsRebuilt() async {
        let shell = ScriptedShell([("gh pr diff", succeeded(diff))])
        let resolver = makeGitHubSelectionResolver(services: services(shell))
        _ = await resolver(selection(page: pullRequest + "/files?x=';touch /tmp/pwned;'#diff-abc"))
        #expect(shell.commands.count == 1)
        #expect(shell.commands.allSatisfy { $0.hasPrefix("export PATH=") && !$0.contains("touch") && !$0.contains("#diff") })
        #expect(shell.commands.first?.hasSuffix("&& gh pr diff 7 --repo 'work42-ai/work42'") == true)
    }

    @Test("github-prs draws its browser with no resolver: its comments keep the page-title label (QA 11)")
    func prsBoardHasNoResolver() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("github/extension/Sources/GitHubPRsWidget.swift"), encoding: .utf8)
        #expect(!source.contains("selectionResolver"))
    }
}

// MARK: - Across the boundary: Work42 asks the extension

@Suite("github on SDK 3.9.0: Work42 asks the extension for the label and same-PR links", .serialized)
@MainActor
struct GitHubSelectionBridgeTests {

    @Test("Work42's browser over the spot gets the plugin's label through extension.resolveSelection (QA 8)")
    func labelThroughTheLink() async {
        let pair = GitHubExtensionPair()
        let shell = ScriptedShell([("gh pr diff", succeeded(diff))])
        pair.showSpot(resolver: makeGitHubSelectionResolver(services: services(shell)))

        let hostResolver = pair.link.selectionResolver(spotId: "main", surface: nil, widgetId: "github", sessionId: "s1")
        let card = await resolveSelectionAnnotation(selection(), fallbackLabel: pageTitle, resolver: hostResolver)
        #expect(card.sourceLabel == "PR #7 · Sources/App/Widget.swift:L12–L13")
        #expect(card.excerpt == "let icon: String\nlet badge: Int?")
        #expect(shell.commands.count == 1, "gh runs in the extension, through the scene's services")
    }

    @Test("gh signed out through the link: the degraded PR label, and the comment is still added (QA 8)")
    func signedOutThroughTheLink() async {
        let pair = GitHubExtensionPair()
        pair.showSpot(resolver: makeGitHubSelectionResolver(services: services(ScriptedShell([("gh pr diff", signedOut)]))))
        let hostResolver = pair.link.selectionResolver(spotId: "main", surface: nil, widgetId: "github", sessionId: "s1")
        let card = await resolveSelectionAnnotation(selection(path: nil), fallbackLabel: pageTitle, resolver: hostResolver)
        #expect(card.sourceLabel == "PR #7" && card.excerpt == "let icon: String\nlet badge: Int?")
    }

    @Test("a non-PR page, a spot without a resolver, another session or widget: the page-title label")
    func pageTitleFallbacks() async {
        let pair = GitHubExtensionPair()
        let shell = ScriptedShell([("gh pr diff", succeeded(diff))])
        pair.showSpot(resolver: makeGitHubSelectionResolver(services: services(shell)))
        pair.showSpot(widgetId: "github-prs", resolver: nil)

        func label(_ selection: WebSelection, widgetId: String = "github", sessionId: String = "s1") async -> String {
            let resolver = pair.link.selectionResolver(spotId: "main", surface: nil, widgetId: widgetId, sessionId: sessionId)
            return await resolveSelectionAnnotation(selection, fallbackLabel: pageTitle, resolver: resolver).sourceLabel
        }
        #expect(await label(selection(page: "https://github.com/work42-ai/work42/issues/7")) == pageTitle)
        #expect(await label(selection(), widgetId: "github-prs") == pageTitle)
        #expect(await label(selection(), sessionId: "s2") == pageTitle)
        #expect(shell.commands.isEmpty)
    }

    @Test("a gh pr diff slower than Work42's bound: the page-title label at the bound, the comment is kept; the late answer is dropped")
    func slowGhIsBounded() async {
        let pair = GitHubExtensionPair()
        let shell = GatedShell()
        pair.showSpot(resolver: makeGitHubSelectionResolver(services: services(shell)))
        // The app's bound is 10 s (`selectionResolveTimeout`); a short one here, the same code path.
        #expect(ExtensionHostLink.selectionResolveTimeout == .seconds(10))
        let bounded: WebSelectionResolver = { selection in
            await pair.link.resolveSelection(selection, spotId: "main", surface: nil, widgetId: "github", sessionId: "s1",
                                             timeout: .milliseconds(200))
        }
        let started = ContinuousClock.now
        let card = await resolveSelectionAnnotation(selection(), fallbackLabel: pageTitle, resolver: bounded)
        let waited = ContinuousClock.now - started
        #expect(card.sourceLabel == pageTitle && card.excerpt == "let icon: String\nlet badge: Int?")
        #expect(waited >= .milliseconds(150) && waited < .seconds(5), "answered at the bound: \(waited)")
        #expect(shell.calls == 1, "gh was asked and was still running")
        shell.release()
    }

    @Test("isSamePage through extension.isSamePage: the PR's files, commits, checks and anchors stay in the tab (QA 9)")
    func samePullRequestStays() async {
        let pair = GitHubExtensionPair()
        for (link, page) in [(pullRequest + "/files", pullRequest),
                             (pullRequest + "/commits", pullRequest),
                             (pullRequest + "/commits/0123abcd", pullRequest + "/files"),
                             (pullRequest + "/checks?check_run_id=42", pullRequest),
                             (pullRequest + "#discussion_r123", pullRequest + "/files#diff-1"),
                             (pullRequest, pullRequest + "/checks"),
                             ("https://github.com/Work42-AI/Work42/pull/7/files", pullRequest),
                             ("https://www.github.com/work42-ai/work42/pull/7/files", pullRequest),
                             ("http://github.com/work42-ai/work42/pull/7/files", pullRequest)] {
            #expect(await pair.isSamePage(link, as: page), "\(link) on \(page)")
        }
    }

    @Test("isSamePage: another PR, repository, issue or host opens a new tab (QA 9)")
    func otherPagesOpenATab() async {
        let pair = GitHubExtensionPair()
        for link in ["https://github.com/work42-ai/work42/pull/8", "https://github.com/work42-ai/work42/pull/70/files",
                     "https://github.com/work42-ai/other/pull/7", "https://github.com/someone/work42/pull/7",
                     "https://github.com/work42-ai/work42", "https://github.com/work42-ai/work42/pulls",
                     "https://github.com/work42-ai/work42/issues/7", "https://github.com/work42-ai/work42/commit/0123abcd",
                     "https://gist.github.com/work42-ai/work42/pull/7", "https://github.com.evil.com/work42-ai/work42/pull/7"] {
            #expect(await !pair.isSamePage(link, as: pullRequest), "\(link)")
        }
    }

    @Test("isSamePage with malformed URLs: never the same page, never an error")
    func malformedURLs() async {
        let pair = GitHubExtensionPair()
        for (link, page) in [("https://github.com/work42-ai/work42/pull/abc/files", "https://github.com/work42-ai/work42/pull/abc"),
                             ("https://github.com/work42-ai/work42/pull/", pullRequest),
                             ("https://github.com/work42-ai/work42/pull", pullRequest),
                             ("ftp://github.com/work42-ai/work42/pull/7/files", pullRequest),
                             ("mailto:yan@example.com", pullRequest),
                             ("about:blank", pullRequest),
                             (pullRequest + "/files", "about:blank"),
                             ("https://github.com", "https://github.com")] {
            #expect(await !pair.isSamePage(link, as: page), "\(link) on \(page)")
        }
    }

    @Test("isSamePage answers within Work42's 300 ms deadline; a silent extension falls back to a new tab")
    func samePageDeadline() async {
        #expect(ExtensionHostLink.samePageDeadline == .milliseconds(300))
        let pair = GitHubExtensionPair()
        // Only the extension's answer can be true (the fallback is false), so true means it beat the deadline.
        let started = ContinuousClock.now
        for _ in 0..<20 { #expect(await pair.isSamePage(pullRequest + "/files", as: pullRequest)) }
        #expect(ContinuousClock.now - started < .seconds(6))

        let silent = ExtensionHostLink(transport: ClosureExtensionTransport { _, _ in })
        #expect(await !silent.isSamePage(URL(string: pullRequest + "/files")!, as: URL(string: pullRequest)!,
                                         widgetId: "github", sessionId: "s1", deadline: .milliseconds(50)))
    }

    @Test("github-prs claims no links and answers isSamePage false (it keeps the protocol default)")
    func prsBoardNeverSamePage() async {
        let pair = GitHubExtensionPair()
        #expect(await !pair.isSamePage(pullRequest + "/files", as: pullRequest, widgetId: "github-prs"))
    }
}
