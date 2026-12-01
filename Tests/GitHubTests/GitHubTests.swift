import Foundation
import Testing
import Work42Extension
import Work42PluginKit
@testable import GitHub

// MARK: - Fakes

/// Answers each command from `responses` (first matching substring wins; unmatched commands exit 1) and records it.
/// `responses` can change between polls.
nonisolated final class ScriptedShell: WidgetShellService, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private var table: [(match: String, result: WidgetShellResult)]

    init(_ responses: [(String, WidgetShellResult)]) {
        table = responses.map { (match: $0.0, result: $0.1) }
    }

    var commands: [String] { lock.withLock { log } }
    func setResponses(_ responses: [(String, WidgetShellResult)]) {
        lock.withLock { table = responses.map { (match: $0.0, result: $0.1) } }
    }

    func run(command: String) async throws -> WidgetShellResult {
        lock.withLock {
            log.append(command)
            return table.first { command.contains($0.match) }?.result
                ?? WidgetShellResult(stdout: "", stderr: "unexpected", exitCode: 1)
        }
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

/// Session storage by "namespace/key". Writes land in the `github` namespace (the widget's own) and are recorded.
nonisolated final class MemoryStorage: WidgetStorageService, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: WidgetJSONValue]
    private var writeLog: [String] = []
    init(_ values: [String: WidgetJSONValue]) { self.values = values }

    var writes: [String] { lock.withLock { writeLog } }
    func value(_ key: String) -> WidgetJSONValue? { lock.withLock { values[key] } }

    func get(namespace: String, key: String) async throws -> WidgetJSONValue? { lock.withLock { values["\(namespace)/\(key)"] } }
    func list(namespace: String) async throws -> [String: WidgetJSONValue] { [:] }
    func set(key: String, value: WidgetJSONValue) async throws {
        lock.withLock { values["github/\(key)"] = value; writeLog.append("github/\(key)") }
    }
    func delete(key: String) async throws { Issue.record("the background agent must not delete storage") }
}

nonisolated struct NoPill: WidgetPillService {
    func present(widgetId: String, sessionId: String) async throws {}
    func dismiss(widgetId: String) async throws {}
    func isPresented(widgetId: String) async throws -> Bool { false }
}

private func prs(_ urls: [String], status: String = "open") -> [String: WidgetJSONValue] {
    ["github/prs": PREntry.encode(urls.map { PREntry(url: $0, status: status, merged_at: nil) })]
}

private func background(storage: MemoryStorage, shell: ScriptedShell, tools: RecordingTools,
                        taskId: String? = "t1") -> WidgetBackgroundServices {
    WidgetBackgroundServices(shell: shell, storage: storage, pill: NoPill(), tools: tools,
                             sessionId: "s1", taskId: taskId)
}

private func ok(_ stdout: String) -> WidgetShellResult { WidgetShellResult(stdout: stdout, stderr: "", exitCode: 0) }

/// `gh pr view --json …` output for PR 7 of work42-ai/work42.
private func prJSON(state: String = "OPEN", mergedAt: String? = nil, reviews: String = "[]", comments: String = "[]",
                    checks: String = #"[{"status":"COMPLETED","conclusion":"SUCCESS","name":"build"}]"#) -> String {
    let merged = mergedAt.map { "\"\($0)\"" } ?? "null"
    return #"{"number":7,"state":"\#(state)","headRefOid":"abc","mergedAt":\#(merged),"author":{"login":"yan"},"reviews":\#(reviews),"comments":\#(comments),"statusCheckRollup":\#(checks)}"#
}

private let prURL = "https://github.com/work42-ai/work42/pull/7"

private var repositoryRoot: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
}

private func file(_ relativePath: String) throws -> String {
    try String(contentsOf: repositoryRoot.appendingPathComponent(relativePath), encoding: .utf8)
}

// MARK: - The extension runtime contract

@Suite("github on the extension runtime")
@MainActor
struct GitHubExtensionTests {

