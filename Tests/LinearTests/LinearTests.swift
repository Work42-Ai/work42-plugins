import Foundation
import Testing
import Work42Extension
import Work42PluginKit
@testable import Linear

// MARK: - Fakes

/// Answers each command from `responses` (first matching substring wins; unmatched commands exit 1) and records it.
nonisolated final class ScriptedShell: WidgetShellService, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private let table: [(match: String, result: WidgetShellResult)]

    init(_ responses: [(String, WidgetShellResult)] = []) { table = responses.map { (match: $0.0, result: $0.1) } }

    var commands: [String] { lock.withLock { log } }

    func run(command: String) async throws -> WidgetShellResult {
        lock.withLock {
            log.append(command)
            return table.first { command.contains($0.match) }?.result
                ?? WidgetShellResult(stdout: "", stderr: "unexpected", exitCode: 1)
        }
    }
}

/// Who Work42 runs a call as: set by the host's `runAs` around a call made during a press, as Work42 sets
/// `IntentCallerContext`. Nil: the Mac's own person.
nonisolated enum PressingPerson {
    @TaskLocal static var id: String?
    static var current: String { id ?? "mac" }
}

/// Session storage by "namespace/key", with per-person values by "<person>/<key>", written for whoever the call runs as
/// (`PressingPerson`). Plain writes land in `namespace`.
nonisolated final class MemoryStorage: WidgetStorageService, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: WidgetJSONValue]
    private var personValues: [String: WidgetJSONValue] = [:]
    private let namespace: String

    init(_ values: [String: WidgetJSONValue] = [:], namespace: String = "plan") {
        self.values = values
        self.namespace = namespace
    }

    func value(_ address: String) -> WidgetJSONValue? { lock.withLock { values[address] } }
    func put(_ address: String, _ value: WidgetJSONValue?) { lock.withLock { values[address] = value } }
    /// "<person>/<key>" of every per-person value.
    var personKeys: [String] { lock.withLock { personValues.keys.sorted() } }

    func get(namespace: String, key: String) async throws -> WidgetJSONValue? { lock.withLock { values["\(namespace)/\(key)"] } }
    func list(namespace: String) async throws -> [String: WidgetJSONValue] { [:] }
    func set(key: String, value: WidgetJSONValue) async throws { put("\(namespace)/\(key)", value) }
    func delete(key: String) async throws { put("\(namespace)/\(key)", nil) }
    func setPerson(key: String, value: WidgetJSONValue) async throws {
        let who = PressingPerson.current
        lock.withLock { personValues["\(who)/\(key)"] = value }
    }
    func deletePerson(key: String) async throws {
        let who = PressingPerson.current
        lock.withLock { personValues["\(who)/\(key)"] = nil }
    }
    func people(key: String) async throws -> [String: WidgetJSONValue] {
        lock.withLock {
            Dictionary(uniqueKeysWithValues: personValues.compactMap { entry in
                entry.key.hasSuffix("/\(key)") ? (String(entry.key.dropLast(key.count + 1)), entry.value) : nil
            })
        }
    }
}

/// The `work42-session` tools as the agent and the Spec widget call them: records every call (and who it ran as), applies
/// storage_set / storage_delete to `storage`, and answers session_show with `sessionShow`.
nonisolated final class RecordingTools: WidgetToolService, @unchecked Sendable {
    struct Call { let server: String; let tool: String; let arguments: [String: WidgetJSONValue]; var person = "mac" }
    private let lock = NSLock()
    private var log: [Call] = []
    private let storage: MemoryStorage?
    private let sessionShow: WidgetJSONValue

    init(storage: MemoryStorage? = nil, sessionShow: WidgetJSONValue = .object([:])) {
        self.storage = storage
        self.sessionShow = sessionShow
    }

    var calls: [Call] { lock.withLock { log } }

    func listTools() async throws -> [WidgetToolInfo] { [] }

    func call(server: String, tool: String, arguments: [String: WidgetJSONValue],
              session: String?) async throws -> WidgetJSONValue {
        let who = PressingPerson.current
        lock.withLock { log.append(Call(server: server, tool: tool, arguments: arguments, person: who)) }
        if case .string(let address)? = arguments["key"] {
            if tool == "storage_set" { storage?.put(address, arguments["value"]) }
            if tool == "storage_delete" { storage?.put(address, nil) }
        }
        return tool == "session_show" ? sessionShow : .object(["status": .string("ok")])
    }
}

