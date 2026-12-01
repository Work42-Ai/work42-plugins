import Foundation
import Testing
import Work42PluginKit
@testable import Patrol42Hooks

/// Answers each command from `responses` (first matching prefix wins; unmatched commands exit 1) and records it.
nonisolated final class ScriptedShell: WidgetShellService, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private let responses: [(prefix: String, result: WidgetShellResult)]

    init(_ responses: [(String, WidgetShellResult)]) {
        self.responses = responses.map { (prefix: $0.0, result: $0.1) }
    }

    var commands: [String] { lock.withLock { log } }

    func run(command: String) async throws -> WidgetShellResult {
        lock.withLock { log.append(command) }
        return responses.first { command.hasPrefix($0.prefix) }?.result
            ?? WidgetShellResult(stdout: "", stderr: "unexpected", exitCode: 1)
    }
}

/// Runs a command for real through `/bin/sh -c`, as Work42's shell service does.
nonisolated struct RealShell: WidgetShellService {
    func run(command: String) async throws -> WidgetShellResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        process.waitUntilExit()
        return WidgetShellResult(
            stdout: String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
            stderr: String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
            exitCode: process.terminationStatus)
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
        return .object([:])
    }
}

nonisolated final class NoStorage: WidgetStorageService, @unchecked Sendable {
    func get(namespace: String, key: String) async throws -> WidgetJSONValue? { nil }
    func list(namespace: String) async throws -> [String: WidgetJSONValue] { [:] }
    func set(key: String, value: WidgetJSONValue) async throws { Issue.record("the hook must not write its own namespace") }
    func delete(key: String) async throws {}
}

private let ok = { (stdout: String) in WidgetShellResult(stdout: stdout, stderr: "", exitCode: 0) }
private let prURL = "https://github.com/Work42-Ai/work42/pull/123"

private func context(_ params: [String: WidgetJSONValue], shell: any WidgetShellService,
                     tools: any WidgetToolService, worktree: String = "/ws") -> SessionCreateContext {
    SessionCreateContext(sessionId: "s1", name: "Review", worktreePath: worktree, params: params,
                         storage: NoStorage(), shell: shell, tools: tools)
}

@Suite("patrol42 onCreate hook")
struct Patrol42HooksTests {

    // MARK: Parsing

    @Test("PR URLs parse with fragments, queries and /files, lower-cased")
    func parsePR() {
        let expected = Patrol42Hooks.PR(owner: "work42-ai", repo: "work42", number: "123")
        #expect(Patrol42Hooks.parsePR(prURL) == expected)
        #expect(Patrol42Hooks.parsePR("  \(prURL)/files#diff-1  ") == expected)
        #expect(Patrol42Hooks.parsePR("\(prURL)?w=1") == expected)
        #expect(Patrol42Hooks.parsePR("github.com/Work42-Ai/work42/pull/123") == expected)
        #expect(Patrol42Hooks.parsePR("https://github.com/Work42-Ai/work42/issues/123") == nil)
        #expect(Patrol42Hooks.parsePR("https://github.com/Work42-Ai/work42/pull/abc") == nil)
        #expect(Patrol42Hooks.parsePR("https://gitlab.com/a/b/pull/1") == nil)
    }

    @Test("origin URLs parse for ssh and https, .git stripped")
    func parseOrigin() {
        let ssh = Patrol42Hooks.parseOwnerRepo(fromOrigin: "git@github.com:Work42-Ai/Work42.git\n")
        #expect(ssh?.owner == "work42-ai" && ssh?.repo == "work42")
        let https = Patrol42Hooks.parseOwnerRepo(fromOrigin: "https://github.com/work42-ai/work42-sdk")
        #expect(https?.owner == "work42-ai" && https?.repo == "work42-sdk")
        #expect(Patrol42Hooks.parseOwnerRepo(fromOrigin: "git@gitlab.com:a/b.git") == nil)
    }

    @Test("the github/prs seed is one open PR")
    func prsSeed() throws {
        let data = Data(Patrol42Hooks.githubPrsJSON(prURL: prURL).utf8)
        let value = try JSONDecoder().decode(WidgetJSONValue.self, from: data)
        #expect(value == .array([.object(["url": .string(prURL), "status": .string("open")])]))
    }

    @Test("shell quoting survives embedded single quotes")
    func quoting() {
        #expect(Patrol42Hooks.shellQuote("/a b/it's") == "'/a b/it'\\''s'")
    }

    // MARK: Repo candidates

    @Test("listing: children sorted, else the container, else nothing")
    func listingParse() {
        #expect(Patrol42Hooks.repoCandidates(fromListing: "web\napp\n.\n", under: "/ws") == ["/ws/app", "/ws/web"])
        #expect(Patrol42Hooks.repoCandidates(fromListing: ".\n", under: "/ws") == ["/ws"])
        #expect(Patrol42Hooks.repoCandidates(fromListing: "", under: "/ws") == [])
    }

