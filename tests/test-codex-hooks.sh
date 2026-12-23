#!/usr/bin/env bash
# scripts/check-codex-hooks.py and its doctor.sh wiring: a Codex hooks.json
# that points at scripts that were never installed must fail loudly, and one
# that resolves must pass. The broken case is the shape an import from Claude
# Code leaves behind: settings.json's hook commands with ~/.claude rewritten to
# ~/.codex and no scripts copied, which Codex reports as exit 127.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

REPO_DIR="$(pwd)"
CHECK="$REPO_DIR/scripts/check-codex-hooks.py"
TEST_HOME=$(mktemp -d -t claude-defaults-codex.XXXXXX)
trap 'rm -rf "$TEST_HOME"' EXIT
export HOME="$TEST_HOME"
unset CODEX_HOME
mkdir -p "$TEST_HOME/.claude"

fail=0
fail_msg() {
  echo "FAIL: $1" >&2
  fail=$((fail + 1))
}

# Write a hooks.json holding one PreToolUse hook per argument.
write_hooks() {
  local out="$1"
  shift
  mkdir -p "$(dirname "$out")"
  jq -n '{hooks: {PreToolUse: [{matcher: "*", hooks: [$ARGS.positional[] | {type: "command", command: .}]}]}}' \
    --args "$@" >"$out"
}

run_check() {
  out=$(python3 "$CHECK" "$@" 2>&1)
  rc=$?
}

bash "$REPO_DIR/scripts/install.sh" >/dev/null 2>&1 || fail_msg "install.sh exited non-zero"
[ -x "$TEST_HOME/.claude/hooks/run-hook.sh" ] || fail_msg "install.sh did not install run-hook.sh"

# No Codex hooks file: nothing to check, not a failure.
run_check
[ "$rc" = 0 ] || fail_msg "no hooks file: exit $rc, want 0"
<<<"$out" grep -q "no Codex hooks file" || fail_msg "no hooks file: missing 'no Codex hooks file' line"

# The broken import: every $HOME/.claude/hooks command rewritten to an absolute
# ~/.codex path, plus the log-tool-calls pair older installs carried, with an
# empty ~/.codex/hooks directory.
mkdir -p "$TEST_HOME/.codex/hooks"
jq --arg home "$TEST_HOME" '
  (.. | objects | select(has("command")) | .command) |= gsub("\\$HOME/\\.claude/"; $home + "/.codex/")
  | .hooks.PreToolUse += [{matcher: "*", hooks: [{type: "command", command: ($home + "/.codex/hooks/run-hook.sh log-tool-calls.sh pre")}]}]
  | .hooks.PostToolUse += [{matcher: "*", hooks: [{type: "command", command: ($home + "/.codex/hooks/run-hook.sh log-tool-calls.sh post")}]}]
  | {hooks: .hooks}
' "$REPO_DIR/settings.json" >"$TEST_HOME/.codex/hooks.json" || fail_msg "could not build the broken import fixture"
want=$(jq '[.. | objects | select(has("command")) | .command | select(test("/\\.codex/hooks/"))] | length' "$TEST_HOME/.codex/hooks.json")
[ "$want" -ge 3 ] || fail_msg "broken import fixture holds only $want rewritten commands"

# Control: this is the failure Codex reports. One of these commands, run the way
# Codex runs it, exits 127.
first=$(jq -r '[.. | objects | select(has("command")) | .command | select(test("/\\.codex/hooks/"))][0]' "$TEST_HOME/.codex/hooks.json")
echo '{}' | /bin/sh -c "$first" >/dev/null 2>&1
sh_rc=$?
[ "$sh_rc" = 127 ] || fail_msg "control: broken command exited $sh_rc under sh, want 127"

cp "$TEST_HOME/.codex/hooks.json" "$TEST_HOME/broken.json"
run_check
[ "$rc" = 1 ] || fail_msg "broken import: exit $rc, want 1"
got=$(<<<"$out" grep -c '^  FAIL')
[ "$got" = "$want" ] || fail_msg "broken import: $got FAIL lines, want $want"
<<<"$out" grep -q "script does not exist: $TEST_HOME/.codex/hooks/run-hook.sh (an installed copy exists at $TEST_HOME/.claude/hooks/run-hook.sh)" ||
  fail_msg "broken import: FAIL line does not name the missing script and the installed copy"
<<<"$out" grep -q "exit 127" || fail_msg "broken import: summary does not mention exit 127"

# doctor.sh reports it, exits non-zero, and does not touch ~/.codex.
dout=$(bash "$REPO_DIR/scripts/doctor.sh" 2>&1)
drc=$?
[ "$drc" != 0 ] || fail_msg "doctor: exited 0 with broken Codex hooks"
<<<"$dout" grep -q -- "--- Codex hooks ---" || fail_msg "doctor: no Codex hooks section"
<<<"$dout" grep -q "doctor: Codex hooks point at scripts that do not run" || fail_msg "doctor: no closing Codex failure line"
cmp -s "$TEST_HOME/broken.json" "$TEST_HOME/.codex/hooks.json" || fail_msg "doctor: changed ~/.codex/hooks.json"
[ -z "$(ls -A "$TEST_HOME/.codex/hooks")" ] || fail_msg "doctor: wrote into ~/.codex/hooks"

