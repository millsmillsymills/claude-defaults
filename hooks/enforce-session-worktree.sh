#!/usr/bin/env bash
# Peer-session worktree guard. Complements force-worktree-isolation.sh: that hook
# isolates file-mutating SUBAGENTS (Agent/Task) into worktrees; this one covers
# separately-launched PEER `claude` sessions that would otherwise share one main
# checkout (branch flips, stray untracked files, half-committed state).
#
# Modes (arg 1): "start" (SessionStart) | "end" (SessionEnd).
#   start: the FIRST session in a repo's MAIN working tree claims an owner marker
#          in ~/.claude/state. A later session that starts in the SAME main
#          checkout while that marker is fresh is a parallel session -- it is told,
#          up front, to create/switch to its own git worktree before editing.
#   end:   release any marker this session owned, so the next session in that
#          checkout is not wrongly treated as parallel.
#
# Advisory only -- never blocks. A stale marker (owner crashed without a
# SessionEnd) at worst tells a lone session to use a worktree it does not need;
# a hard block keyed on liveness would wrongly lock out a legitimate solo
# session, which is worse. Errs toward worktrees on purpose. Sessions already in
# a linked worktree, or outside any git repo, are never touched. See docs/HOOKS.md.
set -euo pipefail

mode="${1:-start}"
input=$(cat 2>/dev/null || true)
sid=$(printf '%s' "$input" | jq -r '.session_id // ""' 2>/dev/null || echo "")
[ -n "$sid" ] || sid="unknown"
# session_id is untrusted input; sanitize before it reaches a filesystem path.
sid="${sid//[^A-Za-z0-9_-]/_}"

state_dir="${HOME}/.claude/state"
mkdir -p "$state_dir" 2>/dev/null || true

if [ "$mode" = "end" ]; then
  # Release every main-checkout marker recorded to this session.
  for f in "${state_dir}"/worktree-owner-*; do
    [ -f "$f" ] || continue
    owner=$(cut -d' ' -f1 "$f" 2>/dev/null || echo "")
    [ "$owner" = "$sid" ] && rm -f "$f" 2>/dev/null || true
  done
  exit 0
fi

# --- start mode ---
cwd=$(printf '%s' "$input" | jq -r '.cwd // ""' 2>/dev/null || echo "")
[ -n "$cwd" ] || exit 0

# A directory named "worktrees" can occur anywhere in the checkout path.
gitdir=$(git -C "$cwd" rev-parse --absolute-git-dir 2>/dev/null) || exit 0
common=$(git -C "$cwd" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || exit 0
[ "$gitdir" = "$common" ] || exit 0
toplevel=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || exit 0
[ -n "$toplevel" ] || exit 0

# Backstop sweep for owners that crashed without a SessionEnd (normal release is
# the "end" mode above). Anything older than a day is certainly dead.
find "$state_dir" -name 'worktree-owner-*' -type f -mtime +1 -delete 2>/dev/null || true

key="${toplevel//[^A-Za-z0-9_-]/_}"
marker="${state_dir}/worktree-owner-${key}"
now=$(date +%s 2>/dev/null || echo 0)
stale=21600 # 6h: a fresh marker means another session is genuinely active

# Publish a complete marker in one step if two sessions arrive together.
pending=$(mktemp "$state_dir/.owner.XXXXXXXX" 2>/dev/null) || exit 0
trap 'rm -f "$pending"' EXIT
printf '%s %s\n' "$sid" "$now" >"$pending" || exit 0
if ln "$pending" "$marker" 2>/dev/null; then
  exit 0
fi

if [ -f "$marker" ]; then
  owner=$(cut -d' ' -f1 "$marker" 2>/dev/null || echo "")
  ts=$(cut -d' ' -f2 "$marker" 2>/dev/null || echo 0)
  case "$ts" in '' | *[!0-9]*) ts=0 ;; esac
  age=$((now - ts))
  # Reclaim if we already own it, the owner field is empty, or it is stale.
  if [ "$owner" = "$sid" ] || [ -z "$owner" ] || [ "$age" -gt "$stale" ] || [ "$age" -lt 0 ]; then
    mv -f "$pending" "$marker" 2>/dev/null || true
    exit 0
  fi
  # Fresh marker held by a different, live session -> this is a parallel one.
  reason=$(
    cat <<'ADVICE'
Another session owns this checkout. Do not edit here. From a separate terminal in the repository,
run `python3 -B "$HOME/.claude/hooks/lib/peer_worktree.py" review claude`. Work only in the
verified checkout under .worktrees/ in the primary clone. Stop if the launcher fails.
Write reports to $CLAUDE_REPORT_DIR, scratch files to $TMPDIR and build output to $CLAUDE_OUTPUT_DIR.
ADVICE
  )
  if command -v jq >/dev/null 2>&1; then
    jq -nc --arg c "$reason" \
      '{hookSpecificOutput:{hookEventName:"SessionStart",additionalContext:$c}}'
  fi
  exit 0
fi

exit 0
