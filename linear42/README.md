# linear42 — the Linear-native task lifecycle

A first-party replacement for [`task42`](../task42) where **Linear holds the plan**:

| Plan piece | Lives in Linear as |
|------------|--------------------|
| Spec | a **Document** attached to the issue |
| Testing plan | a second **Document**, "Testing plan" |
| Subtasks | **sub-issues** of the issue |
| QA report | a third **Document**, "QA Report", with the screenshots and recordings uploaded into it |
| PR | `Fixes <KEY>` in its body, so Linear's GitHub integration links it |

The workflow is task42's: **Planning → In-Progress → Testing → Human Review → Done**, with
the same gates. Gates read *session storage*, so a background sync agent mirrors the
Linear state they need (`plan/subtasks`, `plan/approved_at`) from Linear. Everything is
configured from one file; nothing about your team, workspace or state names is hardcoded.

Code review reuses the [`github`](../github) plugin's `widget:github` unchanged (the same way
`patrol42` does), so that plugin must be installed — it is by default.

## Runtime

The widgets and the sync agent run in the plugin's own extension process (`runtime: extension`, SDK 3.9.0). Work42
draws each widget's browser itself (`Work42HostBrowserWidget`): every widget instance has its own tabs, signed in with
the Browser widget's login. Notices and bars sit above the browser; the Attach form, "not found" and "No spec yet"
replace it. The extension is sandboxed: plugin.yaml grants it read access to `~/.config/linear42` (`file_access`) for
`config.json`, and it asks for **Run commands** for the `linear` CLI.

### Shell access (deliberate exception)

Work42 plugins should reach the Mac through typed services; linear42 keeps the `linear` CLI through `services.shell`
(`run-commands`) on purpose, until a typed tools API (or a remote Linear MCP the extension can call) replaces it. The
only commands, all built in `LinearCommand` (`Linear42Logic.swift`), all fail-soft:

| Command | Who runs it | Why |
|---------|-------------|-----|
| `linear api <issue query> --variables-json <json>` | sync agent, every poll, per attached issue | issue, state, team states, sub-issues, comments |
| `linear issue update <KEY> --state <name>` | sync agent | push the session's stage to the issue's Linear state |
| `linear issue comment add <KEY> --body <text>` | sync agent | the plan approval stamp and the revoke comment |
| `linear api 'query { issue { title branchName } }' --variables-json <json>` | My Linear Issues, Start Linear Session | session name and branch |

Session storage is agent-writable, so every value from it is checked before it reaches a command line (an issue key
must be `[A-Z][A-Z0-9]*-[0-9]+`, a document slug letters/digits/dashes, a spec URL an https linear.app page, the
approver one plain line) and everything is single-quoted. Events that only tell the session something go through the
typed `work42-session` `event_post` tool, not the shell. The agent skills keep using the `linear` CLI and
`publish-doc.py` from the agent's own Bash.

### Approve Plan out of process

SDK 3.9.0 carries Approve Plan's per-person parts across the extension boundary (`forAudience`, `perViewer`,
`onConfirmedTap` and the person who pressed), so it works as it did in process. The owner sees **Approve Plan** →
**Plan approved**, and a tap on **Plan approved** asks to revoke. A member with the reviewer role sees **Approve as
reviewer** → **Approved as reviewer** and can take it back the same way. Each approval is stored for the person who gave
it (`plan/approved`, `plan/reviewed`). Only the owner's approval writes `plan/approved_by` and `plan/approved_at`.
Agents and other members get no button.

## Setup

```bash
brew install schpet/tap/linear     # the Linear CLI the agent and sync use
linear auth login                  # paste a Linear personal API key (once)
mkdir -p ~/.config/linear42
cat > ~/.config/linear42/config.json <<'JSON'
{ "workspace": "<your linear.app workspace>", "default_team": "<TEAM KEY>" }
JSON
work42 plugin install /path/to/work42-plugins/linear42     # not needed if it ships with the app
```