    @Test("both widgets declare a Work42-drawn browser on spot \"main\"; github-prs keeps its own \"github\" login")
    func hostBrowserDeclarations() {
        #expect(GitHubPRWidget.hostBrowser == HostBrowserDeclaration(spotIDs: ["main"], dataStoreKey: "browser"))
        #expect(GitHubPRsWidget.hostBrowser == HostBrowserDeclaration(spotIDs: ["main"], dataStoreKey: "github"))
        #expect((GitHubPRWidget.self as Any.Type) is any Work42HostBrowserWidget.Type)
        #expect((GitHubPRsWidget.self as Any.Type) is any Work42HostBrowserWidget.Type)
    }

    @Test("each widget's surface uses the declared spot and login, and nothing before there is a page")
    func surfacesMatchTheDeclaration() throws {
        let github = GitHubPRWidget()
        #expect(github.browserSurface == nil)
        github.openLink(URL(string: prURL)!)
        let surface = try #require(github.browserSurface)
        #expect(GitHubPRWidget.hostBrowser.spotIDs == [surface.cacheKey])
        #expect(surface.spec.dataStoreKey == GitHubPRWidget.hostBrowser.dataStoreKey)
        #expect(surface.spec.selector == "")
        if case .url(let url) = surface.spec.source {
            #expect(url.absoluteString == prURL)
        } else {
            Issue.record("the github widget's page is a static URL")
        }

        let board = GitHubPRsWidget()
        #expect(board.browserSurface == nil, "no spot while the repositories load")
        let repo = RepoInfo(repoKey: ".", ownerRepo: "work42-ai/work42",
                            url: URL(string: "https://github.com/work42-ai/work42/pulls")!, tabID: UUID())
        let boardSurface = board.browserSurface(for: [repo])
        #expect(GitHubPRsWidget.hostBrowser.spotIDs == [boardSurface.cacheKey])
        #expect(boardSurface.spec.dataStoreKey == GitHubPRsWidget.hostBrowser.dataStoreKey)
    }

    @Test("the handshake keeps ids, titles, icons, link intents, the intent and both background agents")
    func handshake() {
        let pr = ExtensionWidgetDescription(describing: GitHubPRWidget())
        #expect(pr.id == "github")
        #expect(pr.title == "GitHub PR")
        #expect(pr.icon == "arrow.triangle.pull")
        #expect(pr.iconImageData != nil)
        #expect(pr.linkIntents.count == 1)
        #expect(pr.hasBackgroundAgent)
        #expect(pr.hostBrowser == GitHubPRWidget.hostBrowser)

        let board = ExtensionWidgetDescription(describing: GitHubPRsWidget())
        #expect(board.id == "github-prs")
        #expect(board.title == "GitHub PRs")
        #expect(board.icon == "arrow.triangle.pull")
        #expect(board.linkIntents.isEmpty)
        #expect(board.hasBackgroundAgent)
        #expect(board.hostBrowser == GitHubPRsWidget.hostBrowser)
        #expect(board.intents.map(\.name) == ["start-code-review"])
        #expect(board.intents.first?.title == "Review GitHub PR")
    }

    @Test("Review GitHub PR keeps its placement and is disabled with no page")
    func reviewIntent() {
        let board = GitHubPRsWidget()
        #expect(board.intents.first?.placement == [.palette, .actionArea])
        #expect(board.intents.first?.isEnabled?() == false)
    }

    @Test("an opened link is shown as a tab and never attached")
    func openLinkIsNavigationOnly() {
        let github = GitHubPRWidget()
        let url = URL(string: "https://github.com/work42-ai/work42/pull/9/files#diff-1")!
        github.openLink(url)
        #expect(github.prs.isEmpty)
        #expect(github.displayedURLs == [url])
        #expect(github.urlForTabID(github.stableTabID(for: url.absoluteString)) == url.absoluteString)
    }

    @Test("isSamePage still answers for the same pull request (Work42 asks it through extension.isSamePage, SDK 3.9.0)")
    func samePage() {
        let github = GitHubPRWidget()
        #expect(github.isSamePage(URL(string: prURL + "/files")!, as: URL(string: prURL)!))
        #expect(!github.isSamePage(URL(string: "https://github.com/work42-ai/work42/pull/8")!, as: URL(string: prURL)!))
    }

