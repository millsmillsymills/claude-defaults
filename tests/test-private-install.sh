#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.." || exit 1
root="$PWD"
scratch=$(mktemp -d -t claude-private-paths.XXXXXX)
trap 'rm -rf "$scratch"' EXIT

export HOME="$scratch/home"
mkdir -m 700 "$HOME" "$HOME/.claude" "$scratch/outside"
printf 'outside sentinel\n' >"$scratch/outside/hook-errors.log"
ln -s "$scratch/outside" "$HOME/.claude/logs"
if bash scripts/install.sh logs-dir >"$scratch/out" 2>"$scratch/error"; then
  echo "symlinked logs unexpectedly accepted" >&2
  exit 1
fi
grep -q 'Refusing unsafe private path' "$scratch/error"
if bash scripts/doctor.sh --quick >"$scratch/out" 2>"$scratch/error"; then
  echo "doctor unexpectedly accepted symlinked logs" >&2
  exit 1
fi
test ! -e "$HOME/.claude/hooks"
test -L "$HOME/.claude/logs"
grep -qx 'outside sentinel' "$scratch/outside/hook-errors.log"

# The wrapper retains its warning yet refuses to append even through a
# symlinked log leaf, while a normal private destination still logs a skip.
mkdir "$scratch/review-hooks"
cp hooks/run-hook.sh "$scratch/review-hooks/wrap.sh"
cp -R hooks/lib "$scratch/review-hooks/lib"
# A missing security hook now fails closed (exit 2) on PreToolUse; the
# diagnostic rules are unchanged.
rc=0
bash "$scratch/review-hooks/wrap.sh" safety-block.py </dev/null >"$scratch/out" 2>"$scratch/error" || rc=$?
test "$rc" -eq 2
grep -q "security hook 'safety-block.py' is missing" "$scratch/error"
grep -qx 'outside sentinel' "$scratch/outside/hook-errors.log"
rm "$HOME/.claude/logs"
bash scripts/install.sh logs-dir >/dev/null
ln -s "$scratch/outside/hook-errors.log" "$HOME/.claude/logs/hook-errors.log"
bash "$scratch/review-hooks/wrap.sh" safety-block.py </dev/null >"$scratch/out" 2>"$scratch/error" || true
test -L "$HOME/.claude/logs/hook-errors.log"
grep -qx 'outside sentinel' "$scratch/outside/hook-errors.log"
rm "$HOME/.claude/logs/hook-errors.log"
bash "$scratch/review-hooks/wrap.sh" safety-block.py </dev/null >"$scratch/out" 2>"$scratch/error" || true
grep -q 'safety-block.py not-found' "$HOME/.claude/logs/hook-errors.log"

# A crashing guard must keep its blocking verdict while never including the
# synthetic exception in stderr or writing through a symlinked log leaf.
cat >"$scratch/crash.py" <<'PYTHON'
import sys
from guard_io import fail_closed
try:
    raise RuntimeError("SYNTHETIC_PRIVATE_EXCEPTION")
except RuntimeError as exc:
    sys.exit(fail_closed("safety-block.py", exc))
PYTHON
rm "$HOME/.claude/logs/hook-errors.log"
ln -s "$scratch/outside/hook-errors.log" "$HOME/.claude/logs/hook-errors.log"
rc=0
PYTHONPATH="$root/hooks/lib" python3 "$scratch/crash.py" 2>"$scratch/error" || rc=$?
test "$rc" = 2
grep -q 'scan crashed' "$scratch/error"
if grep -q SYNTHETIC_PRIVATE_EXCEPTION "$scratch/error"; then exit 1; fi
grep -qx 'outside sentinel' "$scratch/outside/hook-errors.log"
rm "$HOME/.claude/logs/hook-errors.log"
rc=0
PYTHONPATH="$root/hooks/lib" python3 "$scratch/crash.py" 2>"$scratch/error" || rc=$?
test "$rc" = 2
grep -Eq '^[0-9T:+-]+ safety-block.py scan-error$' "$HOME/.claude/logs/hook-errors.log"

# Exact matching replaces retired/default handlers, not entire groups nor
# commands that merely mention managed-looking paths.
cat >"$HOME/.claude/settings.json" <<'JSON'
{
  "hooks": {
    "PreToolUse": [
      {"matcher":"Bash","hooks":[
        {"type":"command","command":"$HOME/.claude/hooks/custom-first.py"},
        {"type":"command","command":"$HOME/.claude/hooks/run-hook.sh safety-block.py"},
        {"type":"command","command":"$HOME/.claude/hooks/run-hook.sh safety-block.py","timeout":17},
        {"type":"command","command":"$HOME/.claude/hooks/run-hook.sh block-rm-rf.sh"},
        {"type":"command","command":"echo $HOME/.claude/hooks/run-hook.sh log-tool-calls.sh pre"},
        {"type":"command","command":"$HOME/.claude/hooks/custom-last.py"}
      ]},
      {"matcher":"Read","hooks":[
        {"type":"command","command":"$HOME/.claude/hooks/run-hook.sh safety-block.py"}
      ]}
    ],
    "SessionEnd": [{"hooks":[
      {"type":"command","command":"$HOME/.claude/hooks/log-rotate.sh"},
      {"type":"command","command":"$HOME/.claude/hooks/custom-cleanup.sh"}
    ]}]
  }
}
JSON
bash "$root/scripts/install.sh" settings >/dev/null
f="$HOME/.claude/settings.json"
jq -e '
  .hooks.PreToolUse[0].matcher == "Bash" and
  [.hooks.PreToolUse[0].hooks[].command] == [
    "$HOME/.claude/hooks/custom-first.py",
    "$HOME/.claude/hooks/run-hook.sh safety-block.py",
    "echo $HOME/.claude/hooks/run-hook.sh log-tool-calls.sh pre",
    "$HOME/.claude/hooks/custom-last.py"
  ] and
  .hooks.PreToolUse[0].hooks[1].timeout == 17 and
  .hooks.PreToolUse[1].matcher == "Read" and
  ([.hooks.PreToolUse[].hooks[]|select(.type=="command" and .command=="$HOME/.claude/hooks/run-hook.sh block-rm-rf.py")]|length == 1)' "$f" >/dev/null
jq -e '
  [.hooks.SessionEnd[].hooks[].command|select(. == "$HOME/.claude/hooks/custom-cleanup.sh")]|length == 1' "$f" >/dev/null
session_end_cmds=$(jq -r '.hooks.SessionEnd[].hooks[].command' "$f")
if grep -q 'log-rotate.sh' <<<"$session_end_cmds"; then
  echo "retired payload rotation remains active" >&2
  exit 1
fi
cp "$f" "$scratch/first"
bash "$root/scripts/install.sh" settings >"$scratch/again"
cmp -s "$f" "$scratch/first"
grep -q 'already up to date' "$scratch/again"
echo "test-private-install: PASS"
