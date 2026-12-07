import Foundation
import Testing
import Work42PluginKit
@testable import JiraWidgets

// MARK: - Fakes

/// Answers each command from `responses` (first matching substring wins; unmatched commands exit 1) and records it.
nonisolated final class ScriptedShell: WidgetShellService, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private let responses: [(match: String, result: WidgetShellResult)]

    init(_ responses: [(String, WidgetShellResult)]) {
        self.responses = responses.map { (match: $0.0, result: $0.1) }
    }

    var commands: [String] { lock.withLock { log } }

    func run(command: String) async throws -> WidgetShellResult {
        lock.withLock { log.append(command) }
        return responses.first { command.contains($0.match) }?.result
            ?? WidgetShellResult(stdout: "", stderr: "unexpected", exitCode: 1)
    }
}

nonisolated final class RecordingTools: WidgetToolService, @unchecked Sendable {
    struct Call { let server: String; let tool: String; let arguments: [String: WidgetJSONValue]; let session: String? }
    private let lock = NSLock()
    private var log: [Call] = []
    var calls: [Call] { lock.withLock { log } }

    func listTools() async throws -> [WidgetToolInfo] { [] }

    func call(server: String, tool: String, arguments: [String: WidgetJSONValue],
              session: String?) async throws -> WidgetJSONValue {
        lock.withLock { log.append(Call(server: server, tool: tool, arguments: arguments, session: session)) }
        return .object(["status": .string("posted")])
    }
}

/// Session storage holding `values` by "namespace/key"; read-only (the agent never writes).
nonisolated final class FixedStorage: WidgetStorageService, @unchecked Sendable {
    let values: [String: WidgetJSONValue]
    init(_ values: [String: WidgetJSONValue]) { self.values = values }
    func get(namespace: String, key: String) async throws -> WidgetJSONValue? { values["\(namespace)/\(key)"] }
    func list(namespace: String) async throws -> [String: WidgetJSONValue] { [:] }
    func set(key: String, value: WidgetJSONValue) async throws { Issue.record("the background agent must not write storage") }
    func delete(key: String) async throws { Issue.record("the background agent must not delete storage") }
}

nonisolated struct NoPill: WidgetPillService {
    func present(widgetId: String, sessionId: String) async throws {}
    func dismiss(widgetId: String) async throws {}
    func isPresented(widgetId: String) async throws -> Bool { false }
}

private func issues(_ entries: [(url: String, key: String?)]) -> [String: WidgetJSONValue] {
    ["jira/issues": JiraEntry.encode(entries.map { JiraEntry(url: $0.url, key: $0.key) })]
}

private func background(storage: [String: WidgetJSONValue], shell: ScriptedShell, tools: RecordingTools,
                        taskId: String? = "t1") -> WidgetBackgroundServices {
    WidgetBackgroundServices(shell: shell, storage: FixedStorage(storage), pill: NoPill(), tools: tools,
                             sessionId: "s1", taskId: taskId)
}

private let acliMissing = WidgetShellResult(stdout: "", stderr: "acli: command not found", exitCode: 127)

private var repositoryRoot: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
}

private func file(_ relativePath: String) throws -> String {
    try String(contentsOf: repositoryRoot.appendingPathComponent(relativePath), encoding: .utf8)
}

// MARK: - The extension runtime contract

@Suite("jira on the extension runtime")
@MainActor
struct JiraExtensionTests {

    @Test("both widgets declare a Work42-drawn browser: spot \"main\", the Browser widget's login")
    func hostBrowserDeclarations() {
        #expect(JiraWidget.hostBrowser == HostBrowserDeclaration(spotIDs: ["main"], dataStoreKey: "browser"))
        #expect(JiraBoardWidget.hostBrowser == HostBrowserDeclaration(spotIDs: ["main"], dataStoreKey: "browser"))
        // Discovered by cast, as Work42Extension's description reads it.
        #expect((JiraWidget.self as Any.Type) is any Work42HostBrowserWidget.Type)
        #expect((JiraBoardWidget.self as Any.Type) is any Work42HostBrowserWidget.Type)
    }