nonisolated struct StubComposer: WidgetComposerService {
    func insert(text: String) async throws {}
    func attach(sourceLabel: String, excerpt: String, body: String) async throws {}
    func clearCommentableSelection() async throws {}
}

nonisolated struct StubIntents: WidgetIntentsService {
    func execute(id: String, params: [String: WidgetJSONValue]) async throws {}
}

nonisolated struct NoPill: WidgetPillService {
    func present(widgetId: String, sessionId: String) async throws {}
    func dismiss(widgetId: String) async throws {}
    func isPresented(widgetId: String) async throws -> Bool { false }
}

/// The widget's browser as Work42 holds it: records the last tabs it was given.
nonisolated final class RecordingBrowser: BrowserTabsService, @unchecked Sendable {
    private let lock = NSLock()
    private var _tabs: [BrowserTab] = []
    private let eventStream: AsyncStream<BrowserEvent>
    private let eventContinuation: AsyncStream<BrowserEvent>.Continuation

    init() { (eventStream, eventContinuation) = AsyncStream.makeStream(of: BrowserEvent.self) }

    var currentTabs: [BrowserTab] { lock.withLock { _tabs } }

    func setTabs(_ tabs: [BrowserTab]) async throws { lock.withLock { _tabs = tabs } }
    func selectTab(_ id: UUID) async throws {}
    func updateTab(_ id: UUID, title: String?, url: URL?, icon: String?) async throws {}
    var tabs: AsyncStream<BrowserTabsState> { AsyncStream { $0.finish() } }
    var events: AsyncStream<BrowserEvent> { eventStream }
}

// MARK: - Helpers

private func services(storage: MemoryStorage, shell: ScriptedShell = ScriptedShell(), tools: RecordingTools,
                      actor: WidgetCollaborator = .solo) -> SessionServices {
    SessionServices(composer: StubComposer(), shell: shell, intents: StubIntents(), storage: storage, pill: NoPill(),
                    tools: tools, sessionId: "s1", actor: actor)
}

/// Waits (at most 2 s) until `condition` holds.
private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

private let specURL = "https://linear.app/work42/document/wor-1-spec-2838a00c306b"

/// A session with one issue, its spec document and one sub-issue: Approve Plan's preconditions.
private func readyStorage() -> MemoryStorage {
    MemoryStorage([
        "linear/issue_keys": .array([.string("WOR-1")]),
        "linear/issues/WOR-1/spec_doc": .object(["slug": .string("2838a00c306b"), "url": .string(specURL)]),
        "plan/subtasks": .array([.object(["id": .string("WOR-2"), "title": .string("Do it"), "done": .bool(false)])]),
    ])
}

private var repositoryRoot: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
}

private func file(_ path: String) throws -> String {
    try String(contentsOf: repositoryRoot.appendingPathComponent(path), encoding: .utf8)
}

// MARK: - Host-drawn browsers

@MainActor
@Suite("linear42 widgets on the extension runtime")
struct LinearExtensionTests {
    @Test("every widget declares a Work42-drawn browser: spot \"main\", the Browser widget's login")
    func hostBrowserDeclarations() {
        let expected = HostBrowserDeclaration(spotIDs: ["main"], dataStoreKey: "browser")
        #expect(LinearIssueWidget.hostBrowser == expected)
        #expect(LinearSpecWidget.hostBrowser == expected)
        #expect(LinearTestingWidget.hostBrowser == expected)
        #expect(LinearQAWidget.hostBrowser == expected)
        #expect(LinearMyIssuesWidget.hostBrowser == expected)
    }

