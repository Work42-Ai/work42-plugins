# work42-plugins

Installable [Work42](https://github.com/work42-ai/work42) plugin bundles — the
first-party plugins (GitHub, Jira, Figma, Linear, ...) and any community plugins built
the same way. **Work42 ships with none of them and installs none automatically**: you
add the ones you want.

A Work42 plugin is a **source folder** (or git repo) containing a `plugin.yaml`
manifest plus any combination of widgets, skills, and tab templates. Install
the entire bundle in one command:

```bash
work42 plugin install /path/to/plugin-folder
# or from a git URL (--path picks the plugin folder inside the repository):
work42 plugin install https://github.com/work42-ai/work42-plugins --path github
```

You can also use **Settings → Plugins** in the app. A plugin that needs a tool says so in its skills' `## Prerequisites`; the agent follows them (or the plugin's `<name>-setup` skill) when something is missing.

### Plugins that live with their tool

`meet42` (meeting capture and transcription) is not in this repository: it is its own tool, with its own signed
releases and its Work42 plugin in the same repository,
[`Work42-Ai/meet42`](https://github.com/Work42-Ai/meet42):

```bash
work42 plugin install https://github.com/Work42-Ai/meet42 --path work42-plugin
```

### Install order

A plugin that builds on another declares it in `requires`, and install fails until the other
plugin is installed. Install the required ones first:

| Plugin | `requires` | Notes |
|--------|------------|-------|
| `github` | – | needs the `gh` CLI signed in (`brew install gh`, `gh auth login`) |
| `jira`, `figma` | – | |
| `task42` | `github` | task lifecycle session type |
| `linear42` | `github`, `figma` | needs the `linear` CLI (`brew install schpet/tap/linear`, `linear auth login`) and `~/.config/linear42/config.json` |
| `patrol42` | `github` | code-review session type |
| `firebase` | – | the Projects window needs the `firebase` CLI signed in (`npm install -g firebase-tools`, `firebase login`) |

## Plugin bundle format

A valid plugin folder has the following layout (all subdirectories are
optional and discovered by convention — no per-item lists in the manifest):

```
<plugin-name>/
  plugin.yaml              required: name, version, description, author, sdk_version
                           optional: requires (plugins this one depends on)
  widgets/
    <slug>/
      Sources/
        Widget.swift       Work42Widget implementation + @_cdecl entry points
      SKILL.md             agent-facing widget skill (storage keys, CLI verbs)
      # widget.yaml and .dylib are generated at install time — do not commit them
  session-types/
    <id>.json              a session type; its "widgets" list is the widgets its sessions have
  skills/
    <name>/
      SKILL.md             plugin-level skill (how to use the plugin's widgets together).
                           A skill for something that needs an external tool or config starts
                           with a "## Prerequisites" section: exact commands to check and install it.
  tab-templates/
    <name>.json            UserTabTemplate JSON (must have a stable hardcoded UUID id)
```

### plugin.yaml fields

| Field | Required | Description |
|-------|----------|-------------|
| `name` | yes | Slug (alphanumeric + hyphens). Must be unique across installed plugins. |
| `version` | yes | The plugin's own version (e.g. `1` or `1.0.0`). |
| `description` | yes | Human-readable description of the plugin. |
| `author` | yes | Author name or organization. |
| `sdk_version` | yes | The SDK release the plugin's native code is built with, e.g. `3.0.0`. Work42 runs it when it hosts the same major version at that release or newer. `work42 plugin build` stamps it; a plugin with no native code runs whatever it says. There is no ABI field. |
| `requires` | no | Names of plugins this one depends on, e.g. `requires: [github]`. Install fails until they are installed; `work42 plugin remove` refuses to remove one that is still required. |

Example `plugin.yaml`:
```yaml
name: github
version: 1
description: GitHub PR browser and open-PRs list widgets for Work42.
author: work42
sdk_version: 3.0.0
requires: []
```

### Tab template JSON shape

Tab templates must be valid `UserTabTemplate` JSON matching the Codable shape
used by `Work42TabTemplateStore`:

```json
{
  "id":             "<stable-UUID>",
  "name":           "My Template",
  "openItems":      ["widget:slug-a", "widget:slug-b"],
  "pinnedItems":    [],
  "isPlanView":     false,
  "openFileWidgets": [],
  "browserTabs":    []
}
```

`id` must be a fixed, hardcoded UUID (never randomly generated at install time)
so reinstalling the plugin is idempotent and does not create duplicate templates
in the ⌘⇧T picker.

`openItems` and `pinnedItems` use the `widget:<slug>` kindId format — the same
strings used in session tab state.

## What's here

```
work42-plugins/
  github/              GitHub plugin bundle
    plugin.yaml            runtime: extension, SDK 3.9.0 (needs run-commands for gh and git)
    extension/Sources/     the two widgets (Work42HostBrowserWidget), the link support and the extension's @main
    widgets/
      github/          GitHub PR browser widget (widget.yaml + SKILL.md)
      github-prs/      Home-surface browser widget: one tab per workspace repo's /pulls page
    skills/
      using-github/    Plugin-level skill: using both GitHub widgets together
    tab-templates/
      github-review.json   "GitHub Review" template (UUID 1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d)
  jira/                Jira plugin bundle
    plugin.yaml            runtime: extension, SDK 3.8.0 (needs run-commands for the optional acli)
    extension/Sources/     the two widgets (Work42HostBrowserWidget) and the extension's @main
    widgets/
      jira/            Jira issue browser widget (widget.yaml + SKILL.md)
      jira-my-issues/  Home-surface board browser widget: pinned Jira board URL, no API token
    skills/
      using-jira/      Plugin-level skill: using both Jira widgets together
    tab-templates/
      jira-work.json       "Jira Work" template (UUID 2b3c4d5e-6f7a-4b8c-9d0e-1f2a3b4c5d6e)
  task42/              Task session plugin bundle (runtime: extension, SDK 3.9.0; no commands)
    plugin.yaml            file_access ~/.work42/artifacts (Spec artifact embeds)
    workflows/task42.json      session-types/task.json      intents/new-task.json
    extension/Sources/     the Spec, Subtasks, QA and Testing Plan widgets and the extension's @main
    widgets/{spec,subtasks,qa,testing-plan}/   widget.yaml + SKILL.md
  linear42/            Linear-native task lifecycle (replaces task42): spec/testing plan as
                       Linear documents, subtasks as sub-issues, QA as comments; reuses the
                       github plugin's widget:github for code review; also the Product Shape session
                       type (product-only shaping + Figma). See linear42/README.md
    plugin.yaml
    workflows/linear42.json      session-types/linear-task.json      intents/new-linear-task.json
    workflows/linear42-product.json  session-types/linear-product.json  intents/new-linear-product.json
    widgets/{linear-issue,linear-spec,linear-testing,linear-my-issues}/
    skills/linear42-{general,lead,planner,worker,qa,qa-author}/
    skills/linear42-product{,-feature,-bug,-other,-figma}/
  patrol42/            Code Review plugin bundle
    plugin.yaml
    session-types/
      code-review.json     codeReview type -> code-review workflow; reuses the
                            github plugin's widget:github as its review surface
    workflows/
      code-review.json     Intake -> AI Review -> Human Review -> Done
    intents/
      review-pr.json        "Review this PR" create-intent (pr_url)
    skills/
      patrol42-reviewer/   Session skill: the AI Review explainer-artifact pass
    extension/Sources/     runtime: extension (needs run-commands for git)
      Extension.swift      the extension's @main: no widgets, the session hooks
      Patrol42Hooks.swift  onCreate hook: resolve the PR, fetch + checkout,
                            seed github/prs
```

patrol42's hook is also built and tested by this repository's `Package.swift`
against the public SDK (the sibling `work42-sdk` checkout, or `WORK42_SDK_PATH`):

```bash
WORK42_SDK_PATH=/path/to/work42-sdk swift test --filter Patrol42HooksTests
```

jira's widgets are built and tested the same way (`JiraWidgets`, `JiraWidgetsTests`):

```bash
WORK42_SDK_PATH=/path/to/work42-sdk swift test --filter JiraWidgetsTests
```

So are github's (`GitHub`, `GitHubTests`; SDK 3.9.0: the PR browser's comment label and same-PR links in the
extension, so they need an SDK checkout at 3.9.0 or later). Its link support (`GitHubLinkSupport.swift`) is compiled
once, in `PluginLinkSupport`, so `PluginLinkSupportTests` also run without an SDK checkout:

