// FirebaseSamePageTests.swift — same-page Console links and the plain comment label across the extension boundary
// (SDK 3.9.0, WOR-947 / WOR-936.8, the rest of WOR-935).
//
// The SDK's real host link and extension runtime ask the firebase extension `extension.isSamePage` for each of the four
// widgets, within Work42's deadline; and the real widget view draws its spot with no selection resolver, so a comment keeps the
// page-title label.

import AppKit
import Foundation
import SwiftUI
import Testing
import Work42Extension
import Work42PluginKit
@testable import Firebase

/// Work42 and the firebase extension over memory, as the 3.9.0 app runs them. Every widget reads the project list from a
/// temporary file, never the real ~/.work42/firebase.
@MainActor
final class FirebaseExtensionPair {
    let link: ExtensionHostLink
    let runtime: Work42ExtensionRuntime

    init(configDirectory: URL) {
        let runtime = Work42ExtensionRuntime(
            widgets: FirebaseProduct.all.map { product in
                ExtensionWidgetFactory(product.widgetId) {
                    FirebaseConsoleWidget(product: product, store: temporaryStore([], in: configDirectory))
                }
            },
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

    func isSamePage(_ product: FirebaseProduct, _ url: String, as page: String) async -> Bool {
        await link.isSamePage(URL(string: url)!, as: URL(string: page)!, widgetId: product.widgetId, sessionId: "s1")
    }
}

/// What `BrowserSurfaceSpot` tells Work42Extension about the spot it draws: whether it has a resolver, then the report.
@MainActor
final class SpotLog {
    var handed: [(spotId: String, hasResolver: Bool)] = []
    var reports: [String] = []
}

/// Turns the main run loop once, so AppKit lays out and SwiftUI delivers geometry changes.
private func spinRunLoop() { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }

private let console = "https://console.firebase.google.com"

@MainActor
@Suite("firebase on SDK 3.9.0: same-page Console links and the plain comment label", .serialized)
struct FirebaseSamePageTests {
    init() { BrowserTabsRegistry.resolve = nil }

    @Test("a link in the same project and product stays in the tab, for every widget (QA 10)")
    func sameProjectAndProductStays() async {
        let dir = makeTempDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let pair = FirebaseExtensionPair(configDirectory: dir)
        for product in FirebaseProduct.all {
            let page = product.consoleURL(projectId: "my-app")!.absoluteString
            let segment = product.linkSegment
            for link in ["\(console)/project/my-app/\(segment)",
                         "\(console)/project/my-app/\(segment)/some/deeper/page",
                         "\(console)/project/my-app/\(segment)?hl=en#tab",
                         "\(console)/u/0/project/my-app/\(segment)/x",
                         "HTTPS://CONSOLE.FIREBASE.GOOGLE.COM/project/my-app/\(segment)"] {
                #expect(await pair.isSamePage(product, link, as: page), "\(product.id): \(link)")
            }
            // A project ID with characters that are percent-encoded in the page's URL.
            let dotted = product.consoleURL(projectId: "dom.com:proj")!.absoluteString
            #expect(await pair.isSamePage(product, "\(console)/project/dom.com%3Aproj/\(segment)/y", as: dotted), "\(product.id)")
        }
    }

    @Test("another product or another project opens its own tab (QA 10)")
    func otherProductOrProjectOpensATab() async {
        let dir = makeTempDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let pair = FirebaseExtensionPair(configDirectory: dir)
        for product in FirebaseProduct.all {
            let page = product.consoleURL(projectId: "my-app")!.absoluteString
            for other in FirebaseProduct.all where other != product {
                let link = other.consoleURL(projectId: "my-app")!.absoluteString
                #expect(await !pair.isSamePage(product, link, as: page), "\(product.id) → \(other.id)")
            }
            #expect(await !pair.isSamePage(product, product.consoleURL(projectId: "other-app")!.absoluteString, as: page))
            for link in ["\(console)/project/my-app/storage", "\(console)/project/my-app/overview"] {
                #expect(await !pair.isSamePage(product, link, as: page), "\(product.id): \(link)")
            }
        }
    }

    @Test("malformed or foreign URLs are never the same page, on either side, and never an error")
    func malformedURLs() async {
        let dir = makeTempDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let pair = FirebaseExtensionPair(configDirectory: dir)
        let product = FirebaseProduct.firestore
        let page = product.consoleURL(projectId: "my-app")!.absoluteString
        for link in ["http://console.firebase.google.com/project/my-app/firestore",
                     "https://console.firebase.google.com.evil.com/project/my-app/firestore",
                     "https://evil.com/console.firebase.google.com/project/my-app/firestore",
                     "https://example.com/project/my-app/firestore",
                     "\(console)/project//firestore", "\(console)/project/my-app", "\(console)/project/my-app/",
                     "\(console)/u/x/project/my-app/firestore", "\(console)/", "about:blank", "mailto:yan@example.com"] {
            #expect(await !pair.isSamePage(product, link, as: page), "\(link)")
            #expect(await !pair.isSamePage(product, page, as: link), "page \(link)")
        }
    }

    @Test("the answer comes within Work42's 300 ms deadline; a silent extension falls back to a new tab")
    func deadline() async {
        #expect(ExtensionHostLink.samePageDeadline == .milliseconds(300))
        let dir = makeTempDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let pair = FirebaseExtensionPair(configDirectory: dir)
        let page = FirebaseProduct.auth.consoleURL(projectId: "my-app")!.absoluteString
        // The fallback is false, so true can only be the extension's answer, in time.
        let started = ContinuousClock.now
        for _ in 0..<20 {
            #expect(await pair.isSamePage(.auth, "\(console)/project/my-app/authentication/providers", as: page))
        }
        #expect(ContinuousClock.now - started < .seconds(6))

        let silent = ExtensionHostLink(transport: ClosureExtensionTransport { _, _ in })
        #expect(await !silent.isSamePage(URL(string: "\(console)/project/my-app/authentication/providers")!,
                                         as: URL(string: page)!, widgetId: FirebaseProduct.auth.widgetId, sessionId: "s1",
                                         deadline: .milliseconds(50)))
    }

    @Test("the widget draws its spot with no selection resolver: comments keep the page-title label (QA 11)")
    func spotHasNoResolver() async throws {
        let dir = makeTempDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let widget = FirebaseConsoleWidget(product: .crashlytics, store: temporaryStore([entry("my-app", "My App")], in: dir))
        let spot = SpotLog()
        let reporter = HostBrowserSpotReporter(
            report: { spotId, _, _ in spot.reports.append(spotId) },
            selectionResolver: { spotId, resolver in spot.handed.append((spotId: spotId, hasResolver: resolver != nil)) })
        let services = SessionServices(composer: StubComposer(), shell: RecordingShell(WidgetShellResult(stdout: "", stderr: "", exitCode: 0)),
                                       intents: StubIntents(), storage: UnusedStorage(), pill: StubPill(), sessionId: "s1")

        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hosting = NSHostingView(rootView: widget.makeView(services: services).environment(\.hostBrowserSpotReporter, reporter))
        hosting.frame = window.contentLayoutRect
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        #expect(await waitUntil(timeout: 3) {
            spinRunLoop()
            return !spot.reports.isEmpty
        })
        #expect(spot.reports.first == FirebaseConsoleWidget.browserCacheKey)
        let first = try #require(spot.handed.first)
        #expect(first.spotId == "main" && !first.hasResolver, "no resolver: the spot sends no hasSelectionResolver")
    }
}