    @Test("each widget's surface uses the declared spot and login, and nothing before there is a page")
    func surfacesMatchTheDeclaration() async {
        let jira = JiraWidget()
        #expect(jira.browserSurface == nil)
        jira.openLink(URL(string: "https://work42.atlassian.net/browse/APP-42")!)
        let surface = try! #require(jira.browserSurface)
        #expect(JiraWidget.hostBrowser.spotIDs == [surface.cacheKey])
        #expect(surface.spec.dataStoreKey == JiraWidget.hostBrowser.dataStoreKey)
        #expect(surface.spec.selector == "")
        if case .url(let url) = surface.spec.source {
            #expect(url.absoluteString == "https://work42.atlassian.net/browse/APP-42")
        } else {
            Issue.record("the jira widget's page is a static URL")
        }

        let board = JiraBoardWidget()
        #expect(board.browserSurface == nil)
        board.boardURL = URL(string: "https://work42.atlassian.net/jira/software/projects/APP/boards/1")
        let boardSurface = try! #require(board.browserSurface)
        #expect(JiraBoardWidget.hostBrowser.spotIDs == [boardSurface.cacheKey])
        #expect(boardSurface.spec.dataStoreKey == "browser")
        board.isLoading = true
        #expect(board.browserSurface == nil, "no spot while the stored board loads")
    }

    @Test("ids, titles, link intents and the intent are unchanged")
    func namesUnchanged() {
        let jira = JiraWidget()
        #expect(jira.id == "jira")
        #expect(jira.title == "Jira")
        #expect(jira.linkIntents.count == 1)

        let board = JiraBoardWidget()
        #expect(board.id == "jira-my-issues")
        #expect(board.title == "Jira Board")
        #expect(board.linkIntents.isEmpty)
        #expect(board.intents.map(\.name) == ["start-task-session"])
        #expect(board.intents.first?.placement == [.actionArea, .palette])
    }

    @Test("Start Task Session is disabled until the page names an issue")
    func startTaskSessionDisabledWithoutPage() {
        let board = JiraBoardWidget()
        #expect(board.intents.first?.isEnabled?() == false)
    }

    @Test("an opened link is shown as a tab and never attached")
    func openLinkIsNavigationOnly() {
        let jira = JiraWidget()
        let url = URL(string: "https://work42.atlassian.net/browse/APP-7#activity")!
        jira.openLink(url)
        #expect(jira.issues.isEmpty)
        #expect(jira.displayedURLs == [url])
        #expect(jira.urlForTabID(jira.stableTabID(for: url.absoluteString)) == url.absoluteString)
    }

    @Test("the manifest is an extension on SDK 4.0.0 with run-commands, and no dylib entry point is left")
    func manifest() throws {
        let yaml = try file("jira/plugin.yaml")
        #expect(yaml.contains("version: 1.1.0"))
        #expect(yaml.contains("sdk_version: 4.0.0"))
        #expect(yaml.contains("runtime: extension"))
        #expect(yaml.contains("extension_bundle_id: com.work42.jira.extension"))
        #expect(yaml.contains("- name: run-commands"))

        for widget in ["jira", "jira-my-issues"] {
            let declaration = try file("jira/widgets/\(widget)/widget.yaml")
            #expect(declaration.contains("id: \(widget)\n"))
            #expect(declaration.contains("mcps: []"))
            #expect(declaration.contains("skills: [using-jira, using-jira-cli]"))
        }
        for source in ["JiraWidget.swift", "JiraBoardWidget.swift", "Extension.swift"] {
            let text = try file("jira/extension/Sources/\(source)")
            #expect(!text.contains("@_cdecl"), "\(source)")
            #expect(!text.contains("task42 event"), "\(source)")
        }
        let ext = try file("jira/extension/Sources/Extension.swift")
        #expect(ext.contains(#"ExtensionWidgetFactory("jira")"#))
        #expect(ext.contains(#"ExtensionWidgetFactory("jira-my-issues")"#))
    }

    @Test("nothing is drawn over the board's browser: Edit board sits in a bar under it")
    func nothingOverTheBrowser() throws {
        let board = try file("jira/extension/Sources/JiraBoardWidget.swift")
        let view = board.components(separatedBy: "private struct JiraBoardBrowserView")[1]
            .components(separatedBy: "// MARK: - JiraBoardEditSheet")[0]
        #expect(!view.contains("ZStack"))
        #expect(!view.contains(".overlay"))
        #expect(view.contains("VStack(spacing: 0)"))
        #expect(view.contains("Edit board"))
        #expect(view.contains(".sheet("), "the editor is a sheet: a separate window, shown above the browser")
    }
}

