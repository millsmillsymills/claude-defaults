#!/usr/bin/env bash
# Resilient hook dispatcher: settings.json routes every command hook through
# this wrapper so a missing directory or a stale/renamed hook script can never
# surface a "No such file or directory" failure. See docs/HOOKS.md.
#
# Two modes:
# - Ordinary hooks, and security hooks on any event other than PreToolUse, are
#   exec'd unchanged. Our own plumbing errors exit 0 (fail OPEN); the real
#   hook's exit code (which may be 2 to block) is propagated as is.
# - Security hooks (SECURITY_HOOKS) on PreToolUse fail CLOSED. Claude Code lets
#   a tool call through when a hook exits with anything but 0 or 2, dies on a
#   signal, or outlives its 60 s hook timeout, so a broken guard would silently
#   stop guarding. Here every such fault -- a crash, a signal, a hang past
#   CLAUDE_HOOK_TIMEOUT_SECS, a missing script or interpreter, input that is not
#   a tool-call payload, or JSON output that does not parse -- becomes exit 2
#   with a reason naming the hook. CLAUDE_HOOKS_FAIL_OPEN=1, set in the
#   environment that launches claude, restores the old fail-open behaviour.
# Link/dir repair belongs to doctor.sh, not this hot path.
set -uo pipefail

CLAUDE_DIR="${HOME}/.claude"

# Hooks whose absence leaves the user UNPROTECTED. The deny-list in settings.json
# only backstops the rm-rf/sudo classes; these guard dd/mkfs/fdisk/fork-bomb/
# chmod-777/force-push and secret exposure too.
SECURITY_HOOKS=" safety-block.py block-rm-rf.py block-push-main.py block-research-env-clobber.py gate-public-review.sh secret-exposure-guard.py secret-gap-guard.py "

# Record a durable diagnostic (fixed category only, never payloads) when its
# private destination can be verified by the no-follow writer.
record_guard_event() {
  if [ -n "$repo_hooks" ] && command -v python3 >/dev/null 2>&1; then
    python3 "$repo_hooks/lib/private_paths.py" guard-skip "$name" "$1" 2>/dev/null ||
      echo "run-hook.sh: durable diagnostic not written; see warning above." >&2
  fi
}

# Always warn on stderr when a security hook is skipped (fail-open paths only).
warn_security_skip() {
  local reason="$1"
  case "$SECURITY_HOOKS" in
  *" ${name} "*)
    echo "run-hook.sh: SECURITY hook '${name}' SKIPPED (${reason});" >&2
    echo "  destructive-command guard NOT enforced. Run scripts/doctor.sh." >&2
    record_guard_event not-found
    ;;
  esac
}

# Fail-closed exit: block the tool call and say which guard failed and how.
block() {
  local reason="$1" tag="$2"
  echo "run-hook.sh: blocked this tool call because security hook '${name}' ${reason}." >&2
  echo "  The guard could not give a verdict, so the call is not allowed. Run scripts/doctor.sh;" >&2
  echo "  to bypass while repairing, start claude with CLAUDE_HOOKS_FAIL_OPEN=1." >&2
  record_guard_event "$tag"
  exit 2
}

if [ "$#" -lt 1 ]; then
  echo "run-hook.sh: no hook name given" >&2
  exit 0
fi
name="$1"
shift

# Absolute path of a symlink's ultimate target (python3 preferred; readlink
# fallback resolves only one hop but covers the common single-link case).
resolve_link() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1" 2>/dev/null
  else
    readlink "$1" 2>/dev/null
  fi
}

# Repo hooks dir = dir of this script's real (de-symlinked) location.
self="${BASH_SOURCE[0]}"
self_real="$(resolve_link "$self")"
[ -n "$self_real" ] || self_real="$self"
repo_hooks="$(cd "$(dirname "$self_real")" 2>/dev/null && pwd || true)"

installed="${CLAUDE_DIR}/hooks/${name}"
repo_src="${repo_hooks:+${repo_hooks}/${name}}"

# Pick a runnable target: the installed path if it resolves to a real file
# (-f follows the symlink, so a dangling link falls through), else the repo copy.
# Don't rewrite the symlink here -- silently mutating a security-relevant path on
# every tool call is the wrong layer; doctor.sh / session-heal.sh repair links.
target=""
if [ -f "$installed" ]; then
  target="$installed"
elif [ -n "$repo_src" ] && [ -f "$repo_src" ]; then
  target="$repo_src"
fi

case "$name" in
*.py) interp=python3 ;;
*) interp=bash ;;
esac

# ---- Fail-closed path: security hooks on PreToolUse -------------------------
fail_closed=0
case "$SECURITY_HOOKS" in
*" ${name} "*) [ "${CLAUDE_HOOKS_FAIL_OPEN:-}" = 1 ] || fail_closed=1 ;;
esac