# --quick (Claude's startup path) skips the Codex check and still exits 0.
qout=$(bash "$REPO_DIR/scripts/doctor.sh" --quick 2>&1)
qrc=$?
[ "$qrc" = 0 ] || fail_msg "doctor --quick: exit $qrc with broken Codex hooks, want 0"
<<<"$qout" grep -q "Codex hooks" && fail_msg "doctor --quick: ran the Codex check"

# The same hooks pointed at the installed ~/.claude copies resolve (the repo
# still ships log-tool-calls.sh, so run-hook.sh finds it beside itself).
jq '(.. | objects | select(has("command")) | .command) |= gsub("/\\.codex/hooks/"; "/.claude/hooks/")' \
  "$TEST_HOME/broken.json" >"$TEST_HOME/.codex/hooks.json"
run_check
[ "$rc" = 0 ] || fail_msg "repointed: exit $rc, want 0: $out"
<<<"$out" grep -q "OK: every checked Codex hook command resolves" || fail_msg "repointed: no OK line"
<<<"$out" grep -q "NOTE: these Codex hooks go through run-hook.sh" || fail_msg "repointed: no note about ~/.claude"
dout=$(bash "$REPO_DIR/scripts/doctor.sh" 2>&1) || fail_msg "doctor: exited non-zero with working Codex hooks: $dout"

# A copied (not linked) run-hook.sh in ~/.codex/hooks still finds hooks in
# ~/.claude/hooks, which is where it looks first.
cp "$TEST_HOME/.claude/hooks/run-hook.sh" "$TEST_HOME/.codex/hooks/run-hook.sh"
write_hooks "$TEST_HOME/.codex/hooks.json" "$TEST_HOME/.codex/hooks/run-hook.sh safety-block.py"
run_check
[ "$rc" = 0 ] || fail_msg "copied run-hook.sh: exit $rc, want 0: $out"
rm -f "$TEST_HOME/.codex/hooks/run-hook.sh"

# Single-case table: command, expected exit, expected text.
mkdir -p "$TEST_HOME/bin"
printf '#!/bin/sh\nexit 0\n' >"$TEST_HOME/bin/runs.sh"
chmod +x "$TEST_HOME/bin/runs.sh"
printf '#!/bin/sh\nexit 0\n' >"$TEST_HOME/bin/no-x.sh"
chmod -x "$TEST_HOME/bin/no-x.sh"
case_check() {
  local cmd="$1" want_rc="$2" want_text="$3"
  write_hooks "$TEST_HOME/.codex/hooks.json" "$cmd"
  run_check
  [ "$rc" = "$want_rc" ] || fail_msg "[$cmd]: exit $rc, want $want_rc: $out"
  <<<"$out" grep -qF -- "$want_text" || fail_msg "[$cmd]: missing '$want_text': $out"
}
case_check "$TEST_HOME/bin/runs.sh" 0 "OK: every checked"
case_check "\$HOME/bin/runs.sh" 0 "OK: every checked"
# shellcheck disable=SC2088  # the literal tilde is the case under test
case_check "~/bin/runs.sh" 0 "OK: every checked"
case_check "\${CODEX_HOME}/../bin/runs.sh" 0 "OK: every checked"
case_check "$TEST_HOME/bin/no-x.sh" 1 "script is not executable"
case_check "bash $TEST_HOME/bin/no-x.sh" 0 "OK: every checked"
case_check "python3 $TEST_HOME/bin/missing.py" 1 "script does not exist: $TEST_HOME/bin/missing.py"
case_check "FOO=1 $TEST_HOME/bin/missing.sh" 1 "script does not exist"
case_check "no-such-command-xyz --flag" 1 "command not on PATH: no-such-command-xyz"
case_check "$TEST_HOME/.claude/hooks/run-hook.sh" 1 "run-hook.sh is given no hook name"
case_check "$TEST_HOME/.claude/hooks/run-hook.sh no-such-hook.sh" 1 "run-hook.sh cannot find hook no-such-hook.sh"
case_check "hooks/guard.sh" 0 "WARN [PreToolUse]: relative path"
case_check "python3 guard.py" 0 "WARN [PreToolUse]: relative path, depends on the working directory: guard.py"
case_check "bash -c 'exec $TEST_HOME/bin/missing.sh'" 1 "do not exist: $TEST_HOME/bin/missing.sh"
case_check "python3 -m some_module" 0 "SKIP [PreToolUse]: shell expression"
case_check "\"\${PLUGIN_ROOT}/hooks/session-start.sh\"" 0 "SKIP [PreToolUse]: uses a variable"
# shellcheck disable=SC2016  # the hook command is meant to stay unexpanded
case_check 'root=$(git rev-parse --show-toplevel) || exit 2; exec python3 "$root/.codex/hooks/git_guard.py"' 0 "SKIP [PreToolUse]: shell expression"
case_check "$TEST_HOME/bin/runs.sh && $TEST_HOME/bin/runs.sh" 0 "SKIP [PreToolUse]: shell expression"
case_check "$TEST_HOME/bin/runs.sh && $TEST_HOME/bin/missing.sh" 1 "shell expression names scripts that do not exist: $TEST_HOME/bin/missing.sh"
# shellcheck disable=SC2016  # the hook command is meant to stay unexpanded
case_check 'if [ -x x ]; then exec "$HOME/.codex/hooks/run-hook.sh" a.py; fi' 1 "do not exist: $TEST_HOME/.codex/hooks/run-hook.sh"