```bash
WORK42_SDK_PATH=/path/to/work42-sdk swift test --filter GitHubTests
```

firebase's four widgets (`firebase/extension/Sources`, runtime extension, SDK 3.9.0: same-page Console links in the
extension) are built and tested the same way (`Firebase`, `FirebaseTests`); they need an SDK checkout at 3.9.0 or later:

```bash
WORK42_SDK_PATH=/path/to/work42-sdk swift test --filter FirebaseTests
```

task42's four widgets (`task42/extension/Sources`, runtime extension, SDK 3.9.0: comments and per-person Approve Plan in
the extension) are built and tested the same way (`Task42`, `Task42Tests`); they need an SDK checkout at 3.9.0 or later:

```bash
WORK42_SDK_PATH=/path/to/work42-sdk swift test --filter Task42Tests
```

## Installing a plugin

### From a local path

```bash
work42 plugin install /path/to/work42-plugins/github
work42 plugin install /path/to/work42-plugins/jira
work42 plugin install /path/to/work42-plugins/linear42
```

### From a git URL

```bash
work42 plugin install https://github.com/work42-ai/work42-plugins --path github
```

The installer:
1. Copies (or clones) the plugin folder into `~/.work42/plugins/<name>/`.
2. Materializes each widget into `~/.work42/widgets/<slug>/` (copy prebuilt dylib
   if present and ABI-matching, otherwise `work42 widget build <slug>`).
