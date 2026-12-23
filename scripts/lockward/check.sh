#!/usr/bin/env bash
# Pin a claude-defaults install with Lockward, or check it against the pin.
#
#   scripts/lockward/check.sh lock     write the user lockfile
#   scripts/lockward/check.sh verify   fail on any change since the lock
#
# LOCKWARD names the binary (default: lockward on PATH). Build it from
# upstream commit fa5ac40 with lockward-fa5ac40.patch applied; see
# docs/HOOKS.md. Stock Lockward cannot pin this install: it either skips
# every dispatched hook script or stops with "path escapes from parent".
#
# Both modes also fail when a run-hook.sh entry did not pin the script it
# dispatches. Lockward drops a referenced file that resolves outside $HOME
# without a word, which is what happens when the repo is cloned outside
# $HOME: the lock looks fine and pins none of the hooks.
set -uo pipefail

mode=${1:-}
case "$mode" in lock | verify) ;; *)
  echo "usage: $0 lock|verify" >&2
  exit 64
  ;;
esac

LOCKWARD=${LOCKWARD:-lockward}
if ! command -v "$LOCKWARD" >/dev/null 2>&1; then
  echo "lockward not found (set LOCKWARD)" >&2
  exit 69
fi
command -v jq >/dev/null 2>&1 || {
  echo "jq not found" >&2
  exit 69
}

here=$(cd "$(dirname "$0")" && pwd)
if [ "$(uname -s)" = Darwin ]; then
  cfg="$HOME/Library/Application Support/lockward"
else
  cfg="${XDG_CONFIG_HOME:-$HOME/.config}/lockward"
fi
policy="$cfg/policy.yaml"
lockfile="$cfg/user.lock"

if [ ! -f "$policy" ]; then
  mkdir -p "$cfg"
  cp "$here/policy.yaml" "$policy"
  echo "installed $policy"
elif ! cmp -s "$here/policy.yaml" "$policy"; then
  echo "note: $policy differs from $here/policy.yaml (kept yours)" >&2
fi

lw() { "$LOCKWARD" "$1" --scope user --policy "$policy" --user-lockfile "$lockfile" "${@:2}"; }

if [ "$mode" = lock ]; then
  lw lock || exit $?
else
  lw verify --frozen
  rc=$?
  [ "$rc" -eq 0 ] || exit "$rc"
fi

# Every "run-hook.sh NAME" entry must pin hooks/NAME. Exit 5 is ours, so it
# never reads as one of Lockward's own codes (0-4).
unpinned=$(jq -r '
  .. | objects | select(.hook?.command? // "" | test("run-hook\\.sh\"? "))
  | . as $e
  | [$e.hook.command | scan("run-hook\\.sh\"? ([A-Za-z0-9_.-]+)") | .[0]] | unique[]
  | . as $name
  | select([$e.referenced_files[]?.path | endswith("/hooks/" + $name)] | any | not)
  | "\($e.id) does not pin hooks/\($name)"
' "$lockfile") || {
  echo "cannot read $lockfile" >&2
  exit 5
}
if [ -n "$unpinned" ]; then
  echo "$unpinned" >&2
  echo "Lockward pinned none of these hook scripts. Clone claude-defaults inside \$HOME and lock again." >&2
  exit 5
fi
echo "lockward: every run-hook.sh entry pins its script"