// MARK: - Background agents (chips, acli, the acli-missing event)

@Suite("jira background agents")
@MainActor
struct JiraBackgroundTests {

    @Test("acli answers: key, status and label chips per issue")
    func chipsFromAcli() async {
        let json = #"{"key":"APP-42","fields":{"status":{"name":"In Progress"},"labels":["backend"," ",""]}}"#
        let shell = ScriptedShell([("acli jira workitem view APP-42", WidgetShellResult(stdout: json, stderr: "", exitCode: 0))])
        let tools = RecordingTools()
        let agent = JiraBackgroundAgent()
        await agent.refresh(services: background(
            storage: issues([("https://work42.atlassian.net/browse/APP-42", "APP-42")]), shell: shell, tools: tools))

        #expect(agent.headerLabels.map(\.text) == ["APP-42", "In Progress", "backend"])
        #expect(agent.headerLabels.map(\.tint) == [.neutral, .warning, .neutral])
        #expect(agent.headerLabels.allSatisfy { $0.groupId == "https://work42.atlassian.net/browse/APP-42" })
        #expect(agent.headerLabels.first?.brandColorHex == "#0052CC")
        #expect(shell.commands.count == 1)
        #expect(shell.commands[0].hasPrefix("export PATH="))
        #expect(shell.commands[0].hasSuffix("acli jira workitem view APP-42 --fields status,labels --json"))
        #expect(tools.calls.isEmpty)
    }

    @Test("acli missing: key-only chips and ONE session event through event_post, never task42")
    func acliMissingPostsOneEvent() async {
        let shell = ScriptedShell([("acli", acliMissing)])
        let tools = RecordingTools()
        let agent = JiraBackgroundAgent()
        let services = background(storage: issues([("https://work42.atlassian.net/browse/APP-1", "APP-1"),
                                                   ("https://work42.atlassian.net/browse/APP-2", nil)]),
                                  shell: shell, tools: tools)
        await agent.refresh(services: services)
        await agent.refresh(services: services)

        #expect(agent.headerLabels.map(\.text) == ["APP-1", "APP-2"])
        #expect(tools.calls.count == 1)
        let call = tools.calls[0]
        #expect(call.server == "work42-session")
        #expect(call.tool == "event_post")
        #expect(call.session == nil, "the widget's own session")
        #expect(call.arguments["fingerprint"] == .string("jira/acli-missing"))
        #expect(call.arguments["message"] == .string(JiraBackgroundAgent.acliMissingMessage))
        #expect(shell.commands.allSatisfy { !$0.contains("task42") })
    }

    @Test("acli missing outside a task session: no event, as before (the old guard was WORK42_TASK_ID)")
    func noEventWithoutTask() async {
        let tools = RecordingTools()
        let agent = JiraBackgroundAgent()
        await agent.refresh(services: background(
            storage: issues([("https://work42.atlassian.net/browse/APP-1", "APP-1")]),
            shell: ScriptedShell([("acli", acliMissing)]), tools: tools, taskId: nil))
        #expect(agent.headerLabels.map(\.text) == ["APP-1"])
        #expect(tools.calls.isEmpty)
    }

    @Test("a stored key that is not a Jira key never reaches the shell")
    func storedKeyIsNotInterpolated() async {
        let shell = ScriptedShell([])
        let agent = JiraBackgroundAgent()
        await agent.refresh(services: background(
            storage: issues([("https://work42.atlassian.net/browse/APP-1", "APP-1; touch /tmp/pwned")]),
            shell: shell, tools: RecordingTools()))
        #expect(shell.commands.isEmpty)
        #expect(agent.headerLabels.map(\.text) == ["APP-1; touch /tmp/pwned"], "the chip still shows what is stored")
    }

    @Test("the legacy single-issue jira/url is still read")
    func legacyURL() async {
        let agent = JiraBackgroundAgent()
        await agent.refresh(services: background(
            storage: ["jira/url": .string("https://work42.atlassian.net/browse/OLD-9")],
            shell: ScriptedShell([("acli", WidgetShellResult(stdout: "", stderr: "not logged in", exitCode: 1))]),
            tools: RecordingTools()))
        #expect(agent.headerLabels.map(\.text) == ["OLD-9"])
    }