3. Writes `plugin.lock.json` recording the resolved slugs.
4. Tab templates are registered on the next app launch (or immediately if the
   app is running and watching `~/.work42/plugins/`).

Sessions pick up the plugin's widgets and skills **automatically** — each
session self-composes from `~/.work42/plugins/<name>/` and
`~/.work42/widgets/<slug>/`. There is no symlink into `~/.claude/skills/`; that
legacy global-install model was retired (`LegacyGlobalCleanup`).

### Managing plugins

```bash
# List installed plugins
work42 plugin list

# List with JSON output (name, version, widgets, skills, tab templates)
work42 plugin list --json

# Remove a plugin (preserves storage data)
work42 plugin remove github
```

## Bundled plugins (auto-install on launch)

The `jira` and `github` plugins ship pre-compiled inside the Work42 app bundle.
On first launch, `PrebuiltPluginMaterializer` runs `work42 plugin install` for
each bundled plugin (copy-only — no compile) and records a per-plugin opt-out
flag if you want to skip one.

If `~/.work42/widgets/github/` or `~/.work42/widgets/jira/` already exist from
a previous install, the materializer adopts them in-place (records them in the
plugin lock) rather than creating a namespaced duplicate.

## Slug collision and auto-namespacing

If a plugin widget's slug is already claimed by another plugin, the installer
auto-namespaces the new widget to `<plugin>-<widget>` (suffixing `-2`, `-3`
until free), rewrites the widget's `id` string and every `widget:<originalSlug>`
reference in the plugin's bundled tab templates, and builds — without failing
the install. See `docs/plugins.md` in the main Work42 repo for details.

## Building a new plugin

1. Start with `work42 widget new <slug>` for each widget in the main Work42
   app to get the scaffolded `Sources/Widget.swift` + `SKILL.md` shape.
2. Develop against `Work42PluginKit`.
3. Organize into a plugin folder with `plugin.yaml` + `widgets/` + `skills/`
   + `tab-templates/`.
4. Test locally: `work42 plugin install /path/to/your-plugin`.

See the main [work42](https://github.com/work42-ai/work42) repo's
`docs/plugins.md` for the full authoring reference (SDK, bundle format,
auto-namespacing contract, tab-template authoring).

## Contributing

PRs welcome. A new plugin is a new top-level folder with `plugin.yaml` and the
standard bundle layout above. Follow the existing `github/` and `jira/` bundles
as examples.

## License

MIT — see [LICENSE](LICENSE).

## SDK 4.0.0 migration

The plugin manifests now target SDK 4.0.0. Rebuild each native extension with
SDK 4.0.0 before packaging it; a 4.x host rejects binaries built with SDK 3.x.
None of the plugins in this repository declares pill sizes. Meet42 and mail42
are maintained in their separate repositories and need matching releases before
the app’s built-in plugin pins can be updated.