    @Test("the manifest is an extension on SDK 3.9.0 with run-commands, the id is stable, and no dylib entry point is left")
    func manifest() throws {
        let yaml = try file("github/plugin.yaml")
        #expect(yaml.contains("name: github\n"))
        #expect(yaml.contains("version: 1.2.0"))
        #expect(yaml.contains("sdk_version: 3.9.0"))
        #expect(yaml.contains("runtime: extension"))
        #expect(yaml.contains("extension_bundle_id: com.work42.github.extension"))
        #expect(yaml.contains("- name: run-commands"))

        for widget in ["github", "github-prs"] {
            let declaration = try file("github/widgets/\(widget)/widget.yaml")
            #expect(declaration.contains("id: \(widget)\n"))
            #expect(declaration.contains("mcps: []"))
            #expect(declaration.contains("skills: [using-github]"))
        }
        for source in ["GitHubPRWidget.swift", "GitHubPRsWidget.swift", "Extension.swift"] {
            let text = try file("github/extension/Sources/\(source)")
            #expect(!text.contains("@_cdecl"), "\(source)")
            #expect(!text.contains("task42 event"), "\(source)")
            #expect(!text.contains("UserDefaults"), "\(source): the app's defaults are out of reach in the sandbox")
            #expect(!text.contains("ZStack"), "\(source): nothing may be drawn over the browser")
            #expect(!text.contains(".overlay("), "\(source): nothing may be drawn over the browser")
            #expect(!text.contains("until it is bridged"), "\(source): SDK 3.9.0 bridges the resolver and isSamePage")
        }
        let ext = try file("github/extension/Sources/Extension.swift")
        #expect(ext.contains(#"ExtensionWidgetFactory("github")"#))
        #expect(ext.contains(#"ExtensionWidgetFactory("github-prs")"#))
    }
}

// MARK: - The PR watcher (github)

@Suite("github PR watcher")
@MainActor
struct GitHubWatcherTests {

    @Test("first poll: header pills from gh, no event; the command uses the canonical URL")
    func firstPollSeeds() async {
        let shell = ScriptedShell([("gh pr view", ok(prJSON())), ("gh api", ok("[]"))])
        let tools = RecordingTools()
        let agent = GitHubBackgroundAgent()
        await agent.poll(services: background(storage: MemoryStorage(prs([prURL])), shell: shell, tools: tools))

        #expect(agent.headerLabels.map(\.text) == ["#7 \u{00B7} work42", "CI passing"])
        #expect(agent.headerLabels.allSatisfy { $0.groupId == prURL })
        #expect(tools.calls.isEmpty, "the first observation is the baseline")
        #expect(shell.commands.count == 2)
        #expect(shell.commands[0].hasPrefix("export PATH="))
        #expect(shell.commands[0].contains("gh pr view 'https://github.com/work42-ai/work42/pull/7' --json "))
        #expect(shell.commands[1].contains("gh api 'repos/work42-ai/work42/pulls/7/comments' --paginate"))
    }

