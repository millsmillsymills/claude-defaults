#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.." || exit 1
source tests/managed-hooks.sh

# 1. settings.json is valid JSON
python3 -m json.tool <settings.json >/dev/null 2>&1 || {
  echo "FAIL: settings.json not valid JSON" >&2
  exit 1
}

check_managed_hooks template settings.json

# 2. Every hook script referenced in settings.json exists in hooks/
# shellcheck disable=SC2016  # $HOME is a literal in the JSON command strings, not expanded here
referenced=$(jq -r '.. | objects | .command? // empty' settings.json |
  grep -oE '\$HOME/\.claude/hooks/[a-zA-Z0-9_.-]+' |
  sed 's|\$HOME/\.claude/hooks/||' | sort -u)
fail=0
for f in $referenced; do
  if [ ! -f "hooks/$f" ]; then
    echo "FAIL: settings.json references hooks/$f but file is missing" >&2
    fail=$((fail + 1))
  fi
done

# 3. mcp-template.json is valid JSON
python3 -m json.tool <mcp-template.json >/dev/null 2>&1 || {
  echo "FAIL: mcp-template.json not valid JSON" >&2
  exit 1
}

# 4. permissions.deny blocks edits to every shell init file a login shell sources.
# Edit(path) covers all file-editing tools; a Write(path) rule is never matched and
# Claude Code warns about it at startup.
deny=$(jq -r '.permissions.deny[]' settings.json)
for f in .bashrc .bash_profile .bash_login .profile .zshrc .zprofile .zshenv; do
  entry="Edit(~/$f)"
  if ! grep -qxF "$entry" <<<"$deny"; then
    echo "FAIL: settings.json permissions.deny missing $entry" >&2
    fail=$((fail + 1))
  fi
done

# 5. no Write(path) deny rules — they are inert and emit a startup warning
if grep -q '^Write(' <<<"$deny"; then
  echo "FAIL: settings.json permissions.deny has inert Write(path) rules; use Edit(path)" >&2
  grep '^Write(' <<<"$deny" >&2
  fail=$((fail + 1))
fi

[ "$fail" = "0" ] || exit 1
echo "test-settings-valid: PASS"