    @Test("each surface uses the declared spot and login, and there is none before there is a page")
    func surfacesUseTheSpot() throws {
        let config = Linear42Config(workspace: "work42", defaultTeam: "WOR", pollSeconds: 60, stageStates: [:])

        let issue = LinearIssueWidget()
        issue.config = .success(config)
        issue.isLoading = false
        #expect(issue.browserSurface == nil)
        issue.attachedKeys = ["WOR-1"]
        let issueSurface = try #require(issue.browserSurface)
        #expect(issueSurface.cacheKey == "main")
        #expect(issueSurface.spec.dataStoreKey == "browser")
        if case .url(let url) = issueSurface.spec.source { #expect(url.absoluteString == "https://linear.app/work42/issue/WOR-1") }

        let testing = LinearTestingWidget()
        #expect(testing.browserSurface == nil)
        testing.docs = [(key: "WOR-1", url: URL(string: specURL)!)]
        #expect(testing.browserSurface?.cacheKey == "main")

        let qa = LinearQAWidget()
        qa.docs = [(key: "WOR-1", url: URL(string: specURL)!)]
        #expect(qa.browserSurface?.cacheKey == "main")

        let spec = LinearSpecWidget()
        spec.docs = [(key: "WOR-1", url: URL(string: specURL)!)]
        #expect(spec.browserSurface?.cacheKey == "main")

        let mine = LinearMyIssuesWidget()
        mine.config = .failure(.invalidJSON)
        #expect(mine.browserSurface == nil)
        mine.config = .success(config)
        #expect(mine.browserSurface?.cacheKey == "main")
        #expect(mine.myIssuesURL?.absoluteString == "https://linear.app/work42/my-issues/assigned")
    }

    @Test("the handshake: ids, link intents, intents, the sync agent, and hostBrowser on every widget")
    func handshake() {
        let issue = ExtensionWidgetDescription(describing: LinearIssueWidget())
        #expect(issue.id == "linear-issue" && issue.title == "Issue Details")
        #expect(issue.hasBackgroundAgent)
        #expect(issue.linkIntents.count == 1)
        #expect(issue.hostBrowser != nil)

        let spec = ExtensionWidgetDescription(describing: LinearSpecWidget())
        #expect(spec.intents.map(\.name) == ["approvePlan"])
        #expect(spec.intents.first?.requires == "approve")
        #expect(spec.scopes.map(\.id) == ["use", "approve"])
        #expect(spec.hostBrowser != nil && !spec.hasBackgroundAgent)

        for widget in [ExtensionWidgetDescription(describing: LinearTestingWidget()),
                       ExtensionWidgetDescription(describing: LinearQAWidget())] {
            #expect(widget.linkIntents.count == 1)
            #expect(widget.hostBrowser != nil)
        }

        let mine = ExtensionWidgetDescription(describing: LinearMyIssuesWidget())
        #expect(mine.id == "linear-my-issues")
        #expect(mine.intents.map(\.name) == ["start-linear-session"])
        #expect(mine.linkIntents.isEmpty)
        #expect(mine.hostBrowser != nil)
    }

    @Test("a stored spec document shows as a tab on the instance's own browser after activation")
    func activationDrivesTabs() async {
        let browser = RecordingBrowser()
        BrowserTabsRegistry.resolve = { _ in browser }
        let storage = readyStorage()
        let widget = LinearTestingWidget()
        storage.put("linear/issues/WOR-1/testing_doc",
                    .object(["slug": .string("aaaaaaaaaaaa"), "url": .string("https://linear.app/work42/document/wor-1-testing-plan-aaaaaaaaaaaa")]))
        widget.activate(services: services(storage: storage, tools: RecordingTools()))
        #expect(await eventually { browser.currentTabs.map(\.title) == ["🧪 WOR-1 Testing Plan"] })
        widget.deactivate()
    }
}

// MARK: - Approve Plan across the extension boundary (SDK 3.9.0)

private let owner = WidgetCollaborator(id: "yan", displayName: "Yan", role: .owner)
private let reviewer = WidgetCollaborator(id: "rev", displayName: "Rev", role: .member, workflowRoles: ["reviewer"])
private let member = WidgetCollaborator(id: "mem", displayName: "Mem", role: .member)
private let agent = WidgetCollaborator(id: "agent:claude", displayName: "Claude", kind: .agent)

/// Work42 and linear42's extension over memory, as the 3.9.0 app runs them: the SDK's real host link and extension runtime,
/// with the Spec widget's session services attached on the host side. `runAs` runs a call stamped with a press's token as the
/// person Work42 issued it for (`people`), as the app does with `IntentCallerContext`.
@MainActor
final class LinearSpecLink {
    let link: ExtensionHostLink
    let runtime: Work42ExtensionRuntime
    var people: [UUID: String] = [:]
    /// The calls `runAs` ran as someone: (call name, person).
    var ranAs: [(call: String, person: String)] = []
    var events: [ExtensionWidgetEvent] = []