if [ "$fail_closed" = 1 ]; then
  tmpd="$(mktemp -d "${TMPDIR:-/tmp}/run-hook.XXXXXX" 2>/dev/null)" ||
    block "could not get a temporary directory to run in" scan-error
  trap 'rm -rf "$tmpd"' EXIT
  cat >"$tmpd/in"

  # Security hooks are only wired to PreToolUse. A payload that names another
  # event is passed through as before; one that names no event is treated as
  # PreToolUse, because that is the only event these hooks see.
  event="$(grep -o '"hook_event_name"[[:space:]]*:[[:space:]]*"[A-Za-z]*"' "$tmpd/in" 2>/dev/null |
    head -n 1 | sed 's/.*"\([A-Za-z]*\)"$/\1/')"
  if [ -n "$event" ] && [ "$event" != PreToolUse ]; then
    fail_closed=0
    exec 0<"$tmpd/in" # the open descriptor keeps the payload after the rm
    rm -rf "$tmpd"
    trap - EXIT
  fi
fi

if [ "$fail_closed" = 1 ]; then
  [ -n "$target" ] || block "is missing (looked in ${installed} and ${repo_src:-<repo unresolved>})" not-found
  command -v "$interp" >/dev/null 2>&1 || block "needs ${interp}, which is not on PATH" not-found

  # A tool-call payload is a JSON object with tool_input. Anything else means
  # the guard would scan nothing and allow, so refuse it here.
  first="$(tr -d ' \t\r\n' <"$tmpd/in" | head -c 1)"
  last="$(tr -d ' \t\r\n' <"$tmpd/in" | tail -c 1)"
  if [ "$first" != "{" ] || [ "$last" != "}" ] || ! grep -q '"tool_input"' "$tmpd/in"; then
    block "was given input that is not a tool-call payload" bad-input
  fi

  # Kept under Claude Code's own 60 s hook timeout, which would let the call
  # through: anything outside 1-50 falls back to the default.
  timeout_secs="${CLAUDE_HOOK_TIMEOUT_SECS:-20}"
  case "$timeout_secs" in '' | *[!0-9]* | ?????*) timeout_secs=20 ;; esac
  timeout_secs=$((10#$timeout_secs))
  if [ "$timeout_secs" -lt 1 ] || [ "$timeout_secs" -gt 50 ]; then
    timeout_secs=20
  fi

  # Job control gives the guard its own process group, so a timeout can stop
  # anything it started (git, gh, network clients), not just the interpreter.
  set -m
  "$interp" "$target" "$@" <"$tmpd/in" >"$tmpd/out" 2>"$tmpd/err" &
  pid=$!
  set +m
  # Watchdog. Its sleeps are tracked children, so killing it stops them too.
  (
    trap 'kill "$spid" 2>/dev/null; exit 0' TERM
    sleep "$timeout_secs" &
    spid=$!
    wait "$spid"
    : >"$tmpd/timed-out"
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null
    sleep 1 &
    spid=$!
    wait "$spid"
    kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null
  ) &
  wd=$!
  wait "$pid"
  rc=$?
  kill -TERM "$wd" 2>/dev/null
  wait "$wd" 2>/dev/null

  if [ -e "$tmpd/timed-out" ]; then
    block "did not finish within ${timeout_secs}s (CLAUDE_HOOK_TIMEOUT_SECS)" timed-out
  fi
  case "$rc" in
  0)
    # Claude Code reads JSON stdout as a decision; JSON that does not parse is
    # read as plain text and the call proceeds. Treat that as a fault.
    if [ "$(tr -d ' \t\r\n' <"$tmpd/out" | head -c 1)" = "{" ] &&
      command -v python3 >/dev/null 2>&1 &&
      ! python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$tmpd/out" 2>/dev/null; then
      block "printed JSON that does not parse" bad-output
    fi
    cat "$tmpd/err" >&2
    cat "$tmpd/out"
    exit 0
    ;;
  2)
    cat "$tmpd/out"
    if [ -s "$tmpd/err" ]; then
      cat "$tmpd/err" >&2
    else
      echo "run-hook.sh: security hook '${name}' blocked this tool call without giving a reason." >&2
    fi
    exit 2
    ;;
  *)
    tail -c 2000 "$tmpd/err" >&2
    if [ "$rc" -gt 128 ]; then
      block "was killed by signal $((rc - 128))" scan-error
    fi
    block "exited with status ${rc} instead of 0 (allow) or 2 (block)" scan-error
    ;;
  esac
fi

# ---- Pass-through path: everything else ---------------------------------------
if [ -z "$target" ]; then
  warn_security_skip "not found"
  echo "run-hook.sh: hook '${name}' not found (looked in ${installed} and" >&2
  echo "  ${repo_src:-<repo unresolved>}); skipping. Run scripts/doctor.sh to repair." >&2
  exit 0
fi

if ! command -v "$interp" >/dev/null 2>&1; then
  warn_security_skip "${interp} unavailable"
  exit 0
fi
exec "$interp" "$target" "$@"
