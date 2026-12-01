# jira — Work42 Jira plugin

Provides two Jira widgets for Work42 sessions: the `jira` issue browser (renders
the issue linked to the current session) and the `jira-my-issues` assigned-issues
list (all your assigned issues with one-click work session launch).

## Bundle layout

```
jira/
  plugin.yaml                   runtime: extension, SDK 3.8.0, permissions (run-commands)
  extension/Sources/            the extension, compiled at install time (WOR-925)
    Extension.swift             @main: the two widget factories
    JiraWidget.swift            widget:jira + its background agent (issue chips)
    JiraBoardWidget.swift       widget:jira-my-issues + its background agent ("N assigned")
    JiraLinkSupport.swift       the Atlassian Cloud Open Link pattern
  widgets/
    jira/                       widget.yaml (id, title, skills) + SKILL.md
    jira-my-issues/             widget.yaml + SKILL.md + README.md
  skills/
    using-jira/                 plugin-level skill: how both widgets work together
    using-jira-cli/             operating Jira through Atlassian's acli
  tab-templates/
    jira-work.json              UserTabTemplate: "Jira Work" (UUID 2b3c4d5e-…)
```

## Runtime

jira runs in its own extension process (`runtime: extension`, SDK 3.8.0). Both
widgets are browser-based (`Work42HostBrowserWidget`): each `BrowserSurface` is
a spot (`"main"`) that Work42 fills with that widget instance's own browser,
signed in with the Browser widget's login (`"browser"` data store), and visible
to agents, the iPad mirror and snapshots. Nothing is drawn over a surface: the
board's "Edit board" button sits in a bar under the browser, and the attach and
edit forms are sheets.

**Shell access (deliberate exception).** There is no typed Jira service, and
Jira's REST API would need credentials the plugin does not have (sign-in is the
shared browser login). So the optional enrichments use Atlassian's `acli`
through `services.shell`, which needs the `run-commands` permission: issue chip
status and labels, the session name "KEY: summary", and the "N assigned" chip.
Every call is fail-soft: without `acli`, or with the permission refused, chips
show the key only and sessions are named after the key. The one-time "acli
missing" notice goes through Work42's `event_post` tool, not the shell.

## Tests

The widgets are built and tested by this repository's `Package.swift` against
the public SDK (the sibling `work42-sdk` checkout, or `WORK42_SDK_PATH`):

```bash
WORK42_SDK_PATH=/path/to/work42-sdk swift test --filter JiraWidgetsTests
```

## What the widgets do

### widget:jira

- Reads/writes `jira/url` and `jira/key` via `services.storage` (own namespace
  `"jira"`, since widget id == storage namespace).
- Empty state: a paste-URL form that writes `jira/url` + the parsed `jira/key`.
- Assigned state: full-page `BrowserSurface` for the issue, sharing the
  `"browser"` cookie jar with the built-in Browser widget — sign in once.
- Declares Atlassian Cloud URLs to Work42's `Open Link` intent. A clicked link
  navigates the in-memory browser only and does not write `jira/url` or
  `jira/key`; URL routes, queries, and fragments are preserved.
- "Change ticket" button returns to the paste-URL form.

### widget:jira-my-issues

- Explicitly declares no link-opening handlers; it remains a Home dashboard,
  not an `Open Link` destination.
- Fetches issues assigned to the current user via the Jira REST API
  (`jql=assignee=currentUser()`) using credentials from the `jira` storage
  namespace (`jira/base`, `jira/email`, `jira/token`).
- One row per issue with a "Start work session" button.
- The button fires `services.intents.execute(id: "global.new.task", params:
  ["jiraURL": issueURL])`, creating a task session seeded with that issue's
  `jira/url` in one click.
- Setup form when credentials are absent; named error state on API failure.

## Installing

```bash
work42 plugin install /path/to/work42-plugins/jira
```

Or install from the git URL:

```bash
work42 plugin install https://github.com/work42-ai/work42-plugins/jira
```

The `jira` plugin is also bundled inside the Work42 app and auto-installed on
first launch — manual install is only needed for modified copies or development
builds.

## See also

- `skills/using-jira/SKILL.md` — full plugin skill (storage, credentials, intents)
- `widgets/jira/SKILL.md` — widget-level skill (storage keys, CLI commands)
- Work42 repo `docs/plugins.md` — plugin format reference and authoring guide