# Unreadable JSON fails rather than passing as "no hooks".
echo '{not json' >"$TEST_HOME/.codex/hooks.json"
run_check
[ "$rc" = 1 ] || fail_msg "bad JSON: exit $rc, want 1"
<<<"$out" grep -q "FAIL: cannot read" || fail_msg "bad JSON: no 'cannot read' line"

# A JSON document that is not an object, or whose "hooks" is not a table, fails.
echo '[]' >"$TEST_HOME/.codex/hooks.json"
run_check
[ "$rc" = 1 ] || fail_msg "array JSON: exit $rc, want 1"
<<<"$out" grep -q "top level is not an object" || fail_msg "array JSON: no 'not an object' line: $out"
echo '{"hooks": []}' >"$TEST_HOME/.codex/hooks.json"
run_check
[ "$rc" = 1 ] || fail_msg "hooks list: exit $rc, want 1"
rm -f "$TEST_HOME/.codex/hooks.json"

# Inline [hooks] in config.toml are checked too; other tables with a command
# key (an MCP server) are not hooks and are left alone.
cat >"$TEST_HOME/.codex/config.toml" <<TOML
[mcp_servers.example]
command = "no-such-mcp-server-xyz"

[[hooks.PreToolUse]]
matcher = "^Bash\$"

[[hooks.PreToolUse.hooks]]
type = "command"
command = "$TEST_HOME/.codex/hooks/missing-guard.sh"
TOML
run_check
[ "$rc" = 1 ] || fail_msg "config.toml: exit $rc, want 1: $out"
<<<"$out" grep -qF "FAIL [PreToolUse]: script does not exist: $TEST_HOME/.codex/hooks/missing-guard.sh" ||
  fail_msg "config.toml: missing hook not reported: $out"
<<<"$out" grep -q "no-such-mcp-server-xyz" && fail_msg "config.toml: MCP server command checked as a hook: $out"
<<<"$out" grep -q "(1 command hooks)" || fail_msg "config.toml: want exactly 1 command hook: $out"

# config.toml and hooks.json are both read when both exist.
write_hooks "$TEST_HOME/.codex/hooks.json" "$TEST_HOME/bin/runs.sh"
run_check
[ "$rc" = 1 ] || fail_msg "both files: exit $rc, want 1: $out"
[ "$(<<<"$out" grep -c '^  file: ')" = 2 ] || fail_msg "both files: want 2 file lines: $out"
rm -f "$TEST_HOME/.codex/hooks.json"

# Unreadable TOML fails, and --file reads a .toml path as TOML.
echo '[hooks' >"$TEST_HOME/.codex/config.toml"
run_check
[ "$rc" = 1 ] || fail_msg "bad TOML: exit $rc, want 1"
<<<"$out" grep -q "FAIL: cannot read .*config.toml" || fail_msg "bad TOML: no 'cannot read' line: $out"
run_check --file "$TEST_HOME/.codex/config.toml"
[ "$rc" = 1 ] || fail_msg "--file bad TOML: exit $rc, want 1"
rm -f "$TEST_HOME/.codex/config.toml"

# CODEX_HOME moves the file the check reads; --file overrides both.
mkdir -p "$TEST_HOME/alt"
write_hooks "$TEST_HOME/alt/hooks.json" "$TEST_HOME/alt/missing.sh"
out=$(CODEX_HOME="$TEST_HOME/alt" python3 "$CHECK" 2>&1)
rc=$?
[ "$rc" = 1 ] || fail_msg "CODEX_HOME: exit $rc, want 1"
<<<"$out" grep -q "file: $TEST_HOME/alt/hooks.json" || fail_msg "CODEX_HOME: did not read \$CODEX_HOME/hooks.json"
run_check --file "$TEST_HOME/alt/hooks.json"
[ "$rc" = 1 ] || fail_msg "--file: exit $rc, want 1"

if [ "$fail" -eq 0 ]; then
  echo "test-codex-hooks: PASS"
else
  echo "test-codex-hooks: $fail FAILURE(S)"
  exit 1
fi
