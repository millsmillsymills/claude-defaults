#!/usr/bin/env bash
# Stop hook (command type): ends the turn, overriding blocks from the other Stop
# hooks, when (a) they have already re-prompted MAX_REPROMPTS times in a row, or
# (b) a background subagent or workflow is still running, since its completion
# notification wakes Claude and the checks run again at the next stop.
# Output is {"continue": false}, which Claude Code applies even when a sibling
# hook blocks. Exit 0 always. See docs/HOOKS.md.
#
# This hook is the only bound on Stop-hook loops, so anything that stops it from
# counting (input it cannot read session_id or stop_hook_active from, an
# unwritable counter) ends the turn rather than letting the re-prompts run
# unbounded.
set -uo pipefail

MAX_REPROMPTS=4

stop_turn() {
  printf '{"continue":false,"stopReason":"%s"}\n' "$1"
  exit 0
}

input=$(cat)
# One jq call; a parse failure, non-object input, or missing jq leaves fields
# empty. The agent count skips anything not shaped as expected, so a change in
# the background_tasks schema counts as no agents instead of ending every turn.
fields=$(printf '%s' "$input" | jq -r '
    [ (.session_id // "" | tostring | gsub("[^A-Za-z0-9_-]"; "_")),
      (.stop_hook_active // false | tostring),
      ([ (.background_tasks | arrays // [])[]
         | objects
         | select(.type == "subagent" or .type == "workflow")
         | (.status | strings // "" | ascii_downcase) as $s
         | select($s == "running" or $s == "pending")
       ] | length | tostring)
    ] | join("\u001f")' 2>/dev/null)
[ -n "$fields" ] || stop_turn "stop-guard.sh could not read the Stop hook input; ending the turn."
IFS=$'\x1f' read -r sid active waiting <<<"$fields"

# session_id is untrusted input; the jq gsub above sanitizes it before it
# reaches a filesystem path (mirrors _sanitize in hooks/lib/log_tool_call.py).
[ -n "$sid" ] || sid="unknown"

state_dir="${HOME}/.claude/state"
mkdir -p "$state_dir" 2>/dev/null || true
# Backstop sweep for sessions that died without SessionEnd.
find "$state_dir" -name 'stop-reprompts-*' -type f -mtime +7 -delete 2>/dev/null || true
counter="${state_dir}/stop-reprompts-${sid}"

if [ "$active" != "true" ]; then
  count=0
else
  count=$(cat "$counter" 2>/dev/null || echo 0)
  case "$count" in '' | *[!0-9]*) count=0 ;; esac
  count=$((count + 1))
fi
if ! { printf '%s\n' "$count" >"$counter"; } 2>/dev/null && [ "$active" = "true" ]; then
  stop_turn "stop-guard.sh could not record the re-prompt count; ending the turn."
fi

if [ "$waiting" -gt 0 ]; then
  stop_turn "Stop checks deferred: waiting on a background agent."
fi
if [ "$count" -ge "$MAX_REPROMPTS" ]; then
  stop_turn "Stop hooks re-prompted ${MAX_REPROMPTS} times; ending the turn."
fi
exit 0
