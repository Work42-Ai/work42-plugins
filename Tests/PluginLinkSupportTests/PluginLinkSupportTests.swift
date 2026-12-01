import Foundation
import Testing
@testable import PluginLinkSupport

@Suite("Shipped plugin link handling")
struct PluginLinkSupportTests {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func source(_ relativePath: String) throws -> String {
        try String(contentsOf: repositoryRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }

    @Test("GitHub claims its web origin and preserves routes and fragments")
    func githubMatcher() throws {
        let regex = try Regex(GitHubWidgetLinkSupport.webURLPattern)

        #expect("https://github.com/work42-ai/work42".wholeMatch(of: regex) != nil)
        #expect("https://github.com/work42-ai/work42/pull/42#discussion_r99".wholeMatch(of: regex) != nil)
        #expect("https://github.com/work42-ai/work42/pull/42/files?diff=split#L20".wholeMatch(of: regex) != nil)
        #expect("https://github.com/work42-ai/work42/issues/42".wholeMatch(of: regex) != nil)
        #expect("https://github.com/settings/profile".wholeMatch(of: regex) != nil)
        #expect("https://github.com?return_to=%2Fwork42-ai%2Fwork42".wholeMatch(of: regex) != nil)
        #expect("https://github.com#readme".wholeMatch(of: regex) != nil)
        #expect("http://github.com/work42-ai/work42".wholeMatch(of: regex) != nil)
        #expect("HTTPS://GITHUB.COM/YARN-RP/WORK42/PULL/42".wholeMatch(of: regex) != nil)
        #expect("https://github.com.evil.example/work42-ai/work42".wholeMatch(of: regex) == nil)
        #expect("https://notgithub.com/work42-ai/work42".wholeMatch(of: regex) == nil)
        #expect("https://example.com/work42-ai/work42/pull/42".wholeMatch(of: regex) == nil)
        #expect("git@github.com:work42-ai/work42.git".wholeMatch(of: regex) == nil)
    }

    // "Jira claims Atlassian Cloud URLs and preserves fragments" moved to JiraWidgetsTests (WOR-925): jira's link pattern
    // now lives in its extension's sources, which the `JiraWidgets` target compiles.

