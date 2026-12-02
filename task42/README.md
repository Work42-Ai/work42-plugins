# task42 — the Task session, as a plugin

The built-in `task` session type — its 5-stage lifecycle (Planning ->
In-Progress -> Testing -> Human Review -> Done), its Spec/Subtasks/QA/
Testing-Plan widgets and its "New Task" creation — extracted into a
first-party bundle: a declarative workflow and a declarative session type +
create-intent. Agents work a task with the Work42 tools (`storage_*`,
`transition`, `workflow_status`, `artifact_*`, `device_*`); the
Planner/Worker/QA skills of the first version are gone.

This is a like-for-like extraction, not a redesign — installing this
plugin must leave every existing task session's behavior, gates, and
widgets unchanged.

## Runtime (1.1.x)

The four widgets run in the plugin's own extension process (`runtime:
extension`, SDK 3.9.0), with the same code as in process:

- **Spec and Testing Plan** keep `Work42MarkdownDocument(commentKey:
  "plan/spec" | "plan/testing")`. Highlight-to-comment, the comment strip,
  dictation and shared highlights (the widgets are `.shared`) cross the
  extension boundary in the SDK; the plugin has no code for them.
- **Approve Plan** keeps its audience (owners and the `reviewer` role),
  per-viewer title/enabled/confirmed state and revoke (`onConfirmedTap`).
  Work42 runs each press as the person who pressed (`services.actor`), so a
  reviewer's sign-off is stored under their id, not the Mac owner's.
- **Artifact embeds** in the Spec read `~/.work42/artifacts` from the real home
  (declared under `file_access`, read-write for the session registration).
- **No commands and no hook.** 1.0.x's `onCreate` hook only seeded the linked
  To-Do with `todo42 todos add`; the To-Dos feature is being removed, so the
  hook is gone and the plugin declares no `run-commands`.
- The Subtasks header chip is a background agent in the extension, as before.
- **QA** renders `qa/report` with `Work42MarkdownText(commentKey: "qa/report")`,
  so its comments are anchored to the report's lines (1.1.1). Subtask
  descriptions are `Work42MarkdownText` with no key: a selection there is a
  comment on the Subtasks widget, with the excerpt quoted.

Built and tested against the SDK by the repository's `Package.swift`
(`Task42`, `Task42Tests`):

```bash
WORK42_SDK_PATH=/path/to/work42-sdk swift test --filter Task42Tests
```

## Bundle layout

```
task42/
  plugin.yaml                        plugin metadata (name, version, sdk_version 3.9.0,
                                      runtime: extension, file_access ~/.work42/artifacts)
  workflows/
    task42.json                      the 5-stage workflow: stages, transitions,
                                      gates, capability stage_rules, model pins
  session-types/
    task.json                        the `task` session_types row: workflow,
                                      layout_json, session_skills, args, create_intent
  intents/
    new-task.json                    the "New Task" create-intent
  widgets/                           one folder per widget: widget.yaml + SKILL.md
    spec/                            plan/spec — Approve Plan action, comments, artifacts
    subtasks/                        plan/subtasks — toggle/expand/delete rows
    qa/                               qa/report — read-only themed markdown
    testing-plan/                    plan/testing — read-only themed markdown
  extension/Sources/                 the four widgets (one module) and Extension.swift,
                                      the extension's @main (no session hooks; plan/kind
                                      seeds declaratively via session-types/task.json's
                                      declared `args`)
```

See the parent [work42-plugins README](../README.md) for the general
plugin-authoring reference (manifest fields, install/list/remove, the
declarative session-type/workflow/intent schema, slug collisions).