    @Test("acli search results count across its JSON shapes")
    func assignedCount() {
        #expect(JiraMyIssuesAgent.resultCount(from: [1, 2, 3]) == 3)
        #expect(JiraMyIssuesAgent.resultCount(from: ["total": 42, "issues": [1]]) == 42)
        #expect(JiraMyIssuesAgent.resultCount(from: ["workItems": [1, 2]]) == 2)
        #expect(JiraMyIssuesAgent.resultCount(from: ["other": [1]]) == 1)
        #expect(JiraMyIssuesAgent.resultCount(from: "nope") == nil)
    }

    @Test("acli view JSON: status as a string or an object, labels trimmed")
    func cliState() {
        #expect(JiraCLIState(json: ["fields": ["status": "Done"]])?.status == "Done")
        #expect(JiraCLIState(json: ["status": ["name": "To Do"], "labels": [" a ", 3, ""]])?.labels == ["a"])
        #expect(JiraCLIState(json: ["fields": [:]]) == nil)
    }
}

// MARK: - Keys and storage (unchanged logic, now under test)

@Suite("jira keys and storage")
struct JiraKeyTests {

    @Test("Jira claims Atlassian Cloud URLs and preserves fragments")
    func jiraMatcher() throws {
        let regex = try Regex(JiraWidgetLinkSupport.cloudURLPattern)

        #expect("https://work42.atlassian.net/browse/APP-42#activity".wholeMatch(of: regex) != nil)
        #expect("https://work42.atlassian.net/jira/software/projects/APP/boards/1?selectedIssue=APP-42".wholeMatch(of: regex) != nil)
        #expect("HTTPS://WORK42.ATLASSIAN.NET/BROWSE/APP-42".wholeMatch(of: regex) != nil)
        #expect("https://jira.example.com/browse/APP-42".wholeMatch(of: regex) == nil)
        #expect("https://example.com/".wholeMatch(of: regex) == nil)
    }

    @Test("issue keys from every Atlassian URL shape")
    func keys() {
        #expect(parseJiraKey(from: "https://w.atlassian.net/browse/APP-42") == "APP-42")
        #expect(parseJiraKey(from: "https://w.atlassian.net/jira/software/projects/APP/issues/APP-7") == "APP-7")
        #expect(parseJiraKey(from: "https://w.atlassian.net/jira/your-work") == nil)
        #expect(looksLikeJiraKey("AB2-7"))
        #expect(!looksLikeJiraKey("app-1"))
        #expect(!looksLikeJiraKey("APP-1; rm"))

        #expect(jiraIssueKey(from: "https://w.atlassian.net/jira/software/projects/APP/boards/1?selectedIssue=app-42") == "APP-42")
        #expect(jiraIssueKey(from: "https://w.atlassian.net/browse/APP-3") == "APP-3")
        #expect(jiraIssueKey(from: "https://w.atlassian.net/servicedesk/projects/ABC/queues/custom/1/ABC-12") == "ABC-12")
        #expect(jiraIssueKey(from: "https://w.atlassian.net/jira/software/projects/APP/boards/1") == nil)
        #expect(canonicalJiraIssueURL(key: "APP-42", from: "https://w.atlassian.net/jira/boards/1?selectedIssue=APP-42")
                == "https://w.atlassian.net/browse/APP-42")
    }

    @Test("jira/issues round-trips, and a legacy jira/url migrates to one entry")
    func storage() {
        let entries = [JiraEntry(url: "https://w.atlassian.net/browse/A-1", key: "A-1"),
                       JiraEntry(url: "https://w.atlassian.net/browse/B-2", key: nil)]
        #expect(JiraEntry.decode(from: JiraEntry.encode(entries)) == entries)
        #expect(JiraEntry.resolve(issues: nil, legacyURL: .string("https://w.atlassian.net/browse/C-3"), legacyKey: nil)
                == [JiraEntry(url: "https://w.atlassian.net/browse/C-3", key: "C-3")])
        #expect(JiraEntry.resolve(issues: .array([]), legacyURL: nil, legacyKey: nil).isEmpty)
    }
}