Widgets use your normal linear.app browser login (sign in once in any Linear tab); the CLI
uses the API key. Missing pieces show as warning chips in the session header and notices in the
widgets: `linear42: not configured`, `linear CLI not installed`, `linear: sign in`,
`not found`, `no state "<name>"`.

### `~/.config/linear42/config.json`

Re-read on every poll and action — edits apply without a restart.

| Field | Required | Meaning |
|-------|----------|---------|
| `workspace` | yes | The linear.app URL key (`https://linear.app/<workspace>/…`) |
| `default_team` | yes | Team key for issues the Planner creates |
| `poll_seconds` | no | Sync interval; default 60, minimum 15 |
| `stage_states` | no | `{ "<TEAM>": { "<Stage>": "<exact state name>" } }` — pins a stage to a state; stages without an entry map by state *type*, so new columns never break anything |

Default stage → state mapping: Planning → first `unstarted` · In-Progress, Testing → first
`started` · Human Review → a `started` state named like "*review*" (else no move) · Done →
first `completed` ("first" = lowest position).

## Using it

Start a session three ways (like the Jira plugin): the **My Linear Issues** widget's *Start
Linear Session*, **New Linear Task** with an issue key or URL, or **New Linear Task** blank —
the Planner then creates the issue in `default_team`.

