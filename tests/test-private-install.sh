#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.." || exit 1
source tests/managed-hooks.sh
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
        {"type":"command","command":"$HOME/.claude/hooks/run-hook.sh gate-public-review.sh",
         "timeout":23},
        {"type":"command","command":"$HOME/.claude/hooks/run-hook.sh block-rm-rf.sh"},
        {"type":"command","command":"echo $HOME/.claude/hooks/run-hook.sh log-tool-calls.sh pre"},
        {"type":"command","command":"$HOME/.claude/hooks/custom-last.py"}
      ]},
      {"matcher":"Read","hooks":[
        {"type":"command","command":"$HOME/.claude/hooks/run-hook.sh safety-block.py"},
        {"type":"command","command":"$HOME/.claude/hooks/run-hook.sh gate-public-review.sh"}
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
check_managed_hooks merged "$f"
jq -e '
  .hooks.PreToolUse[0].matcher == "Bash" and
  .hooks.PreToolUse[0].hooks == [
    {type:"command", command:"$HOME/.claude/hooks/custom-first.py"},
    {type:"command", command:"$HOME/.claude/hooks/run-hook.sh safety-block.py", timeout:17},
    {type:"command", command:"$HOME/.claude/hooks/run-hook.sh gate-public-review.sh", timeout:23},
    {type:"command", command:"echo $HOME/.claude/hooks/run-hook.sh log-tool-calls.sh pre"},
    {type:"command", command:"$HOME/.claude/hooks/custom-last.py"}
  ] and
  .hooks.PreToolUse[1].matcher == "Read" and
  .hooks.PreToolUse[1].hooks == [
    {type:"command", command:"$HOME/.claude/hooks/run-hook.sh safety-block.py"},
    {type:"command", command:"$HOME/.claude/hooks/run-hook.sh gate-public-review.sh"}
  ] and
  ([.hooks.PreToolUse[].hooks[] | select(.type == "command" and
    .command == "$HOME/.claude/hooks/run-hook.sh block-rm-rf.py")] | length == 1)' "$f" >/dev/null
jq -e '
  [.hooks.SessionEnd[].hooks[].command | select(. == "$HOME/.claude/hooks/custom-cleanup.sh")]
  | length == 1' "$f" >/dev/null
if jq -r '.hooks.SessionEnd[].hooks[].command' "$f" | grep -q 'log-rotate.sh'; then
  echo "retired payload rotation remains active" >&2
  exit 1
fi
cp "$f" "$scratch/first"
bash "$root/scripts/install.sh" settings >"$scratch/again"
check_managed_hooks merged "$f"
cmp -s "$f" "$scratch/first"
grep -q 'already up to date' "$scratch/again"

expect_rejection() {
  local stage="$1" rule="$2" input="$3" label="$4" output
  if output=$(check_managed_hooks "$stage" "$input" 2>&1) ||
    [ "$output" != "FAIL $stage managed hooks: $rule" ]; then
    echo "FAIL $stage managed hooks: $label control" >&2
    exit 1
  fi
}

check_gate_change() {
  local label="$1" edit="$2" stage input
  for stage in template merged; do
    input=settings.json
    if [ "$stage" = merged ]; then input="$f"; fi
    jq '
      def gate: .hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[] |
        select(. == {type:"command",
                     command:"$HOME/.claude/hooks/run-hook.sh gate-public-review.sh"});
    '"$edit" "$input" >"$scratch/changed"
    expect_rejection "$stage" "public review" "$scratch/changed" "$label"
  done
}

check_gate_change missing 'del(gate)'
check_gate_change event '.hooks.PostToolUse += [{matcher:"Bash", hooks:[gate]}] | del(gate)'
check_gate_change matcher '.hooks.PreToolUse += [{matcher:"Read", hooks:[gate]}] | del(gate)'
check_gate_change duplicate '.hooks.PreToolUse += [{matcher:"Bash", hooks:[gate]}]'
check_gate_change argument 'gate.command += " SYNTHETIC_PRIVATE_ARGUMENT"'
check_gate_change wrapper 'gate.command |= sub("run-hook"; "other-wrapper")'
check_gate_change condition 'gate.if = "Bash(echo *)"'
check_gate_change option 'gate.timeout = 31'

expect_rejection template "unexpected registration" "$f" "extra handlers"
jq '.hooks.Stop[0].matcher = "*"' "$f" >"$scratch/changed"
check_managed_hooks merged "$scratch/changed"
jq '.hooks.Stop[0].hooks[0].prompt += " changed"' "$f" >"$scratch/changed"
expect_rejection merged "completion check" "$scratch/changed" "prompt"

for invalid in '' '{"SYNTHETIC_PRIVATE_VALUE":' '{}' '{"hooks":[]}'; do
  printf '%s' "$invalid" >"$scratch/changed"
  expect_rejection merged "invalid input" "$scratch/changed" "invalid settings"
done
for invalid in +23 023 NaN Infinity -Infinity; do
  jq -c . "$f" | sed "s/\"timeout\":23/\"timeout\":$invalid/" >"$scratch/changed"
  expect_rejection merged "invalid input" "$scratch/changed" "malformed number"
  expect_rejection template "invalid input" "$scratch/changed" "malformed number"
done
{
  printf '{"SYNTHETIC_PRIVATE_VALUE":"\377",'
  tail -c +2 "$f"
} >"$scratch/changed"
expect_rejection merged "invalid input" "$scratch/changed" "invalid UTF-8"
expect_rejection template "invalid input" "$scratch/changed" "invalid UTF-8"
cat settings.json "$f" >"$scratch/changed"
expect_rejection merged "invalid input" "$scratch/changed" "multiple documents"
jq '.hooks.Stop[0].hooks |= (to_entries | map(.key |= tostring) | from_entries)' \
  "$f" >"$scratch/changed"
expect_rejection merged "invalid input" "$scratch/changed" "malformed group"
jq '.hooks.Stop[0].matcher = false' "$f" >"$scratch/changed"
expect_rejection merged "invalid input" "$scratch/changed" "invalid matcher"

jq '.disableAllHooks = true' "$f" >"$scratch/disabled"
cp "$scratch/disabled" "$f"
bash "$root/scripts/install.sh" settings >/dev/null
expect_rejection merged "disabled" "$f" "user disable"
cmp -s "$f" "$scratch/disabled"

echo "test-private-install: PASS"