    init(widget: LinearSpecWidget, storage: MemoryStorage, tools: RecordingTools) {
        let runtime = Work42ExtensionRuntime(widgets: [ExtensionWidgetFactory("linear-spec") { widget }], sessionHooks: nil)
        self.runtime = runtime
        // Host -> extension.
        let link = ExtensionHostLink(transport: ClosureExtensionTransport { data, reply in
            Task { @MainActor in reply(await runtime.handle(encoded: data)) }
        })
        link.server.authorizeCall = { _, _ in }
        self.link = link
        // Extension -> host.
        let channel = ExtensionChannel(transport: ClosureExtensionTransport { data, reply in
            Task { @MainActor in reply(await link.handleIncoming(data)) }
        })
        link.server.push = { event in channel.deliver(event) }
        runtime.connect(channel)
        link.server.attach(SessionServices(composer: StubComposer(), shell: ScriptedShell(), intents: StubIntents(),
                                           storage: storage, pill: NoPill(), tools: tools, sessionId: "s1"),
                           widgetId: "linear-spec", sessionId: "s1")
        link.server.runAs = { [weak self] token, call, body in
            let person = self?.people[token]
            if let person { self?.ranAs.append((call: call.name, person: person)) }
            return await PressingPerson.$id.withValue(person) { await body() }
        }
        link.server.widgetEvents = { [weak self] event in self?.events.append(event) }
    }

    func activate() async throws {
        _ = try await link.send(try ExtensionCall.make(service: "extension", method: "activate", sessionId: "s1",
                                                       widgetId: "linear-spec",
                                                       payload: ExtensionPayload.SessionContext(worktreePath: nil)),
                                kind: .work)
    }

    /// `who` presses Approve Plan (or, with `confirmedTap`, the confirmed button), as `ExtensionHostedWidget.press` sends it.
    func press(_ who: WidgetCollaborator, confirmedTap: Bool = false) async throws {
        let token = UUID()
        people[token] = who.id
        try await link.performIntent(
            ExtensionPayload.PerformIntent(name: "approvePlan", params: [:], worktreePath: nil, actor: who,
                                           confirmedTap: confirmedTap ? true : nil),
            widgetId: "linear-spec", sessionId: "s1", invocation: token, kind: .work)
    }

    /// The per-viewer Approve Plan state, by viewer id, in the latest `widget.state` that has it.
    var viewerStates: [String: ExtensionViewerIntentState]? {
        for event in events.reversed() {
            guard case .state(_, _, _, let state) = event,
                  let viewers = state.intents.first(where: { $0.name == "approvePlan" })?.viewers else { continue }
            return Dictionary(uniqueKeysWithValues: viewers.map { ($0.viewerId, $0) })
        }
        return nil
    }
}

@MainActor
@Suite("Approve Plan on SDK 3.9.0: owner approve/revoke and reviewer sign-off across the extension boundary", .serialized)
struct LinearApprovePlanTests {
    private func approveIntent(_ widget: LinearSpecWidget) throws -> WidgetIntentSpec {
        try #require(widget.intents.first { $0.name == "approvePlan" })
    }

    /// A Spec widget activated over the link in a session ready to approve (a spec document and a sub-issue).
    private func ready() async throws -> (widget: LinearSpecWidget, storage: MemoryStorage, tools: RecordingTools,
                                          link: LinearSpecLink) {
        BrowserTabsRegistry.resolve = { _ in RecordingBrowser() }
        let storage = readyStorage()
        let tools = RecordingTools(storage: storage)
        let widget = LinearSpecWidget()
        let link = LinearSpecLink(widget: widget, storage: storage, tools: tools)
        try await link.activate()
        #expect(await eventually { widget.hasSubIssues && !widget.docs.isEmpty })
        return (widget, storage, tools, link)
    }

    @Test("the handshake describes the audience, the confirmed tap (revoke) and per-viewer state; agents are not allowed")
    func handshakeDescribesPerPerson() throws {
        let description = ExtensionWidgetDescription(describing: LinearSpecWidget())
        let approve = try #require(description.intents.first { $0.name == "approvePlan" })
        #expect(approve.audience == WidgetAudience([.owners, .role("reviewer")]))
        #expect(approve.hasConfirmedTap == true)
        #expect(approve.perViewer == true)
        #expect(approve.agentsAllowed == nil)
        #expect(approve.requires == "approve")
    }

