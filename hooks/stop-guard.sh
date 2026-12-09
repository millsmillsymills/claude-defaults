#!/usr/bin/env bash
# Stop hook (command type): ends the turn, overriding blocks from the other Stop
# hooks, when (a) they have already re-prompted MAX_REPROMPTS times in a row, or
# (b) a background subagent or workflow is still running, since its completion
# notification wakes Claude and the checks run again at the next stop.
# Output is {"continue": false}, which Claude Code applies even when a sibling
# hook blocks. Exit 0 always. See docs/HOOKS.md.
set -uo pipefail

MAX_REPROMPTS=4

input=$(cat)
sid=$(printf '%s' "$input" | jq -r '.session_id // ""' 2>/dev/null || echo "")
active=$(printf '%s' "$input" | jq -r '.stop_hook_active // false' 2>/dev/null || echo "false")
# Terminal status names are not enumerated in the hook docs; treat anything not
# known-finished as still running.
waiting=$(printf '%s' "$input" | jq -r '
    [ (.background_tasks // [])[]
      | select(.type == "subagent" or .type == "workflow")
      | select((.status // "") | IN("completed", "failed", "killed", "stopped", "cancelled") | not)
    ] | length' 2>/dev/null || echo 0)
[ -n "$sid" ] || sid="unknown"
# session_id is untrusted input; sanitize before it reaches a filesystem path
# (mirrors _sanitize in hooks/lib/log_tool_call.py).
sid="${sid//[^A-Za-z0-9_-]/_}"

state_dir="${HOME}/.claude/state"
mkdir -p "$state_dir" 2>/dev/null || true
# Backstop sweep for sessions that died without SessionEnd.
find "$state_dir" -name 'stop-reprompts-*' -type f -mtime +7 -delete 2>/dev/null || true
counter="${state_dir}/stop-reprompts-${sid}"

stop_turn() {
  jq -cn --arg r "$1" '{continue: false, stopReason: $r}'
  exit 0
}

if [ "$active" != "true" ]; then
  count=0
else
  count=$(cat "$counter" 2>/dev/null || echo 0)
  case "$count" in '' | *[!0-9]*) count=0 ;; esac
  count=$((count + 1))
fi
printf '%s\n' "$count" >"$counter" 2>/dev/null || true

if [ "${waiting:-0}" -gt 0 ] 2>/dev/null; then
  stop_turn "Stop checks deferred: waiting on a background agent."
fi
if [ "$count" -ge "$MAX_REPROMPTS" ]; then
  stop_turn "Stop hooks re-prompted ${MAX_REPROMPTS} times; ending the turn."
fi
exit 0
