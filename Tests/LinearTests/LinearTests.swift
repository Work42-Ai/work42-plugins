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

/// Session storage by "namespace/key", with per-person values. Plain writes land in `namespace`.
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
    var personKeys: [String] { lock.withLock { personValues.keys.sorted() } }

    func get(namespace: String, key: String) async throws -> WidgetJSONValue? { lock.withLock { values["\(namespace)/\(key)"] } }
    func list(namespace: String) async throws -> [String: WidgetJSONValue] { [:] }
    func set(key: String, value: WidgetJSONValue) async throws { put("\(namespace)/\(key)", value) }
    func delete(key: String) async throws { put("\(namespace)/\(key)", nil) }
    func setPerson(key: String, value: WidgetJSONValue) async throws { lock.withLock { personValues[key] = value } }
    func deletePerson(key: String) async throws { lock.withLock { personValues[key] = nil } }
    func people(key: String) async throws -> [String: WidgetJSONValue] { [:] }
}

/// The `work42-session` tools as the agent and the Spec widget call them: records every call, applies storage_set /
/// storage_delete to `storage`, and answers session_show with `sessionShow`.
nonisolated final class RecordingTools: WidgetToolService, @unchecked Sendable {
    struct Call { let server: String; let tool: String; let arguments: [String: WidgetJSONValue] }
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
        lock.withLock { log.append(Call(server: server, tool: tool, arguments: arguments)) }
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

// MARK: - Approve Plan out of process (until WOR-936)

@MainActor
@Suite("Approve Plan: the owner's state out of process, the per-person declarations kept")
struct LinearApprovePlanTests {
    private func approveIntent(_ widget: LinearSpecWidget) throws -> WidgetIntentSpec {
        try #require(widget.intents.first { $0.name == "approvePlan" })
    }

    @Test("the viewer-independent state the extension pushes is the owner's: Approve Plan → Plan approved")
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

    @Test("the per-person declarations are kept, so they work once WOR-936 carries them across")
    func perPersonDeclarationsKept() throws {
        let widget = LinearSpecWidget()
        widget.docs = [(key: "WOR-1", url: URL(string: specURL)!)]
        widget.hasSubIssues = true
        let intent = try approveIntent(widget)

        #expect(intent.audience == WidgetAudience([.owners, .role("reviewer")]))
        #expect(intent.requires == "approve")
        #expect(intent.onConfirmedTap != nil)
        #expect(intent.performWithServices != nil)
        #expect(intent.hasPerViewerTitle)

        let owner = WidgetCollaborator(id: "yan", displayName: "Yan", role: .owner)
        let reviewer = WidgetCollaborator(id: "rev", displayName: "Rev", role: .member, workflowRoles: ["reviewer"])
        let member = WidgetCollaborator(id: "mem", displayName: "Mem", role: .member)
        let agent = WidgetCollaborator(id: "agent", displayName: "Claude", kind: .agent)
        #expect(intent.permits(owner) && intent.permits(reviewer))
        #expect(!intent.permits(member) && !intent.permits(agent))
        #expect(intent.title(for: owner) == "Approve Plan")
        #expect(intent.title(for: reviewer) == "Approve as reviewer")
        widget.reviewers = ["rev"]
        #expect(intent.title(for: reviewer) == "Approved as reviewer")
        #expect(intent.isConfirmed(for: reviewer) && !intent.isConfirmed(for: owner))
        #expect(!intent.isEnabled(for: reviewer) && intent.isEnabled(for: owner))
    }

    @Test("the stand-in owner approves once: its own entry, then approved_by (the Mac's user) and approved_at; a second tap is a no-op")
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
        #expect(storage.personKeys == ["approved"])
        #expect(tools.calls.map(\.tool) == ["storage_set", "storage_set"])
        #expect(tools.calls.map { $0.arguments["key"] } == [.string("plan/approved_by"), .string("plan/approved_at")])
        #expect(tools.calls.first?.arguments["value"] == .string(NSUserName()))
        #expect(storage.value("plan/approved_at") != nil)
        #expect(widget.isApproved && widget.ownerButtonTitle == "Plan approved")

        // Out of process a tap on the confirmed button re-runs perform (no onConfirmedTap crosses): nothing changes.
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

    @Test("the manifest is an extension on SDK 3.8.0 with read access to the config and run-commands")
    func manifest() throws {
        let yaml = try file("linear42/plugin.yaml")
        #expect(yaml.contains("runtime: extension\n"))
        #expect(yaml.contains("extension_bundle_id: com.work42.linear42.extension\n"))
        #expect(yaml.contains("sdk_version: 3.8.0\n"))
        #expect(yaml.contains("version: 1.1.0\n"))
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
