# github-prs widget

Widget id: `github-prs`

Opens one GitHub pull-request browser tab per workspace repository. Its
GitHub-branded “Review GitHub PR” action resolves the currently viewed PR to
GitHub's stable `refs/pull/<number>/head` ref and fires `session.open` (typeId `codeReview`) with a repository branch
map, a "Code Review: <PR title>" session name, and initial `github/prs`
session metadata, opening that Code Review session in one click.

Storage namespace: `github` (reads `github/prs` for real-time status if
available).

## Status

Source: `../../extension/Sources/GitHubPRsWidget.swift` (on the extension
runtime since WOR-924; first implemented in subtask
`feat/plugings-implementation.10`). This directory holds the widget's
`widget.yaml`, `SKILL.md` and this README.