    @Test("each viewer's button: owner Approve Plan → Plan approved, reviewer Approve as reviewer → Approved as reviewer, a member dimmed")
    func perViewerState() throws {
        let widget = LinearSpecWidget()
        widget.docs = [(key: "WOR-1", url: URL(string: specURL)!)]
        widget.hasSubIssues = true
        let intent = try approveIntent(widget)
        func states() -> [String: ExtensionViewerIntentState] {
            let viewers = ExtensionIntentState(reading: intent, viewers: [owner, reviewer, member]).viewers ?? []
            return Dictionary(uniqueKeysWithValues: viewers.map { ($0.viewerId, $0) })
        }

        var now = states()
        #expect(now["yan"] == ExtensionViewerIntentState(viewerId: "yan", primaryDevice: true, enabled: true, confirmed: false,
                                                         title: "Approve Plan"))
        #expect(now["rev"] == ExtensionViewerIntentState(viewerId: "rev", primaryDevice: true, enabled: true, confirmed: false,
                                                         title: "Approve as reviewer"))
        #expect(now["mem"]?.enabled == false)

        widget.approvers = ["yan"]
        now = states()
        #expect(now["yan"]?.title == "Plan approved" && now["yan"]?.confirmed == true && now["yan"]?.enabled == false)
        #expect(now["rev"]?.title == "Approve as reviewer" && now["rev"]?.confirmed == false && now["rev"]?.enabled == true)

        widget.reviewers = ["rev"]
        now = states()
        #expect(now["rev"]?.title == "Approved as reviewer" && now["rev"]?.confirmed == true && now["rev"]?.enabled == false)
        #expect(now["yan"]?.title == "Plan approved")
    }

    @Test("QA 12: the owner approves (own row, approved_by = their name, approved_at), a second press does nothing, the confirmed tap revokes")
    func ownerApprovesAndRevokes() async throws {
        let (widget, storage, tools, link) = try await ready()
        let intent = try approveIntent(widget)

        try await link.press(owner)
        #expect(storage.personKeys == ["yan/approved"])
        #expect(tools.calls.map(\.tool) == ["storage_set", "storage_set"])
        #expect(tools.calls.map { $0.arguments["key"] } == [.string("plan/approved_by"), .string("plan/approved_at")])
        #expect(storage.value("plan/approved_by") == .string("Yan"))
        #expect(storage.value("plan/approved_at") != nil)
        #expect(tools.calls.allSatisfy { $0.person == "yan" })
        #expect(link.ranAs.map(\.call) == ["storage.setPerson", "tools.call", "tools.call"])
        #expect(widget.isApproved && widget.approvers == ["yan"])
        #expect(intent.title(for: owner) == "Plan approved" && intent.isConfirmed(for: owner))

        // A press that is not on the confirmed button (the palette) changes nothing.
        try await link.press(owner)
        #expect(tools.calls.count == 2)

        // The confirmed button: Work42 asks to revoke, then sends the confirmed tap.
        try await link.press(owner, confirmedTap: true)
        #expect(storage.personKeys.isEmpty)
        #expect(tools.calls.dropFirst(2).map(\.tool) == ["storage_delete", "storage_delete"])
        #expect(tools.calls.dropFirst(2).map { $0.arguments["key"] } == [.string("plan/approved_at"), .string("plan/approved_by")])
        #expect(storage.value("plan/approved_at") == nil && storage.value("plan/approved_by") == nil)
        #expect(!widget.isApproved && widget.approvers.isEmpty)
        #expect(intent.title(for: owner) == "Approve Plan" && intent.isEnabled(for: owner))
        #expect(link.link.server.liveInvocationCount == 0)
    }

    @Test("QA 13: a reviewer's press writes only the reviewer's row; plan/approved_by keeps the owner's name; the reviewer takes it back")
    func reviewerSignsOff() async throws {
        let (widget, storage, tools, link) = try await ready()
        let intent = try approveIntent(widget)

        try await link.press(reviewer)
        #expect(storage.personKeys == ["rev/reviewed"])
        #expect(tools.calls.isEmpty)
        #expect(storage.value("plan/approved_at") == nil && storage.value("plan/approved_by") == nil)
        #expect(widget.reviewers == ["rev"] && widget.approvers.isEmpty && !widget.isApproved)
        #expect(intent.title(for: reviewer) == "Approved as reviewer" && intent.isConfirmed(for: reviewer))
        #expect(intent.title(for: owner) == "Approve Plan" && !intent.isConfirmed(for: owner))

        try await link.press(owner)
        #expect(storage.personKeys == ["rev/reviewed", "yan/approved"])
        #expect(storage.value("plan/approved_by") == .string("Yan"))

        // The reviewer takes their sign-off back: their row only; the owner's approval and the gate keys stay.
        try await link.press(reviewer, confirmedTap: true)
        #expect(storage.personKeys == ["yan/approved"])
        #expect(storage.value("plan/approved_by") == .string("Yan") && storage.value("plan/approved_at") != nil)
        #expect(tools.calls.map(\.tool) == ["storage_set", "storage_set"])
        #expect(widget.reviewers.isEmpty && widget.isApproved)
    }

    @Test("QA 14: a member without the reviewer role and an agent are refused, and nothing is written")
    func outsideTheAudienceRefused() async throws {
        let (widget, storage, tools, link) = try await ready()
        for who in [member, agent] {
            for confirmed in [false, true] {
                let error = await #expect(throws: WidgetServiceError.self) { try await link.press(who, confirmedTap: confirmed) }
                #expect(error?.message == "'Approve Plan' is not available to you", "\(who.id)")
            }
        }
        #expect(storage.personKeys.isEmpty && tools.calls.isEmpty)
        #expect(widget.approvers.isEmpty && widget.reviewers.isEmpty)
        #expect(link.link.server.liveInvocationCount == 0)
    }

    @Test("viewers Work42 sends come back as each one's button, and an approval re-pushes it")
    func viewersOverTheLink() async throws {
        let (_, _, _, link) = try await ready()
        try await link.link.sendViewers([owner, reviewer], sessionId: "s1")
        #expect(await eventually {
            link.viewerStates?["yan"]?.title == "Approve Plan" && link.viewerStates?["rev"]?.title == "Approve as reviewer"
        })
        try await link.press(owner)
        #expect(await eventually {
            link.viewerStates?["yan"]?.confirmed == true && link.viewerStates?["yan"]?.title == "Plan approved"
                && link.viewerStates?["rev"]?.confirmed == false
        })
    }

    @Test("the viewer-independent state (for a viewer Work42 has no per-viewer state for) is the owner's: Approve Plan → Plan approved")
    func ownerComputedState() throws {
        let widget = LinearSpecWidget()
        let intent = try approveIntent(widget)

        // No spec yet: disabled, static label.
        #expect(ExtensionIntentState(reading: intent) == ExtensionIntentState(name: "approvePlan", enabled: false,
                                                                                 confirmed: false, title: "Approve Plan"))
        // A spec but no sub-issues: still disabled.
        widget.docs = [(key: "WOR-1", url: URL(string: specURL)!)]
        #expect(ExtensionIntentState(reading: intent).enabled == false)
        // Spec + sub-issues: enabled.
        widget.hasSubIssues = true
        #expect(ExtensionIntentState(reading: intent) == ExtensionIntentState(name: "approvePlan", enabled: true,
                                                                                 confirmed: false, title: "Approve Plan"))
        // While approving.
        widget.isApproving = true
        #expect(ExtensionIntentState(reading: intent).title == "Approving…")
        #expect(ExtensionIntentState(reading: intent).enabled == false)
        widget.isApproving = false
        // Approved (plan/approved_at set): confirmed, "Plan approved", no longer enabled.
        widget.isApproved = true
        #expect(ExtensionIntentState(reading: intent) == ExtensionIntentState(name: "approvePlan", enabled: false,
                                                                                 confirmed: true, title: "Plan approved"))
    }

    @Test("a press without an actor (the stand-in, .solo) approves once as the owner: approved_by is the Mac's user; a second press is a no-op")
    func standInApprovesOnce() async throws {
        let browser = RecordingBrowser()
        BrowserTabsRegistry.resolve = { _ in browser }
        let storage = readyStorage()
        let tools = RecordingTools(storage: storage)
        let widget = LinearSpecWidget()
        let session = services(storage: storage, tools: tools)
        widget.activate(services: session)
        await widget.refresh()
        #expect(widget.ownerCanApprove)

        let perform = try #require(try approveIntent(widget).performWithServices)
        try await perform(session)
        #expect(storage.personKeys == ["mac/approved"])
        #expect(tools.calls.map(\.tool) == ["storage_set", "storage_set"])
        #expect(tools.calls.map { $0.arguments["key"] } == [.string("plan/approved_by"), .string("plan/approved_at")])
        #expect(tools.calls.first?.arguments["value"] == .string(NSUserName()))
        #expect(storage.value("plan/approved_at") != nil)
        #expect(widget.isApproved && widget.ownerButtonTitle == "Plan approved")

        // Pressed again (the stand-in's person entry is keyed by the host, so the gate signal decides): nothing changes.
        await widget.refresh()
        try await perform(session)
        #expect(tools.calls.count == 2)
        widget.deactivate()
    }
}

