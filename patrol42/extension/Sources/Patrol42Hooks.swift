// Patrol42Hooks.swift — patrol42's onCreate session hook, run in the plugin's
// extension process (`runtime: extension`; returned from `sessionHooks` in
// Extension.swift).
//
// Reproduces the imperative creation work the built-in code-review path
// (work42/Sources/Work42App/Sessions/SessionFactory.ensureCodeReviewSession)
// used to do, now trigger-independent: resolve the GitHub PR URL, find the
// workspace sub-repo whose `origin` matches the PR, fetch the PR head
// (`refs/pull/<N>/head`) there and check it out detached, and seed the
// `github/prs` storage the github widget + Done gate read.
//
// `review/pr_url` is NOT written here — it is seeded declaratively from
// session-types/code-review.json's `pr_url` arg (SessionMint's generic
// arg->storage path) before onCreate ever runs. The arg still reaches this
// hook via `context.params["pr_url"]`.
//
// The extension is sandboxed and links only the public SDK, so it cannot read
// the workspace folder or reach Work42Core's Work42Link / RepoDiscovery. PR
// parsing is done in-hook; the sub-repo listing and the git work go through
// `context.shell` (there is no typed git service, hence `run-commands` in
// plugin.yaml) and the cross-namespace storage seed through `context.tools`
// (the `storage_set` tool).
//
// The review To-Do the in-process hook added (`todo42 todos add`) is gone: the
// To-Dos feature is being removed, as in task42's and linear42's hooks.

import Foundation
import Work42PluginKit

final class Patrol42Hooks: Work42SessionHooks {
    func onCreate(_ context: SessionCreateContext) async throws {
        // No pr_url -> an empty code-review session (the built-in no-arg
        // creation path, e.g. the Home "Review PR" button): nothing to resolve.
        // The PR is attached later via the github widget. This preserves the
        // pre-conversion behaviour exactly — creation without a URL is valid.
        guard case let .string(prURL)? = context.params["pr_url"],
              !prURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }

        guard let pr = Self.parsePR(prURL) else {
            throw WidgetServiceError(
                message: "not a GitHub PR URL: \"\(prURL)\"",
                suggestion: "expected github.com/<owner>/<repo>/pull/<N>"
            )
        }

        // Find the workspace sub-repo whose origin is this PR's repo.
        guard let repoPath = try await Self.matchRepo(pr, under: context.worktreePath, shell: context.shell) else {
            throw WidgetServiceError(
                message: "no workspace repository matches \(pr.owner)/\(pr.repo) for PR #\(pr.number)",
                suggestion: "open this PR from a workspace that contains its repository"
            )
        }

        // Fetch the PR head + check it out detached (the same stable pull ref
        // the old WorktreeEngine.existingRef path used). Fork PRs are covered:
        // refs/pull/<N>/head resolves regardless of the PR's source fork.
        let fetch = try await context.shell.run(command: Self.fetchCommand(repoPath: repoPath, number: pr.number))
        guard fetch.exitCode == 0 else {
            throw WidgetServiceError(
                message: "git fetch of PR #\(pr.number) failed (exit \(fetch.exitCode)): \(fetch.stderr)",
                suggestion: "check the PR number and that `origin` is reachable in \(repoPath)"
            )
        }
        let checkout = try await context.shell.run(command: Self.checkoutCommand(repoPath: repoPath))
        guard checkout.exitCode == 0 else {
            throw WidgetServiceError(
                message: "git checkout of PR #\(pr.number) failed (exit \(checkout.exitCode)): \(checkout.stderr)",
                suggestion: "the fetched ref could not be checked out into \(repoPath)"
            )
        }

