#!/usr/bin/env bash
# Checks that the repo is ready to release <version> (no leading v).
# Run locally before tagging; the release workflow runs it too.
#   bash .github/scripts/check-release.sh 1.3.0
set -euo pipefail

VER="${1:?usage: check-release.sh <version>}"
VER="${VER#v}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

errors=0
fail() { echo "FAIL: $*"; errors=$((errors + 1)); }
ok() { echo "ok:   $*"; }

# 1. Same version in all three orchestrators
py_ver=$(sed -n 's/^__version__ = "\(.*\)"$/\1/p' postgresql/debee.py)
sh_ver=$(sed -n 's/^DEBEE_VERSION="\(.*\)"$/\1/p' postgresql/debee.sh)
ps_ver=$(sed -n 's/^\$DebeeVersion = "\(.*\)"\r\{0,1\}$/\1/p' postgresql/debee.ps1)
for pair in "debee.py:$py_ver" "debee.sh:$sh_ver" "debee.ps1:$ps_ver"; do
	if [ "${pair#*:}" = "$VER" ]; then ok "${pair%%:*} version $VER"; else fail "${pair%%:*} version is '${pair#*:}', expected $VER"; fi
done

# 2. CHANGELOG section
if grep -q "^## \[$VER\] - [0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}" postgresql/CHANGELOG.md; then
	ok "CHANGELOG section [$VER]"
else
	fail "postgresql/CHANGELOG.md has no '## [$VER] - YYYY-MM-DD' section"
fi

# 3. Release notes: required for minor / major / rc; optional for a patch
NOTES="release-notes/$VER.md"
patch="${VER#*.*.}"; patch="${patch%%-*}"
if [ -f "$NOTES" ]; then
	head -1 "$NOTES" | grep -q "^# Debee $VER — Release Notes$" && ok "notes title" || fail "$NOTES: first line must be '# Debee $VER — Release Notes'"
	grep -q '^\*\*Released:\*\* [0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\} · \*\*\(Stable\|Pre-release\)\*\*' "$NOTES" && ok "notes status line" || fail "$NOTES: missing '**Released:** YYYY-MM-DD · **Stable**' line"
	for section in "## Contents" "## Requirements" "## Upgrade checklist"; do
		grep -q "^$section$" "$NOTES" && ok "notes '$section'" || fail "$NOTES: missing '$section'"
	done
	if grep -q '{{' "$NOTES"; then
		fail "$NOTES: template placeholders left: $(grep -n '{{' "$NOTES" | head -3 | tr '\n' ' ')"
	else
		ok "no template placeholders"
	fi
elif [ "$patch" != "0" ] && [[ "$VER" != *-* ]]; then
	echo "note: no $NOTES (optional for a patch); the release body will be the CHANGELOG section"
else
	fail "$NOTES is required for a minor, major or pre-release (template: .github/release-notes-template.md)"
fi

# 4. The scripts start
python3 postgresql/debee.py --version > /dev/null && ok "debee.py --version" || fail "debee.py --version"
bash postgresql/debee.sh --version > /dev/null && ok "debee.sh --version" || fail "debee.sh --version"

if [ "$errors" -gt 0 ]; then
	echo "$errors problem(s); not ready to release $VER"
	exit 1
fi
echo "ready to release $VER"