// MARK: - Shell (the deliberate exception)

@Suite("the linear CLI command lines and what reaches them")
struct LinearCommandTests {
    @Test("only a real issue key reaches a command")
    func keys() {
        #expect(isLinearIssueKey("WOR-1"))
        #expect(isLinearIssueKey("AB2-1234"))
        for bad in ["wor-1", "WOR-1; rm -rf ~", "$(id)-1", "WOR-", "-1", "WOR-1'", "https://linear.app/x/issue/WOR-1", ""] {
            #expect(!isLinearIssueKey(bad), "\(bad)")
            #expect(LinearCommand.issueQuery(key: bad, specSlug: nil, testingSlug: nil) == nil)
            #expect(LinearCommand.updateState(key: bad, state: "Done") == nil)
            #expect(LinearCommand.addComment(key: bad, body: "x") == nil)
            #expect(LinearCommand.launchLookup(key: bad) == nil)
        }
    }

    @Test("the four commands, quoted, with the PATH prefix")
    func commands() throws {
        let query = try #require(LinearCommand.issueQuery(key: "WOR-1", specSlug: "2838a00c306b", testingSlug: nil))
        #expect(query.hasPrefix(linearCLIPathPrefix + "linear api '"))
        #expect(query.contains(#"--variables-json '{"hasSpec":true,"hasTesting":false,"id":"WOR-1","spec":"2838a00c306b","testing":""}'"#))

        #expect(LinearCommand.updateState(key: "WOR-1", state: "In Review")
                == linearCLIPathPrefix + "linear issue update 'WOR-1' --state 'In Review'")
        #expect(LinearCommand.updateState(key: "WOR-1", state: "Done\nrm") == nil)

