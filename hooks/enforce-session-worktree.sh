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

lock_owners() {
  # SessionEnd scans every checkout, and replacing a marker changes its inode.
  # Lock the stable directory instead. Bash holds fd 9 open after Python exits.
  mkdir -p "$state_dir" || exit 0
  exec 9<"$state_dir" || exit 0
  python3 -I -S -c '
import fcntl, signal
signal.alarm(5)
fcntl.flock(9, fcntl.LOCK_EX)
' || exit 0
} 2>/dev/null

if [ "$mode" = "end" ]; then
  lock_owners
  # Release every main-checkout marker recorded to this session.
  for f in "${state_dir}"/worktree-owner-*; do
    [ -f "$f" ] || continue
    owner=$(cut -d' ' -f1 "$f" 2>/dev/null || echo "")
    [ "$owner" = "$sid" ] && rm -f "$f" 2>/dev/null || true
  done
  exit 0
fi

# --- start mode ---
# Command substitution would strip trailing newlines from a directory name.
IFS= read -r -d '' cwd < <(
  jq -j '.cwd | strings | select(index("\u0000") == null) + "\u0000"' <<<"$input" 2>/dev/null
) || exit 0
[ -n "$cwd" ] || exit 0

# A directory named "worktrees" can occur anywhere in the checkout path.
gitdir=$(git -C "$cwd" rev-parse --absolute-git-dir 2>/dev/null) || exit 0
common=$(git -C "$cwd" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || exit 0
[ "$gitdir" = "$common" ] || exit 0

# Hash Git's complete output so long paths fit in one filename without losing punctuation.
key=$(
  git -C "$cwd" rev-parse --show-toplevel 2>/dev/null | python3 -I -S -c '
import hashlib
import sys

root = sys.stdin.buffer.read()
if root:
    print(hashlib.sha256(root).hexdigest())
' 2>/dev/null
) || exit 0
[ -n "$key" ] || exit 0
marker="${state_dir}/worktree-owner-${key}"

lock_owners
now=$(date +%s 2>/dev/null) || exit 0
stale=21600 # 6h: a fresh marker means another session is genuinely active

read_fresh_owner() {
  local record owner ts age
  # An empty marker is reclaimable. A failed read tells us nothing about ownership.
  record=$(cat "$1" 2>/dev/null) || return 1
  IFS=' ' read -r owner ts <<<"$record"
  case "$ts" in '' | *[!0-9]*) ts=0 ;; esac
  age=$((now - 10#$ts))
  if [ "$age" -ge 0 ] && [ "$age" -le "$stale" ]; then
    printf '%s' "$owner"
  fi
}

# An old file can still contain a fresh claim. Use mtime only to narrow the sweep.
while IFS= read -r -d '' candidate; do
  other_owner=$(read_fresh_owner "$candidate") || continue
  [ -n "$other_owner" ] || rm -f "$candidate" 2>/dev/null || true
done < <(find "$state_dir" -name 'worktree-owner-*' ! -name "${marker##*/}" \
  -type f -mtime +1 -print0 2>/dev/null)

owner=""
if [ -f "$marker" ]; then
  owner=$(read_fresh_owner "$marker") || exit 0
fi
if [ -n "$owner" ] && [ "$owner" != "$sid" ]; then
  exec 9<&-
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

pending=$(mktemp "$state_dir/.owner.XXXXXXXX" 2>/dev/null) || exit 0
trap 'rm -f "$pending"' EXIT
printf '%s %s\n' "$sid" "$now" >"$pending" || exit 0
mv -f "$pending" "$marker" 2>/dev/null || exit 0
exit 0