    @Test("Transient GitHub navigation does not alter attached PRs")
    func transientGitHubURL() {
        let attached = [URL(string: "https://github.com/work42-ai/work42/pull/1")!]
        let opened = URL(string: "https://github.com/work42-ai/work42/pull/2/files#L20")!

        let displayed = GitHubWidgetLinkSupport.displayedURLs(attached: attached, opened: opened)

        #expect(attached.map(\.absoluteString) == ["https://github.com/work42-ai/work42/pull/1"])
        #expect(displayed.map(\.absoluteString) == [
            "https://github.com/work42-ai/work42/pull/1",
            "https://github.com/work42-ai/work42/pull/2/files#L20",
        ])
        #expect(GitHubWidgetLinkSupport.displayedURLs(attached: attached, opened: attached[0]).count == 1)
    }

    @Test("Every shipped widget explicitly declares link intents")
    func explicitDeclarations() throws {
        let github = try source("github/extension/Sources/GitHubPRWidget.swift")
        let githubHome = try source("github/extension/Sources/GitHubPRsWidget.swift")
        let jira = try source("jira/extension/Sources/JiraWidget.swift")
        let jiraHome = try source("jira/extension/Sources/JiraBoardWidget.swift")

        #expect(github.contains("var linkIntents: [WidgetLinkIntentSpec]"))
        #expect(github.contains("GitHubWidgetLinkSupport.webURLPattern"))
        #expect(jira.contains("var linkIntents: [WidgetLinkIntentSpec]"))
        #expect(jira.contains("JiraWidgetLinkSupport.cloudURLPattern"))
        #expect(githubHome.contains("let linkIntents: [WidgetLinkIntentSpec] = []"))
        #expect(jiraHome.contains("let linkIntents: [WidgetLinkIntentSpec] = []"))
    }

    @Test("Domain Open Link handlers use navigation-only paths")
    func navigationOnlyHandlers() throws {
        let github = try source("github/extension/Sources/GitHubPRWidget.swift")
        let jira = try source("jira/extension/Sources/JiraWidget.swift")

        #expect(github.contains("self?.openLink(url)"))
        #expect(jira.contains("self?.openLink(url)"))
        #expect(github.contains("func openLink(_ url: URL)"))
        #expect(jira.contains("func openLink(_ url: URL)"))

        let githubHandler = github.components(separatedBy: "func openLink(_ url: URL)")[1]
            .components(separatedBy: "func stableTabID")[0]
        // Each handler's body runs from `func openLink` to the next method, `func stableTabID`, in both widgets. (jira's
        // slice used to end at "// MARK: - Load from storage", which WOR-860 moved above openLink, so it ran to the end
        // of the file and caught writeIssues' storage write, not the handler's.)
        let jiraHandler = jira.components(separatedBy: "func openLink(_ url: URL)")[1]
            .components(separatedBy: "func stableTabID")[0]
        #expect(jiraHandler.contains("openedLinkURL = url"))
        #expect(!githubHandler.contains("storage."))
        #expect(!jiraHandler.contains("storage."))
    }

    // MARK: Same pull request stays in the tab (WOR-148)

    private func samePR(_ url: String, _ page: String) -> Bool {
        GitHubWidgetLinkSupport.isSamePullRequest(URL(string: url)!, as: URL(string: page)!)
    }

    @Test("every sub-route and anchor of the pull request being viewed is the same page")
    func subRoutesAreTheSamePage() {
        let pr = "https://github.com/work42-ai/work42/pull/42"
        for sub in ["", "/", "/files", "/commits", "/checks", "/files?w=1", "/files#diff-abc", "/commits/abc123",
                    "#discussion_r99", "?diff=split#L20", "/changes"] {
            #expect(samePR(pr + sub, pr), "\(sub)")
            #expect(samePR(pr, pr + sub), "back from \(sub)")
            #expect(samePR(pr + sub, pr + "/files"), "\(sub) from /files")
        }
    }

    @Test("owner and repository compare case-insensitively, the host may be www, the scheme http")
    func sameIdentityDespiteSpelling() {
        #expect(samePR("https://github.com/Work42-AI/Work42/pull/42/files", "https://github.com/work42-ai/work42/pull/42"))
        #expect(samePR("https://www.github.com/work42-ai/work42/pull/42", "https://github.com/work42-ai/work42/pull/42/files"))
        #expect(samePR("http://github.com/work42-ai/work42/pull/42", "https://github.com/work42-ai/work42/pull/42"))
        #expect(samePR("https://github.com/work42-ai/work42/pull/042", "https://github.com/work42-ai/work42/pull/42"))
    }

    @Test("another pull request, another repository, or a non-PR page is not the same page")
    func differentPagesAreNot() {
        let page = "https://github.com/work42-ai/work42/pull/42/files"
        for other in [
            "https://github.com/work42-ai/work42/pull/43",
            "https://github.com/work42-ai/work42/pull/4",
            "https://github.com/work42-ai/other/pull/42",
            "https://github.com/someone/work42/pull/42",
            "https://github.com/work42-ai/work42",
            "https://github.com/work42-ai/work42/issues/42",
            "https://github.com/work42-ai/work42/pulls",
            "https://github.com/work42-ai/work42/pull/not-a-number",
            "https://github.com/settings/profile",
            "https://github.com.evil.example/work42-ai/work42/pull/42",
            "https://example.com/work42-ai/work42/pull/42",
            "git@github.com:work42-ai/work42.git",
        ] {
            #expect(!samePR(other, page), "\(other)")
        }
    }

    @Test("a page that is not a pull request makes nothing the same page")
    func nonPullRequestPageNeverMatches() {
        for page in ["https://github.com/work42-ai/work42", "https://github.com/work42-ai/work42/issues/42",
                     "https://github.com/work42-ai/work42/pulls", "https://example.com/"] {
            #expect(!samePR("https://github.com/work42-ai/work42/pull/42", page), "\(page)")
            #expect(!samePR(page, page), "\(page) is not a pull request, so it is not the same page as itself either")
        }
    }
}
