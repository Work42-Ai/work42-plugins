#!/bin/sh
# Compiles the Foundation-only linear42 extension sources with the logic tests and runs them (no SDK needed).
set -e
here="$(cd "$(dirname "$0")" && pwd)"
sources="$here/../../extension/Sources"
# The user-facing widget names (the + Widget menu, the tabs, the "Open in ..." link picker). The browser
# surface's chrome label must match the widget's own title.
check_title() {
  file="$sources/$1.swift"
  if ! grep -q "^    let title = \"$2\"\$" "$file"; then echo "TITLE: $1 should have title \"$2\""; exit 1; fi
  if [ "$3" = "surface" ] && ! grep -q "title: \"$2\"," "$file"; then echo "TITLE: $1 browser surface label should also be \"$2\""; exit 1; fi
}
check_title LinearIssueWidget "Issue Details" surface
check_title LinearSpecWidget "Spec Document" surface
check_title LinearTestingWidget "Testing Plan Document" surface
check_title LinearQAWidget "QA Report Document" surface
check_title LinearMyIssuesWidget "My Linear Issues"
echo "widget titles: Issue Details / Spec Document / Testing Plan Document / QA Report Document / My Linear Issues"
out="$(mktemp -d)/linear42-logic-tests"
swiftc -o "$out" "$here/main.swift" "$sources/Linear42Config.swift" "$sources/Linear42Logic.swift" "$sources/Linear42Brand.swift" "$sources/Linear42Links.swift" 2>&1 | grep -v '^$' || true
"$out"