    @Test("the listing command finds what the in-process FileManager scan found")
    func listingCommandOnDisk() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("patrol42 it's \(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        // Multi-repo container: two repos (one a worktree whose .git is a file), a plain folder, a hidden repo, a file.
        for dir in ["b-repo/.git", "a-repo", "plain", ".hidden/.git"] {
            try fm.createDirectory(at: root.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try Data("gitdir: /x".utf8).write(to: root.appendingPathComponent("a-repo/.git"))
        try Data().write(to: root.appendingPathComponent("file.txt"))
        let multi = try await Patrol42Hooks.repoCandidates(under: root.path, shell: RealShell())
        #expect(multi == [root.appendingPathComponent("a-repo").path, root.appendingPathComponent("b-repo").path])

        // Single-repo container: the container itself.
        let single = root.appendingPathComponent("single")
        try fm.createDirectory(at: single.appendingPathComponent(".git"), withIntermediateDirectories: true)
        #expect(try await Patrol42Hooks.repoCandidates(under: single.path, shell: RealShell()) == [single.path])

        // Neither, and a missing folder: nothing.
        #expect(try await Patrol42Hooks.repoCandidates(under: root.appendingPathComponent("plain").path,
                                                       shell: RealShell()) == [])
        #expect(try await Patrol42Hooks.repoCandidates(under: root.appendingPathComponent("gone").path,
                                                       shell: RealShell()) == [])
    }

    // MARK: onCreate

    @Test("no pr_url: nothing runs")
    func noURL() async throws {
        let shell = ScriptedShell([]), tools = RecordingTools()
        try await Patrol42Hooks().onCreate(context([:], shell: shell, tools: tools))
        try await Patrol42Hooks().onCreate(context(["pr_url": .string("  ")], shell: shell, tools: tools))
        #expect(shell.commands.isEmpty && tools.calls.isEmpty)
    }

    @Test("a PR URL: match the repo, fetch, check out, seed github/prs, nothing else")
    func happyPath() async throws {
        let shell = ScriptedShell([
            ("cd '/ws' ", ok("other\nwork42\n")),
            ("git -C '/ws/other' config", ok("git@github.com:someone/else.git\n")),
            ("git -C '/ws/work42' config", ok("git@github.com:Work42-Ai/work42.git\n")),
            ("git -C '/ws/work42' fetch", ok("")),
            ("git -C '/ws/work42' checkout", ok("")),
        ])
        let tools = RecordingTools()
        try await Patrol42Hooks().onCreate(context(["pr_url": .string(prURL)], shell: shell, tools: tools))

        #expect(shell.commands == [
            Patrol42Hooks.listRepoCandidatesCommand(worktreePath: "/ws"),
            "git -C '/ws/other' config --get remote.origin.url",
            "git -C '/ws/work42' config --get remote.origin.url",
            "git -C '/ws/work42' fetch origin refs/pull/123/head",
            "git -C '/ws/work42' checkout FETCH_HEAD",
        ])
        #expect(!shell.commands.contains { $0.contains("todo42") })
        #expect(tools.calls.count == 1)
        let call = try #require(tools.calls.first)
        #expect(call.server == "work42-session" && call.tool == "storage_set" && call.session == nil)
        #expect(call.arguments["key"] == .string("github/prs"))
        #expect(call.arguments["value"] == .array([.object(["url": .string(prURL), "status": .string("open")])]))
    }

    @Test("not a PR URL: throws before running anything")
    func badURL() async {
        let shell = ScriptedShell([]), tools = RecordingTools()
        await #expect(throws: WidgetServiceError.self) {
            try await Patrol42Hooks().onCreate(context(["pr_url": .string("https://example.com")], shell: shell, tools: tools))
        }
        #expect(shell.commands.isEmpty)
    }

    @Test("no matching repo: throws, nothing fetched or seeded")
    func noRepo() async {
        let shell = ScriptedShell([
            ("cd '/ws' ", ok("other\n")),
            ("git -C '/ws/other' config", ok("https://github.com/someone/else\n")),
        ])
        let tools = RecordingTools()
        await #expect(throws: WidgetServiceError.self) {
            try await Patrol42Hooks().onCreate(context(["pr_url": .string(prURL)], shell: shell, tools: tools))
        }
        #expect(!shell.commands.contains { $0.contains(" fetch ") })
        #expect(tools.calls.isEmpty)
    }

    @Test("a failed fetch throws and seeds nothing")
    func fetchFails() async {
        let shell = ScriptedShell([
            ("cd '/ws' ", ok(".\n")),
            ("git -C '/ws' config", ok("https://github.com/work42-ai/work42.git")),
            ("git -C '/ws' fetch", WidgetShellResult(stdout: "", stderr: "fatal: couldn't find remote ref", exitCode: 128)),
        ])
        let tools = RecordingTools()
        await #expect(throws: WidgetServiceError.self) {
            try await Patrol42Hooks().onCreate(context(["pr_url": .string(prURL)], shell: shell, tools: tools))
        }
        #expect(!shell.commands.contains { $0.contains("checkout") })
        #expect(tools.calls.isEmpty)
    }

    // MARK: Manifest

    @Test("plugin.yaml: extension runtime on SDK 3.8.0, run-commands declared, no dylib hook left")
    func manifest() throws {
        let plugin = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("patrol42")
        let yaml = try String(contentsOf: plugin.appendingPathComponent("plugin.yaml"), encoding: .utf8)
        #expect(yaml.contains("\nruntime: extension\n"))
        #expect(yaml.contains("\nsdk_version: 3.8.0\n"))
        #expect(yaml.contains("\nversion: 1.1.0\n"))
        #expect(yaml.contains("extension_bundle_id: com.work42.patrol42.extension"))
        #expect(yaml.contains("- name: run-commands"))
        #expect(!FileManager.default.fileExists(atPath: plugin.appendingPathComponent("Sources/Plugin.swift").path))
        let hook = try String(contentsOf: plugin.appendingPathComponent("extension/Sources/Patrol42Hooks.swift"),
                              encoding: .utf8)
        #expect(!hook.contains("@_cdecl"))
        #expect(!hook.contains("todo42 todos add --title"))
    }
}
