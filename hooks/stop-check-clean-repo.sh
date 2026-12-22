#!/usr/bin/env bash
# Stop hook (command type): nudge to commit/clean up before finishing, gated to
# avoid false positives. Fires at most once per session (marker), exit 2 to
# force one continue; exit 0 otherwise. See docs/HOOKS.md.
#
# Gates (all required to nudge): cwd is a git work tree; the tree is dirty; and
# this session's transcript shows a mutating file tool (Edit/Write/MultiEdit/
# NotebookEdit), so pre-existing dirt in read-only sessions is never nagged.
set -uo pipefail

input=$(cat)
# hunt-leg sets HUNT_LEG=1 in its unattended legs; the supervisor that launched
# the leg decides what its workdir commits, so a nudge would only make it commit.
[ "${HUNT_LEG:-}" = 1 ] && exit 0

cwd=$(printf '%s' "$input" | jq -r '.cwd // ""' 2>/dev/null || echo "")
sid=$(printf '%s' "$input" | jq -r '.session_id // ""' 2>/dev/null || echo "")
transcript=$(printf '%s' "$input" | jq -r '.transcript_path // ""' 2>/dev/null || echo "")
[ -n "$cwd" ] || exit 0
# While a background subagent or workflow runs, stop-guard.sh ends the turn over
# this hook's block; nudging now would spend the once-per-session marker on a
# message Claude never receives.
agents=$(printf '%s' "$input" | jq -r '[ (.background_tasks // [])[]
    | select(.type == "subagent" or .type == "workflow")
    | (.status // "" | ascii_downcase) as $s
    | select($s == "running" or $s == "pending") ] | length' 2>/dev/null || echo 0)
[ "${agents:-0}" = 0 ] || exit 0
[ -n "$sid" ] || sid="unknown"
# session_id is untrusted input; sanitize before it reaches a filesystem path
# (mirrors _sanitize in hooks/lib/log_tool_call.py).
sid="${sid//[^A-Za-z0-9_-]/_}"

state_dir="${HOME}/.claude/state"
mkdir -p "$state_dir" 2>/dev/null || true
# Backstop sweep for sessions that died without SessionEnd (the normal owner is
# cleanup-session-markers.sh, which removes this session's marker on exit).
find "$state_dir" -name 'clean-nudged-*' -type f -mtime +7 -delete 2>/dev/null || true
nudged="${state_dir}/clean-nudged-${sid}"

# Already nudged this session -> allow the stop (loop-safe; no stop_hook_active).
[ -f "$nudged" ] && exit 0

git -C "$cwd" rev-parse --is-inside-work-tree >/dev/null 2>&1 || exit 0
[ -n "$(git -C "$cwd" status --porcelain 2>/dev/null)" ] || exit 0

[ -n "$transcript" ] && [ -f "$transcript" ] || exit 0
# Conservative: matches the tool name anywhere in the transcript, not strictly
# inside tool_use entries. A stray match only costs one extra nudge, never a miss.
grep -Eq '"name":[[:space:]]*"(Edit|Write|MultiEdit|NotebookEdit)"' "$transcript" 2>/dev/null || exit 0

# If the marker can't be written, allow the stop rather than looping the nudge
# every Stop -- the once-per-session guard above depends on this write landing.
: >"$nudged" 2>/dev/null || exit 0
cat >&2 <<'MSG'
PR-workflow convention: this session left uncommitted changes in the working
tree. Commit local work via a PR and clean up the repo before finishing, or
stop again if the work-in-progress tree is intentional.
MSG
exit 2