        let comment = try #require(LinearCommand.addComment(key: "WOR-1", body: "it's approved"))
        #expect(comment == linearCLIPathPrefix + "linear issue comment add 'WOR-1' --body 'it'\\''s approved\n\n_Posted from Work42_'")

        let lookup = try #require(LinearCommand.launchLookup(key: "WOR-7"))
        #expect(lookup.contains("linear api 'query($id: String!) { issue(id: $id) { title branchName } }'"))
        #expect(lookup.hasSuffix(#"--variables-json '{"id":"WOR-7"}'"#))
    }

    @Test("a stored slug, URL or approver that fails its check is dropped")
    func storedValues() throws {
        #expect(validDocumentSlug("2838a00c306b") == "2838a00c306b")
        #expect(validDocumentSlug("x'; rm -rf ~") == nil)
        #expect(validDocumentSlug("") == nil && validDocumentSlug(nil) == nil)
        let query = try #require(LinearCommand.issueQuery(key: "WOR-1", specSlug: "bad slug'", testingSlug: nil))
        #expect(query.contains(#""hasSpec":false"#))

        #expect(validLinearURL(specURL) == specURL)
        #expect(validLinearURL("https://evil.example/x") == nil)
        #expect(validLinearURL("http://linear.app/x") == nil)
        #expect(validLinearURL("https://linear.app/x y") == nil)

        #expect(sanitizedDisplayName("Yan\nRodriguez\u{7}") == "YanRodriguez")
        #expect(sanitizedDisplayName("  ") == nil)
        #expect(sanitizedDisplayName(String(repeating: "a", count: 200))?.count == 80)
    }

    @Test("Start Linear Session: a lookup per issue, fail-soft to the bare key")
    @MainActor
    func launchLookup() async {
        let shell = ScriptedShell([("linear api", WidgetShellResult(
            stdout: #"{"data":{"issue":{"title":"Fix it","branchName":"yan/wor-7-fix-it"}}}"#, stderr: "", exitCode: 0))])
        let session = services(storage: MemoryStorage(), shell: shell, tools: RecordingTools())
        let launch = await LinearMyIssuesWidget.sessionLaunch(forKey: "WOR-7", services: session)
        #expect(launch == LinearSessionLaunch(name: "WOR-7: Fix it", branchName: "yan/wor-7-fix-it"))

        let failing = ScriptedShell()
        let bare = await LinearMyIssuesWidget.sessionLaunch(forKey: "WOR-7", services: services(storage: MemoryStorage(), shell: failing,
                                                                                                tools: RecordingTools()))
        #expect(bare == LinearSessionLaunch(name: "WOR-7", branchName: nil))
    }

    @Test("the sync agent runs nothing in a session whose type it cannot read")
    @MainActor
    func agentIdleWithoutSessionType() async throws {
        let shell = ScriptedShell()
        let storage = MemoryStorage(["linear/issue_keys": .array([.string("WOR-1")])])
        let tools = RecordingTools(storage: storage, sessionShow: .object(["id": .string("s1")]))
        let agent = LinearSyncAgent()
        agent.start(services: WidgetBackgroundServices(shell: shell, storage: storage, pill: NoPill(), tools: tools,
                                                       sessionId: "s1", taskId: "t1"))
        #expect(await eventually { tools.calls.contains { $0.tool == "session_show" } })
        try await Task.sleep(nanoseconds: 100_000_000)
        agent.stop()
        #expect(shell.commands.isEmpty)
        #expect(tools.calls.allSatisfy { $0.tool == "session_show" })
        #expect(agent.headerLabels.isEmpty)
    }
}

// MARK: - Config and manifest

@Suite("linear42's config, manifest and declarations")
struct LinearManifestTests {
    @Test("the config path is the real home's ~/.config/linear42/config.json, not the sandbox container")
    func realHome() throws {
        let entry = try #require(getpwuid(getuid()))
        let home = String(cString: try #require(entry.pointee.pw_dir))
        #expect(Linear42Config.realHome.path == home)
        #expect(Linear42Config.defaultPath == home + "/.config/linear42/config.json")
    }

    @Test("the manifest is an extension on SDK 4.0.0 with read access to the config and run-commands")
    func manifest() throws {
        let yaml = try file("linear42/plugin.yaml")
        #expect(yaml.contains("runtime: extension\n"))
        #expect(yaml.contains("extension_bundle_id: com.work42.linear42.extension\n"))
        #expect(yaml.contains("sdk_version: 4.0.0\n"))
        #expect(yaml.contains("version: 1.1.1\n"))
        #expect(yaml.contains("file_access:\n  - path: ~/.config/linear42\n    mode: read\n"))
        #expect(yaml.contains("permissions:\n  - name: run-commands\n    reason: Runs the Linear CLI (linear)"))
        #expect(!yaml.contains("global_skills") && !yaml.contains("full-disk-access") && !yaml.contains("app_groups"))
        #expect(yaml.contains("requires: [github, figma]"))
    }

    @Test("no dylib entry points, no compiled hooks, no todo42 left in the plugin")
    func noLegacy() throws {
        let fm = FileManager.default
        let root = repositoryRoot.appendingPathComponent("linear42")
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("Sources").path))
        let enumerator = try #require(fm.enumerator(at: root, includingPropertiesForKeys: nil))
        for case let url as URL in enumerator where ["swift", "yaml", "json", "md", "py", "sh"].contains(url.pathExtension) {
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(!text.contains("todo42"), "\(url.lastPathComponent) mentions todo42")
            if url.pathExtension == "swift" { #expect(!text.contains("@_cdecl"), "\(url.lastPathComponent) has a dylib entry point") }
        }
        let sources = try fm.contentsOfDirectory(atPath: root.appendingPathComponent("extension/Sources").path)
        #expect(sources.filter { $0.hasSuffix(".swift") }.count == 13)
    }

    @Test("each widget's widget.yaml: no MCPs, the linear42-general skill")
    func widgetDeclarations() throws {
        for (id, title) in [("linear-issue", "Issue Details"), ("linear-spec", "Spec Document"),
                            ("linear-testing", "Testing Plan Document"), ("linear-qa", "QA Report Document"),
                            ("linear-my-issues", "My Linear Issues")] {
            let yaml = try file("linear42/widgets/\(id)/widget.yaml")
            #expect(yaml.hasPrefix("id: \(id)\ntitle: \(title)\n"))
            #expect(yaml.contains("mcps: []\n"))
            #expect(yaml.contains("skills: [linear42-general]\n"))
        }
    }
}
