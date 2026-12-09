#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.." || exit 1

HOME=$(mktemp -d -t claude-metadata-test.XXXXXX)
export HOME
trap 'rm -rf "$HOME"' EXIT
unset CLAUDE_DEFAULTS_TOOL_LOG CLAUDE_DEFAULTS_METADATA_RETAIN_DAYS
mkdir -p "$HOME/.claude/hooks" "$HOME/.claude/logs"
ln -s "$PWD/hooks/run-hook.sh" "$HOME/.claude/hooks/run-hook.sh"
ln -s "$PWD/hooks/log-tool-metadata.py" "$HOME/.claude/hooks/log-tool-metadata.py"

legacy="$HOME/.claude/logs/tool-calls-2000-01-01.jsonl"
echo 'synthetic legacy record' >"$legacy"
touch -t 200001010000 "$legacy"
payload='{"hook_event_name":"PostToolUse","tool_name":"mcp__private_HOST__method","cwd":"/private/SYNTHETIC_CWD","session_id":"SYNTHETIC_SESSION","tool_input":{"arg":"SYNTHETIC_INPUT"},"tool_response":{"out":"SYNTHETIC_OUTPUT"}}'
hook=$(jq -r '.hooks.PostToolUse[]?.hooks[]?.command | select(contains("log-tool-metadata.py"))' settings.json)
test -n "$hook"
jq -e '.cleanupPeriodDays==30' settings.json >/dev/null
printf '%s' "$payload" | bash -c "$hook"
test ! -e "$HOME/.claude/tool-metadata"
grep -qx 'synthetic legacy record' "$legacy"

export CLAUDE_DEFAULTS_TOOL_LOG=metadata
printf '%s' "$payload" | bash -c "$hook"
metadata="$HOME/.claude/tool-metadata"
log="$metadata/tool-metadata-$(date -u +%F).jsonl"
jq -e '. == {"schema_version":1,"event":"tool_completed","tool_class":"mcp"}' "$log" >/dev/null
test "$(wc -l <"$log" | tr -d ' ')" = 1
printf '%s' '{"hook_event_name":"PostToolUse","tool_name":"SYNTHETIC_PRIVATE_NAME"}' | bash -c "$hook"
test "$(tail -1 "$log" | jq -r '.tool_class')" = other
printf '%s' '{"hook_event_name":"PreToolUse","tool_name":"Bash"}' | bash -c "$hook"
printf '%s' '{"synthetic malformed' | bash -c "$hook"
test "$(wc -l <"$log" | tr -d ' ')" = 2

old="$metadata/tool-metadata-2000-01-01.jsonl"
(
  umask 077
  echo 'synthetic old metadata' >"$old"
)
ln -s "$legacy" "$metadata/tool-metadata-2000-01-02.jsonl"
CLAUDE_DEFAULTS_METADATA_RETAIN_DAYS=nope bash -c "$hook" <<<"$payload"
test -f "$old"
bash -c "$hook" <<<"$payload"
test ! -e "$old"
test -L "$metadata/tool-metadata-2000-01-02.jsonl"
grep -qx 'synthetic legacy record' "$legacy"

# Entries 31 UTC days old are kept on deliberate longer retention only.
older_day=$(python3 -c 'from datetime import date, datetime, timedelta, timezone; print(datetime.now(timezone.utc).date() - timedelta(days=31))')
older="$metadata/tool-metadata-$older_day.jsonl"
(
  umask 077
  echo old >"$older"
)
CLAUDE_DEFAULTS_METADATA_RETAIN_DAYS=365 bash -c "$hook" <<<"$payload"
test -f "$older"
bash -c "$hook" <<<"$payload"
test ! -e "$older"

# Destination symlink must not become a proxy for appending to a legacy file.
mv "$log" "$metadata/saved-test-log"
ln -s "$legacy" "$log"
bash -c "$hook" <<<"$payload"
grep -qx 'synthetic legacy record' "$legacy"
test "$(wc -l <"$legacy" | tr -d ' ')" = 1
echo "test-metadata-logging: PASS"