    @Test("a new review and failing CI are posted through event_post with the old fingerprints, never task42")
    func eventsThroughEventPost() async {
        let shell = ScriptedShell([("gh pr view", ok(prJSON())), ("gh api", ok("[]"))])
        let tools = RecordingTools()
        let agent = GitHubBackgroundAgent()
        let services = background(storage: MemoryStorage(prs([prURL])), shell: shell, tools: tools)
        await agent.poll(services: services)

        let review = #"[{"id":"R1","author":{"login":"ana"},"state":"APPROVED","body":"ship it","submittedAt":"2026-12-01T10:00:00Z"}]"#
        let failing = #"[{"status":"COMPLETED","conclusion":"FAILURE","name":"build"}]"#
        shell.setResponses([("gh pr view", ok(prJSON(reviews: review, checks: failing))), ("gh api", ok("[]"))])
        await agent.poll(services: services)

        #expect(tools.calls.map(\.server) == ["work42-session", "work42-session"])
        #expect(tools.calls.map(\.tool) == ["event_post", "event_post"])
        #expect(tools.calls.allSatisfy { $0.session == nil }, "the widget's own session")
        #expect(tools.calls.map { $0.arguments["fingerprint"] } == [.string("review:R1"), .string("check:build:FAILURE")])
        #expect(tools.calls[0].arguments["message"]
                == .string("PR work42-ai/work42#7 review by @ana: APPROVED — \"ship it\""))
        #expect(agent.headerLabels.map(\.text) == ["#7 \u{00B7} work42", "CI: 1 failing", "1 approval"])
        #expect(shell.commands.allSatisfy { !$0.contains("task42") })
    }

    @Test("merged: the event is posted and github/prs gets status and merged_at")
    func mergedUpdatesStorage() async {
        let storage = MemoryStorage(prs([prURL]))
        let tools = RecordingTools()
        let agent = GitHubBackgroundAgent()
        await agent.poll(services: background(
            storage: storage,
            shell: ScriptedShell([("gh pr view", ok(prJSON(state: "MERGED", mergedAt: "2026-12-01T11:00:00Z"))),
                                  ("gh api", ok("[]"))]),
            tools: tools))

        #expect(tools.calls.map { $0.arguments["fingerprint"] } == [.string("state:merged:7")])
        #expect(storage.writes == ["github/prs"])
        let stored = PREntry.decode(from: storage.value("github/prs") ?? .null)
        #expect(stored == [PREntry(url: prURL, status: "merged", merged_at: "2026-12-01T11:00:00Z")])
    }

    @Test("outside a task session no event is posted (the old WORK42_TASK_ID guard)")
    func noEventWithoutTask() async {
        let tools = RecordingTools()
        let agent = GitHubBackgroundAgent()
        await agent.poll(services: background(
            storage: MemoryStorage(prs([prURL])),
            shell: ScriptedShell([("gh pr view", ok(prJSON(state: "CLOSED"))), ("gh api", ok("[]"))]),
            tools: tools, taskId: nil))
        #expect(tools.calls.isEmpty)
        #expect(agent.headerLabels.map(\.text) == ["#7 \u{00B7} work42", "CI passing"])
    }

    @Test("a stored URL never reaches the shell as written: bad names are skipped, extras are dropped")
    func storedURLIsNotInterpolated() async {
        let shell = ScriptedShell([("gh pr view", ok(prJSON())), ("gh api", ok("[]"))])
        let agent = GitHubBackgroundAgent()
        await agent.poll(services: background(
            storage: MemoryStorage(prs(["https://github.com/o$(touch%20/tmp/pwned)/r/pull/1",
                                        "https://github.com/../r/pull/1",
                                        "https://github.com/work42-ai/work42/pull/7?x=';touch /tmp/pwned;'"])),
            shell: shell, tools: RecordingTools()))
        #expect(shell.commands.count == 2, "only the valid PR is read")
        #expect(shell.commands.allSatisfy { !$0.contains("touch") && !$0.contains("$(") && !$0.contains("..") })
        #expect(shell.commands[0].contains("'https://github.com/work42-ai/work42/pull/7'"))
    }

    @Test("gh missing or signed out: no pill, no event, no error")
    func ghFailsSoft() async {
        let tools = RecordingTools()
        let agent = GitHubBackgroundAgent()
        await agent.poll(services: background(
            storage: MemoryStorage(prs([prURL])),
            shell: ScriptedShell([("gh", WidgetShellResult(stdout: "", stderr: "gh: command not found", exitCode: 127))]),
            tools: tools))
        #expect(agent.headerLabels.isEmpty)
        #expect(tools.calls.isEmpty)
    }

    @Test("idle-cheap: no PRs, no gh")
    func idleCheap() async {
        let shell = ScriptedShell([])
        await GitHubBackgroundAgent().poll(services: background(storage: MemoryStorage([:]), shell: shell,
                                                                tools: RecordingTools()))
        #expect(shell.commands.isEmpty)
    }

    @Test("the PR-watch interval comes from github/poll_interval_seconds, clamped, 60 s by default")
    func pollInterval() {
        #expect(GitHubBackgroundAgent.pollIntervalKey == "poll_interval_seconds")
        #expect(GitHubBackgroundAgent.pollIntervalSeconds(nil) == 60)
        #expect(GitHubBackgroundAgent.pollIntervalSeconds(.number(120)) == 120)
        #expect(GitHubBackgroundAgent.pollIntervalSeconds(.number(5)) == 15)
        #expect(GitHubBackgroundAgent.pollIntervalSeconds(.number(100_000)) == 3600)
        #expect(GitHubBackgroundAgent.pollIntervalSeconds(.number(0)) == 60)
        #expect(GitHubBackgroundAgent.pollIntervalSeconds(.string("90")) == 60)
    }
}