        // Seed github/prs (the github widget + Done gate read it). Written with the
        // `storage_set` tool because the hook's storage service writes only the
        // plugin's own namespace — github/prs is a cross-namespace seed.
        let prsJSON = Self.githubPrsJSON(prURL: prURL)
        do {
            let prs = try JSONDecoder().decode(WidgetJSONValue.self, from: Data(prsJSON.utf8))
            _ = try await context.tools.call(
                server: "work42-session", tool: "storage_set",
                arguments: ["key": .string("github/prs"), "value": prs], session: nil)
        } catch {
            throw WidgetServiceError(
                message: "seeding github/prs failed: \(error.localizedDescription)",
                suggestion: "check the session resolves and the Work42 app is running"
            )
        }
    }

    // MARK: - PR URL parsing

    struct PR: Equatable { let owner: String; let repo: String; let number: String }

    /// Parse `https://github.com/<owner>/<repo>/pull/<N>` (tolerating a
    /// trailing `/files`, `#fragment`, or `?query`). Owner/repo are lower-cased
    /// so origin comparison is case-insensitive, matching Work42Link.
    static func parsePR(_ raw: String) -> PR? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hash = s.firstIndex(of: "#") { s = String(s[..<hash]) }
        if let q = s.firstIndex(of: "?") { s = String(s[..<q]) }
        guard let range = s.range(of: "github.com/") else { return nil }
        let path = s[range.upperBound...].split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard path.count >= 4, path[2] == "pull",
              path[3].allSatisfy(\.isNumber), !path[3].isEmpty else { return nil }
        return PR(owner: path[0].lowercased(), repo: path[1].lowercased(), number: path[3])
    }

    /// Parse an `owner/repo` pair out of a git remote origin URL
    /// (`git@github.com:owner/repo.git` or `https://github.com/owner/repo.git`),
    /// lower-cased and `.git`-stripped, or nil when it is not a GitHub origin.
    static func parseOwnerRepo(fromOrigin origin: String) -> (owner: String, repo: String)? {
        var s = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasSuffix(".git") { s = String(s.dropLast(4)) }
        let marker = s.contains("github.com:") ? "github.com:" : "github.com/"
        guard let range = s.range(of: marker) else { return nil }
        let parts = s[range.upperBound...].split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 2 else { return nil }
        return (parts[0].lowercased(), parts[1].lowercased())
    }

    // MARK: - Repo matching

    /// The absolute path of the sub-repo (a worktree child directory, or the
    /// container itself for a single-repo workspace) whose `origin` remote is
    /// `pr.owner/pr.repo`, or nil when none matches.
    static func matchRepo(
        _ pr: PR, under worktreePath: String, shell: any WidgetShellService
    ) async throws -> String? {
        for candidate in try await repoCandidates(under: worktreePath, shell: shell) {
            let result = try await shell.run(command: originCommand(repoPath: candidate))
            guard result.exitCode == 0 else { continue }
            guard let parsed = parseOwnerRepo(fromOrigin: result.stdout) else { continue }
            if parsed.owner == pr.owner && parsed.repo == pr.repo { return candidate }
        }
        return nil
    }

    /// Candidate repo directories: every depth-1 child of the container that
    /// holds a `.git` (multi-repo workspaces), plus the container itself when
    /// it is a lone repo. Absolute paths. Listed through the shell because the
    /// sandboxed extension cannot read the workspace folder itself.
    static func repoCandidates(under worktreePath: String, shell: any WidgetShellService) async throws -> [String] {
        let listing = try await shell.run(command: listRepoCandidatesCommand(worktreePath: worktreePath))
        guard listing.exitCode == 0 else { return [] }
        return repoCandidates(fromListing: listing.stdout, under: worktreePath)
    }

    /// Turns `listRepoCandidatesCommand`'s output (one child name a line, `.`
    /// when the container itself holds a `.git`) into candidate paths: the
    /// children, sorted, or else the container.
    static func repoCandidates(fromListing listing: String, under worktreePath: String) -> [String] {
        let lines = listing.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        let children = lines.filter { $0 != "." && !$0.hasPrefix(".") }.sorted()
        if !children.isEmpty {
            return children.map { (worktreePath as NSString).appendingPathComponent($0) }
        }
        return lines.contains(".") ? [worktreePath] : []
    }

    // MARK: - Shell commands
    //
    // Every command the hook runs (the PR's "Shell access" section lists these).

    /// Lists the non-hidden child directories holding a `.git`, then `.` when
    /// the container holds one itself. Read-only. A missing container exits 1.
    static func listRepoCandidatesCommand(worktreePath: String) -> String {
        "cd \(shellQuote(worktreePath)) || exit 1; "
            + "for d in *; do if [ -d \"$d\" ] && [ -e \"$d/.git\" ]; then printf '%s\\n' \"$d\"; fi; done; "
            + "if [ -e .git ]; then printf '.\\n'; fi"
    }

    static func originCommand(repoPath: String) -> String {
        "git -C \(shellQuote(repoPath)) config --get remote.origin.url"
    }

    static func fetchCommand(repoPath: String, number: String) -> String {
        "git -C \(shellQuote(repoPath)) fetch origin refs/pull/\(number)/head"
    }

    static func checkoutCommand(repoPath: String) -> String {
        "git -C \(shellQuote(repoPath)) checkout FETCH_HEAD"
    }

    // MARK: - Encoding helpers

    /// The canonical-JSON `github/prs` seed: a one-element array with the PR
    /// url + an `open` status (the PR-watch loop advances it later).
    static func githubPrsJSON(prURL: String) -> String {
        let value: WidgetJSONValue = .array([.object([
            "url": .string(prURL),
            "status": .string("open"),
        ])])
        guard let data = try? JSONEncoder().encode(value),
              let json = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return json
    }

    /// POSIX single-quote shell escaping for a value interpolated into a
    /// `/bin/sh -c` command line — wraps in single quotes, escaping an embedded
    /// `'` as `'\''`. Matches task42's hook.
    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