A new Linear task opens with five tabs: **Chat** (chat 1/3 and **Issue Details** 2/3, the issue page with
sub-issues and comments), **Plan** (**Spec Document** 2/3, with **Approve Plan**, and **Testing Plan Document**
1/3), **Code**, **Debug**, and **Review** (the **GitHub** PR 2/3 and **QA Report Document** 1/3). Approval works from either side: click **Approve Plan**, or move an attached issue to
a started state in Linear while the session is still in Planning (only a move *into* started
counts, so attaching an issue that's already in progress never approves anything).

## Product Shape sessions

A second session type, **Product Shape** (`linear-product`, intent **New Product Shape**), is for the work *before* a
task: turning an idea, bug or request into a product shape on a Linear issue plus Figma frames, from the product
perspective only (no files, APIs or implementation). Its workflow is **Discover → Shape → Design → Ready**
(`workflows/linear42-product.json`):

| Stage | Output | Gate to enter |
|-------|--------|---------------|
| Discover | A confirmed problem statement | none |
| Shape | Interactive Chat artifacts and the agreed Product Shape document | `shape/discovery_done` |
| Design | Figma frames based on the approved artifact direction, validated against product scenarios | `shape/doc`, `shape/artifact`, `shape/ideation_approved_at` |
| Ready | Handoff to engineering | `figma/links` and `shape/approved_at` |

`shape/approved_at` is written **by the user only** (`storage_set` (key `shape/approved_at`)); the
agent asks for approval and the workflow doesn't allow it to write the key. Tabs: **Chat** (chat and **Artifacts**, split 40/60), **Design** (Figma),
and **Issue Details** (Linear issue). Ideate and validate UI proposals in artifacts
first; start Figma only after explicit approval of the current artifact direction.
Revising that direction clears its prior approval. The product brief stays linked
on the Linear issue rather than occupying a separate specification widget.

There is one skill per issue type, chosen from the issue's labels or by asking: `linear42-product-feature`,
`linear42-product-bug`, `linear42-product-other`, plus `linear42-product-figma` for Design and `linear42-product` for the
shared rules. The public skills they use **ship with the plugins**, unmodified, so nothing is installed at run time:
`create-prd`, `user-stories`, `job-stories`, `pre-mortem`, `test-scenarios`, `prioritization-frameworks` and
`brainstorm-ideas-new` from `phuryn/pm-skills`, and `jobs-to-be-done` from `wondelai/skills` (all in `linear42/skills/`,
licenses in `THIRD_PARTY_NOTICES.md`), plus the Figma skills `figma-use`, `figma-generate-design` and
`figma-create-new-file`, which belong to the `figma` plugin and are loaded through its
`widget-figma` skill. Every session with the active Figma widget gets that skill;
only the Linear/PM skills are listed in this type's `session_skills`. The Design
stage needs the user's own Figma connector (see `widget-figma`).

The sync agent only *displays* the issue in these sessions (header chips, no sub-issue mirror, no approval read-back), and
the product stages don't move the issue's Linear state unless `stage_states` pins them. `publish-doc.py --kind shape`
publishes the document and is allowed only in Shape or Design.

## Several issues in one session

A session can have more than one Linear issue. Issue Details shows **one tab per attached issue**, the
header shows **one pill per issue** (key on Linear purple, then its status in its own colour), and
storage is scoped per issue: `linear/issue_keys` lists the attached keys and each issue keeps
`linear/issues/<KEY>/{issue,spec_doc,testing_doc,last_state_type,pushed_stage}`. A single-issue session
from an earlier version is migrated on its first poll (flat `linear/issue`, `linear/spec_doc`… move under
the issue's key, then the old keys are removed). The agent decides how to plan across the issues: one shared
plan or one plan per issue.

- **Attach.** A link to an issue that isn't attached (a sub-issue, say) opens in a temporary tab with an
  "Attach WOR-9 to this session?" bar: **Attach** adds it, **Not now** leaves it as a temporary tab.
- **Detach.** Closing an attached issue's tab asks first; **Detach** removes it and its sub-issues leave the
  subtask list. Nothing changes in Linear. The last attached issue can't be detached.
- **Spec Document / Testing Plan Document** show one tab per document (`📐 WOR-6 Spec`, `🧪 WOR-6 Testing
  Plan`). **Approve Plan** approves the whole session plan.
- The sync (below) covers every attached issue: sub-issues of all of them are mirrored into `plan/subtasks`,
  any of them moving to a started state approves the plan, a stage change moves all of them.

## Links between widgets

Every link clicked in a browser widget goes to **Open Link**, which picks the best *available* widget for
the URL (open or not): a regex or scheme match beats the Browser, which opens anything. Each Linear widget owns
the URLs of its kind: `/issue/<KEY>` is **Issue Details**, a document titled `… Spec` is **Spec Document**,
`… Testing Plan` is **Testing Plan Document** (patterns in `Linear42Links.swift`; a document of an issue that
isn't attached opens in a temporary tab). The owning widget is brought forward with the focus ring and shows
the page, so the page you clicked in doesn't navigate. This also works for Linear's own in-page navigation,
because the click is caught inside the page. Option-click navigates in place.

| You click in | Nobody owns it | One owner | Two or more |
| -- | -- | -- | -- |
| the built-in Browser | stays in the Browser | picker: the owner or *Keep in Browser* | picker: the owners or *Keep in Browser* |
| a specific widget | the Browser opens it | the owner opens it (no picker) | picker: the owners |

## Specs, artifacts and `publish-doc.py`

The Planner writes the spec and testing plan as Linear Documents. Linear renders neither raw HTML
nor iframes, so an artifact (`[[artifact:<id>]]` in the markdown) can't appear in a document as
such. `skills/linear42-general/publish-doc.py` publishes the markdown and replaces each token with a
screenshot of the artifact (`artifact_snapshot`, uploaded through Linear's file upload) under
a link titled with the artifact's name, `work42://session/<session id>/artifact/<artifact id>`, which
reopens the live artifact in the app (also from outside it: Safari, the Linear desktop app). Linear
keeps the title link but not a link wrapped around the image. Local images and videos in the markdown
are uploaded too (that is how the `QA Report` document carries its proof). Unchanged
artifacts aren't uploaded again, and a failed snapshot or upload leaves the document untouched.
The Work42 app must be running (it hosts the artifact server). The uploaded images need a Linear login to view (an
anonymous request for one returns 401).

## How the sync works (the `linear-issue` widget's background agent)

The agent drives the session only in `linear-task` sessions. The host starts a widget's background agent in
every session where the widget is *available*, not only where it is placed, so on its first cycle the agent
reads its session's type (`session_show`). In a `linear-task` session it does everything below. In any
other known type (a task42 or chat session where you added the widget and bound an issue) it only **shows**
the labels (issue key, status, sub-issue count) and keeps `linear/issues/<KEY>/issue` current: it never mirrors
sub-issues into `plan/subtasks`, never approves or moves anything, and never posts comments. With no attached issue, or when
the type can't be read (Home has no session), it stays idle.

Every poll, one `linear api` GraphQL call **per attached issue** feeds: issue resolution; the `plan/subtasks` mirror (the
sub-issues of all attached issues, each once, in attach order; left untouched when any issue failed to load)
(a sub-issue is `done` only in a `completed` state — canceled doesn't count); approval
read-back (any attached issue); the stage → Linear state push; and a retry of the approval stamp (a comment
linking the spec, plus the In-Progress state). It also **relays Linear comments to the agent**:
a new comment or reply on the issue, on any of its sub-issues, or inline on the spec / testing
documents arrives in the session's chat as a system event ("<name> left you a comment on Linear
<url>", the quoted passage for inline comments, then the comment), through
`event_post` so a retry never double-posts. The first poll after binding
only records existing comments, and every comment Work42 itself posts ends with
`_Posted from Work42_` so it is never relayed back. Config problems, a missing mapped state, a
missing or signed-out `linear` CLI, and an approval made in Linear are delivered the same way. It is the **only writer to Linear**, which keeps
the Approve button and the agent from racing. The first poll of a bound session in Planning
records the stage without pushing, so an in-progress issue is never demoted.

## Bundle layout

```
linear42/
  plugin.yaml                      runtime: extension, SDK 3.9.0, file_access ~/.config/linear42 (read), run-commands
  workflows/linear42.json          task42's stages/transitions/gates + per-stage rules for the linear CLI
  session-types/linear-task.json   five tabs with split fractions: Chat = chat + linear-issue, Plan = linear-spec + linear-testing, Review = github + linear-qa
  intents/new-linear-task.json     "New Linear Task" (optional `issue` arg -> linear/issue_ref, which seeds the first issue)
  extension/Sources/               one extension module for the five widgets
    Extension.swift                  the extension's @main: one ExtensionWidgetFactory per widget, no session hooks
    LinearIssueWidget.swift          issue page, Attach form, notices
    LinearSyncAgent.swift            the Issue widget's background sync agent + header chips
    LinearSpecWidget.swift           spec document + Approve Plan (owner approve/revoke, reviewer sign-off)
    LinearTestingWidget.swift        testing-plan document
    LinearQAWidget.swift             QA report document (from `qa/docs`)
    LinearMyIssuesWidget.swift       assigned issues + Start Linear Session
    Linear42{Config,Logic,Links,Brand}.swift, LinearBrandMark.swift, LinearDocRef.swift   shared (the first four Foundation only)
  widgets/<id>/                    widget.yaml (no MCPs, the linear42-general skill) and the widget's SKILL.md
  skills/
    linear42-{general,lead,planner,worker,qa,qa-author}/
  Tests/LogicTests/                standalone tests for the pure logic (run.sh)
```

## Stage rules

Block rules always refuse; allow rules auto-approve; anything else runs or asks you depending on
the session's permission mode. linear42 keeps all of task42's rules and adds allows for the
`linear` verbs each stage needs, plus a block on `linear document create/update` outside
Planning (the spec and testing plan are authored in Planning, like task42's `plan/spec` guard).

## Tests

```bash
linear42/Tests/LogicTests/run.sh   # stage mapping, approval rule, payload parsing, config, key parsing
WORK42_SDK_PATH=<work42-sdk checkout> swift test --filter LinearTests   # widgets, Approve Plan, commands, manifest (from the repo root)
work42 plugin test linear42        # manifest/bundle validation + build against the SDK
```

## Replacing task42

linear42 uses its own slugs (`linear-task`, `linear42`, `linear-*` widgets), so it installs
alongside task42. To switch a machine over, install linear42, then `work42 plugin remove
task42` once no task42 session is in flight (removal preserves storage).