// MARK: - The review chips (github-prs)

@Suite("github-prs review chips")
@MainActor
struct GitHubPRsAgentTests {

    @Test("workspace repos from git remotes; a remote with a bad name never reaches gh; counts become chips")
    func chips() async {
        let remotes = "git@github.com:Work42-Ai/work42.git\nhttps://github.com/evil/$(touch /tmp/pwned)\nhttps://gitlab.com/a/b\n"
        let shell = ScriptedShell([
            ("git config --get remote.origin.url", ok(remotes)),
            ("--review-requested=@me", ok(#"[{"url":"a"},{"url":"b"}]"#)),
            ("--author=@me", ok("[]")),
        ])
        let agent = GitHubPRsReviewAgent()
        await agent.poll(services: background(storage: MemoryStorage([:]), shell: shell, tools: RecordingTools()))

        #expect(agent.headerLabels.map(\.text) == ["2 PRs to review"])
        let searches = shell.commands.filter { $0.contains("gh search prs") }
        #expect(searches.count == 2)
        #expect(searches.allSatisfy { $0.hasSuffix("--repo 'work42-ai/work42'") })
        #expect(shell.commands.dropFirst().allSatisfy { !$0.contains("touch") })
    }

    @Test("no GitHub repository: no gh search and no chip")
    func noRepos() async {
        let shell = ScriptedShell([("git config", ok(""))])
        let agent = GitHubPRsReviewAgent()
        await agent.poll(services: background(storage: MemoryStorage([:]), shell: shell, tools: RecordingTools()))
        #expect(agent.headerLabels.isEmpty)
        #expect(shell.commands.allSatisfy { !$0.contains("gh search") })
    }
}

// MARK: - Validation

@Suite("github names and refs")
struct GitHubRefTests {

    @Test("PR refs: valid GitHub names only")
    func refs() {
        let ref = parseGitHubPRRef("https://github.com/Work42-AI/work42.web/pull/42/files#diff")
        #expect(ref?.owner == "Work42-AI")
        #expect(ref?.repo == "work42.web")
        #expect(ref?.number == 42)
        #expect(ref?.canonicalURL == "https://github.com/Work42-AI/work42.web/pull/42")
        #expect(parseGitHubPRRef("https://github.com/a/b/pull/0") == nil)
        #expect(parseGitHubPRRef("https://github.com/a/b/issues/1") == nil)
        #expect(parseGitHubPRRef("https://example.com/a/b/pull/1") == nil)
        #expect(parseGitHubPRRef("https://github.com/.../b/pull/1") == nil)
    }

    @Test("GitHub names: letters, digits, - _ . only")
    func names() {
        #expect(isSafeGitHubName("work42-ai"))
        #expect(isSafeGitHubName("my_repo.js"))
        #expect(!isSafeGitHubName(""))
        #expect(!isSafeGitHubName(".."))
        #expect(!isSafeGitHubName("a b"))
        #expect(!isSafeGitHubName("a'b"))
        #expect(!isSafeGitHubName("$(id)"))
        #expect(!isSafeGitHubName("a;b"))
        #expect(!isSafeGitHubName("é"))
        #expect(!isSafeGitHubName(String(repeating: "a", count: 101)))
    }
}
