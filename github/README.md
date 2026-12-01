# github — Work42 GitHub plugin

Provides two GitHub widgets for Work42 sessions: the `github` PR browser (one
tab per attached PR, background watch loop) and the `github-prs` open-PRs list
(all your open PRs with one-click code-review session launch).

## Bundle layout

```
github/
  plugin.yaml                   runtime: extension, SDK 3.9.0, permissions (run-commands)
  extension/Sources/            the extension, compiled at install time (WOR-924)
    Extension.swift             @main: the two widget factories
    GitHubPRWidget.swift        widget:github + its background agent (PR watch, events, PR pills)
    GitHubPRsWidget.swift       widget:github-prs + its background agent ("N to review" / "N in review")
    GitHubLinkSupport.swift     the github.com Open Link pattern and same-PR helpers
  widgets/
    github/                     widget.yaml (id, title, skills) + SKILL.md
    github-prs/                 widget.yaml + SKILL.md + README.md
  skills/
    using-github/
      SKILL.md                  plugin-level skill: how both widgets work together
  tab-templates/
    github-review.json          UserTabTemplate: "GitHub Review" (UUID 1a2b3c4d-…)
```

## Runtime

github runs in its own extension process (`runtime: extension`, SDK 3.9.0).
Both widgets are browser-based (`Work42HostBrowserWidget`): each
`BrowserSurface` is a spot (`"main"`) that Work42 fills with that widget
instance's own browser, visible to agents, the iPad mirror and snapshots.
`github` uses the Browser widget's login (`"browser"` data store); `github-prs`
keeps its own `"github"` login store, as before (Work42 honours the store a
widget declares). Nothing is drawn over a surface: empty, loading and error
states replace the browser, and the attach and add-repository forms are sheets.

The PR-watch interval (Settings → Plugins) reaches the sandboxed extension as
`github/poll_interval_seconds`, which Work42 writes into each session's storage.

**Shell access (deliberate exception).** There is no typed GitHub service, and
GitHub's API needs credentials only the signed-in `gh` CLI has. So the widgets
run `gh` (and `git` to list the workspace's repositories) through
`services.shell`, which needs the `run-commands` permission. Every owner,
repository and PR number put on a command line is validated first (stored PR
URLs are agent-writable), and every call is fail-soft: without `gh`, or with
the permission refused, the pills and chips just don't appear. PR activity
events go through Work42's `event_post` tool, not the shell.

**Comment labels and same-PR links (SDK 3.9.0).** The PR browser's spot says
it has a selection resolver, so Work42 asks the extension for a comment's
label (`extension.resolveSelection`): "PR #N · path:L12–L18" via `gh pr diff`,
or "PR #N · File.swift" / "PR #N" when the diff can't place the selection. With
no answer within 10 s, `gh` signed out, or any failure, the comment keeps the
page-title label. Open Link asks the widget's `isSamePage`
(`extension.isSamePage`, 300 ms): a link inside the PR being viewed (files,
commits, checks, an anchor) navigates in its tab; another PR, a repository or
an issue opens a new tab. `github-prs` has no resolver: plain page-title labels.

## What the widgets do

### widget:github

- Reads/writes `github/prs` (JSON array of `{url, status, merged_at}`) via
  `services.storage`.
- One `BrowserSurface` tab per attached PR; supports attach/detach in-widget.
- Declares HTTP(S) `github.com` URLs to Work42's `Open Link` intent, including
  repositories and pull requests. A clicked link opens as a transient browser
  tab without attaching a PR or changing `github/prs`; URL routes, queries,
  and fragments are preserved.
- Background poll loop (the PR-watch interval, 60 s by default) delivers PR
  activity as fingerprinted `[system event]`s via Work42's `event_post` tool.
- Text-selection bubble for attaching quoted PR content to the chat composer,
  with diff-anchor resolution via `gh pr diff` (see "Comment labels and
  same-PR links" above).

### widget:github-prs

- Opens one PR-list browser tab per GitHub repository in the workspace.
- Explicitly declares no link-opening handlers; it remains a Home dashboard,
  not an `Open Link` destination.
- A GitHub-branded “Review GitHub PR” action for the currently viewed PR.
- The action resolves GitHub's stable pull-request head ref and fires `session.open` (typeId `codeReview`)
  with structured branch and initial widget-storage arguments, titling the
  session "Code Review: <PR title>" (fail-soft to "Code Review: PR #<number>").
- Session creation failures stay visible in Work42's blocking error dialog.

## Installing

```bash
work42 plugin install /path/to/work42-plugins/github
```

Or install from the git URL:

```bash
work42 plugin install https://github.com/work42-ai/work42-plugins/github
```

The `github` plugin is also bundled inside the Work42 app and auto-installed
on first launch — manual install is only needed for modified copies or
development builds.

## See also

- `skills/using-github/SKILL.md` — full plugin skill (storage, events, intents)
- `widgets/github/SKILL.md` — widget-level skill (storage keys, CLI commands)
- Work42 repo `docs/plugins.md` — plugin format reference and authoring guide
