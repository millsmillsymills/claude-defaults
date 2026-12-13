#!/usr/bin/env bash
set -euo pipefail

# Fail-closed tests for run-hook.sh: a security hook that crashes, is killed,
# hangs, is missing, gets non-payload input, blocks silently or prints broken
# JSON must block the PreToolUse call (exit 2) and name itself. Runs on a copy
# of the repo installed into a temp HOME, so faults never touch the real files.

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
mkdir "$SCRATCH/repo" "$SCRATCH/home"
(cd "$REPO_DIR" && tar --exclude=.git -cf - .) | (cd "$SCRATCH/repo" && tar -xf -)
export HOME="$SCRATCH/home"
"$SCRATCH/repo/scripts/install.sh" hooks >/dev/null 2>&1
WRAP="$HOME/.claude/hooks/run-hook.sh"
HOOK="$SCRATCH/repo/hooks/block-rm-rf.py"
ORIG="$(cat "$HOOK")"
PRE='{"hook_event_name":"PreToolUse","session_id":"t","tool_name":"Bash","tool_input":{"command":"ls -la"}}'
STOP='{"hook_event_name":"Stop","session_id":"t","stop_hook_active":false}'

pass() { echo "PASS: $1"; }
fail() {
  echo "FAIL: $1" >&2
  exit 1
}
restore() { printf '%s\n' "$ORIG" >"$HOOK"; }
# run PAYLOAD HOOK-NAME: sets rc and err
run() {
  rc=0
  printf '%s' "$1" | bash "$WRAP" "$2" >/dev/null 2>"$SCRATCH/err" || rc=$?
  err=$(cat "$SCRATCH/err")
}
expect_block() {
  [ "$rc" = 2 ] || fail "$1: rc=$rc (want 2)"
  case "$err" in *"block-rm-rf.py"*) ;; *) fail "$1: stderr does not name the hook" ;; esac
  pass "$1 blocks and names the hook"
}

run "$PRE" block-rm-rf.py
[ "$rc" = 0 ] || fail "benign call through a healthy guard: rc=$rc (want 0)"
pass "benign call through a healthy guard is allowed"

run '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"rm -rf /tmp/x"}}' block-rm-rf.py
[ "$rc" = 2 ] || fail "real block: rc=$rc (want 2)"
pass "a real block still blocks"

printf 'raise RuntimeError("injected")\n' >"$HOOK"
run "$PRE" block-rm-rf.py
expect_block "crash (exit 1)"
run "$STOP" block-rm-rf.py
[ "$rc" = 1 ] || fail "crash on a non-PreToolUse event: rc=$rc (want 1, passed through)"
pass "non-PreToolUse events keep the hook's own exit code"
rc=0
printf '%s' "$PRE" | CLAUDE_HOOKS_FAIL_OPEN=1 bash "$WRAP" block-rm-rf.py >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] || fail "CLAUDE_HOOKS_FAIL_OPEN=1: rc=$rc (want 1, old behaviour)"
pass "CLAUDE_HOOKS_FAIL_OPEN=1 restores pass-through"

printf 'import os, signal\nos.kill(os.getpid(), signal.SIGKILL)\n' >"$HOOK"
run "$PRE" block-rm-rf.py
expect_block "killed by a signal"

printf 'import time\ntime.sleep(30)\n' >"$HOOK"
start=$(date +%s)
rc=0
printf '%s' "$PRE" | CLAUDE_HOOK_TIMEOUT_SECS=1 bash "$WRAP" block-rm-rf.py >/dev/null 2>"$SCRATCH/err" || rc=$?
err=$(cat "$SCRATCH/err")
elapsed=$(($(date +%s) - start))
[ "$elapsed" -lt 10 ] || fail "hang: wrapper took ${elapsed}s with a 1 s timeout"
expect_block "hang past CLAUDE_HOOK_TIMEOUT_SECS"

# A hung guard's own children must stop too, not linger after the block.
marker="fail-closed-orphan-$$"
printf 'import subprocess, time\nsubprocess.Popen(["bash", "-c", "exec -a %s sleep 300"])\ntime.sleep(30)\n' "$marker" >"$HOOK"
rc=0
printf '%s' "$PRE" | CLAUDE_HOOK_TIMEOUT_SECS=1 bash "$WRAP" block-rm-rf.py >/dev/null 2>"$SCRATCH/err" || rc=$?
err=$(cat "$SCRATCH/err")
expect_block "hang with a child process"
sleep 1
if pgrep -f "^$marker" >/dev/null; then
  pkill -f "^$marker" 2>/dev/null || true
  fail "hang: the guard's child process was left running"
fi
pass "a timeout also stops the guard's child processes"

# Timeouts at or past Claude Code's 60 s would let the call through first, so
# out-of-range values fall back to the default instead of being honoured.
for bad in 60 600 00; do
  printf 'raise SystemExit(0)\n' >"$HOOK"
  rc=0
  printf '%s' "$PRE" | CLAUDE_HOOK_TIMEOUT_SECS=$bad bash "$WRAP" block-rm-rf.py >/dev/null 2>&1 || rc=$?
  [ "$rc" = 0 ] || fail "CLAUDE_HOOK_TIMEOUT_SECS=$bad: healthy guard rc=$rc (want 0)"
done
pass "out-of-range CLAUDE_HOOK_TIMEOUT_SECS values fall back to the default"

printf 'raise SystemExit(2)\n' >"$HOOK"
run "$PRE" block-rm-rf.py
expect_block "silent exit 2"

printf 'print("{\\"hookSpecificOutput\\": {\\"permissionDecision\\": \\"de", end="")\n' >"$HOOK"
run "$PRE" block-rm-rf.py
expect_block "JSON on stdout that does not parse"
restore

run 'not json {' block-rm-rf.py
expect_block "input that is not a tool-call payload"

rm -f "$HOOK" "$HOME/.claude/hooks/block-rm-rf.py"
run "$PRE" block-rm-rf.py
expect_block "missing script"
restore

# Ordinary hooks keep today's behaviour: their exit code passes through.
printf '#!/usr/bin/env bash\nexit 1\n' >"$SCRATCH/repo/hooks/zz-plain-crash.sh"
run "$PRE" zz-plain-crash.sh
[ "$rc" = 1 ] || fail "non-security hook crash: rc=$rc (want 1, passed through)"
pass "a non-security hook's crash is passed through unchanged"

echo ""
echo "test-hook-fail-closed.sh: all tests passed"
