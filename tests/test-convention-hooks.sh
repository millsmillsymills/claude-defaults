#!/usr/bin/env bash
# Convention hooks. Hooks A (warn-merge-after-pr.sh), B
# (stop-check-clean-repo.sh), D (safety-warn.sh JSON), and F (stop-guard.sh)
# are covered here. Each
# case synthesizes the hook's stdin JSON and asserts on exit code / stdout. A
# throwaway HOME keeps marker files out of the real ~/.claude.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

fail=0
fail_msg() {
  echo "FAIL: $1" >&2
  fail=$((fail + 1))
}

TMPHOME="$(mktemp -d)"
trap 'rm -rf "$TMPHOME"' EXIT

# === Hook A: warn-merge-after-pr.sh ===
A="hooks/warn-merge-after-pr.sh"
A_RC=0
# All temp files/dirs below live under $TMPHOME so the single trap cleans them.
_a_out="$(mktemp "$TMPHOME/a_out.XXXXXX")"

# run_a cmd sid — runs the hook, sets A_RC in the current shell, writes output
# to $_a_out. Read output from that file instead of via command substitution so
# A_RC propagates to the parent (command substitution creates a subshell).
run_a() {
  jq -nc --arg c "$1" --arg s "$2" \
    '{tool_name:"Bash",tool_input:{command:$c},session_id:$s}' |
    HOME="$TMPHOME" bash "$A" >"$_a_out" 2>/dev/null
  A_RC=$?
}

# create sets a per-session marker, exits 0, emits nothing.
run_a 'gh pr create -t x -b y' 'S1'
[ "$A_RC" = 0 ] || fail_msg "A: create did not exit 0"
[ ! -s "$_a_out" ] || fail_msg "A: create should emit no advisory"
[ -f "$TMPHOME/.claude/state/pr-created-S1" ] || fail_msg "A: create did not set marker"

# merge in the same session emits additionalContext, still exits 0.
run_a 'gh pr merge 12 --squash' 'S1'
[ "$A_RC" = 0 ] || fail_msg "A: merge did not exit 0"
jq -e '.hookSpecificOutput.additionalContext' "$_a_out" >/dev/null 2>&1 ||
  fail_msg "A: merge with marker did not emit additionalContext"

# merge in a fresh session (no marker) is silent.
run_a 'gh pr merge 12 --squash' 'S2'
[ "$A_RC" = 0 ] || fail_msg "A: merge no-marker did not exit 0"
[ ! -s "$_a_out" ] || fail_msg "A: merge without marker should be silent"

# `gh pr create` inside a quoted literal must not set a marker. Trailing args
# after `create` keep the regex from self-rejecting, so scrubbing is the only
# thing preventing a false-positive marker here.
run_a 'echo "gh pr create -t foo"' 'S4'
[ -f "$TMPHOME/.claude/state/pr-created-S4" ] && fail_msg "A: quoted create set a marker"

# A path-traversal session_id must be sanitized: the marker stays inside the
# state dir (unsafe chars -> _) and nothing escapes to a parent directory.
run_a 'gh pr create -t x -b y' '../evil'
[ -f "$TMPHOME/.claude/state/pr-created-___evil" ] || fail_msg "A: did not sanitize sid into state dir"
[ ! -e "$TMPHOME/.claude/evil" ] || fail_msg "A: unsanitized sid escaped state dir"

# Conservative stance: an unquoted `gh pr merge` literal still triggers the
# advisory once a marker exists -- the scrubber only strips quoted strings, and
# the hook prefers warning too often to missing a real merge.
run_a 'gh pr create -t x -b y' 'S5'
run_a 'echo gh pr merge' 'S5'
jq -e '.hookSpecificOutput.additionalContext' "$_a_out" >/dev/null 2>&1 ||
  fail_msg "A: unquoted merge literal with marker should still warn (conservative)"

# === Hook B: stop-check-clean-repo.sh ===
B="hooks/stop-check-clean-repo.sh"

mk_repo() { # -> echoes a fresh repo path with one commit
  local r
  r="$(mktemp -d "$TMPHOME/repo.XXXXXX")"
  git -C "$r" init -q
  git -C "$r" config user.email t@example.com
  git -C "$r" config user.name tester
  echo one >"$r/file"
  git -C "$r" add file
  git -C "$r" commit -qm init
  printf '%s' "$r"
}

mk_transcript() { # tool_name -> echoes a transcript path containing one tool_use
  local t
  t="$(mktemp "$TMPHOME/tr.XXXXXX")"
  printf '%s\n' "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"$1\"}]}}" >"$t"
  printf '%s' "$t"
}

run_b() { # cwd sid transcript -> echoes exit code
  jq -nc --arg c "$1" --arg s "$2" --arg t "$3" \
    '{cwd:$c,session_id:$s,transcript_path:$t,hook_event_name:"Stop"}' |
    HOME="$TMPHOME" bash "$B" >/dev/null 2>&1
  echo $?
}

# dirty tree + a mutating-tool transcript -> nudge once (exit 2), then exit 0.
repo="$(mk_repo)"
echo two >>"$repo/file" # make it dirty
tr_edit="$(mk_transcript Edit)"
[ "$(run_b "$repo" B1 "$tr_edit")" = 2 ] || fail_msg "B: dirty+Edit should nudge (exit 2)"
[ "$(run_b "$repo" B1 "$tr_edit")" = 0 ] || fail_msg "B: second call same session should allow stop (exit 0)"

# dirty+Edit while a background agent runs -> no nudge and the marker is not spent.
jq -nc --arg c "$repo" --arg t "$tr_edit" \
  '{cwd:$c,session_id:"B5",transcript_path:$t,hook_event_name:"Stop",
    background_tasks:[{id:"a",type:"subagent",status:"running"}]}' |
  HOME="$TMPHOME" bash "$B" >/dev/null 2>&1 || fail_msg "B: running agent should defer the nudge"
[ ! -e "$TMPHOME/.claude/state/clean-nudged-B5" ] || fail_msg "B: deferred nudge spent its marker"
[ "$(run_b "$repo" B5 "$tr_edit")" = 2 ] || fail_msg "B: nudge did not fire after the agent finished"

# dirty+Edit inside a hunt-leg leg -> no nudge and the marker is not spent.
jq -nc --arg c "$repo" --arg t "$tr_edit" \
  '{cwd:$c,session_id:"B6",transcript_path:$t,hook_event_name:"Stop"}' |
  HUNT_LEG=1 HOME="$TMPHOME" bash "$B" >/dev/null 2>&1 || fail_msg "B: hunt leg should not be nudged"
[ ! -e "$TMPHOME/.claude/state/clean-nudged-B6" ] || fail_msg "B: hunt leg spent its marker"

# clean tree -> no nudge.
git -C "$repo" commit -qam two
[ "$(run_b "$repo" B2 "$tr_edit")" = 0 ] || fail_msg "B: clean tree should not nudge"

# dirty tree but read-only transcript (no mutating tool) -> no nudge.
echo three >>"$repo/file"
tr_read="$(mk_transcript Read)"
[ "$(run_b "$repo" B3 "$tr_read")" = 0 ] || fail_msg "B: dirty+read-only should not nudge"

# non-repo cwd -> no nudge.
nonrepo="$(mktemp -d "$TMPHOME/nonrepo.XXXXXX")"
[ "$(run_b "$nonrepo" B4 "$tr_edit")" = 0 ] || fail_msg "B: non-repo cwd should not nudge"

# === Hook C: cleanup-session-markers.sh removes this session's markers ===
C="hooks/cleanup-session-markers.sh"

run_c() { # sid -> runs the SessionEnd cleanup hook
  jq -nc --arg s "$1" '{session_id:$s,hook_event_name:"SessionEnd"}' |
    HOME="$TMPHOME" bash "$C" >/dev/null 2>&1
}

# Seed markers for two sessions; cleanup of C1 removes only C1's markers.
: >"$TMPHOME/.claude/state/pr-created-C1"
: >"$TMPHOME/.claude/state/clean-nudged-C1"
: >"$TMPHOME/.claude/state/stop-reprompts-C1"
: >"$TMPHOME/.claude/state/pr-created-C2"
run_c C1
[ ! -e "$TMPHOME/.claude/state/stop-reprompts-C1" ] || fail_msg "C: did not remove stop-reprompts marker"
[ ! -e "$TMPHOME/.claude/state/pr-created-C1" ] || fail_msg "C: did not remove pr-created marker"
[ ! -e "$TMPHOME/.claude/state/clean-nudged-C1" ] || fail_msg "C: did not remove clean-nudged marker"
[ -e "$TMPHOME/.claude/state/pr-created-C2" ] || fail_msg "C: removed another session's marker"

# === Hook D: safety-warn.sh now emits JSON additionalContext (not stderr) ===
D="hooks/safety-warn.sh"

run_d() { # file_path -> stdout
  jq -nc --arg f "$1" '{tool_name:"Write",tool_input:{file_path:$f}}' | bash "$D"
}

out=$(run_d '/tmp/project/.env')
printf '%s' "$out" | jq -e '.hookSpecificOutput.additionalContext' >/dev/null 2>&1 ||
  fail_msg "D: sensitive path did not emit additionalContext"

out=$(run_d '/tmp/project/notes.txt')
[ -z "$out" ] || fail_msg "D: benign path should emit nothing"

# === Hook E: enforce-session-worktree.sh -- peer-session worktree guard ===
E="hooks/enforce-session-worktree.sh"
_e_out="$(mktemp "$TMPHOME/e_out.XXXXXX")"

# Exercise main checkouts whose own path contains a worktrees component.
E_REPO="$TMPHOME/worktrees/main repo"
git init -q "$E_REPO" 2>/dev/null

run_e() { # mode sid cwd [output]
  jq -nc --arg s "$2" --arg d "$3" '{session_id:$s, cwd:$d}' |
    HOME="$TMPHOME" bash "$E" "$1" >"${4:-$_e_out}" 2>/dev/null
}

e_marker() { find "$TMPHOME/.claude/state" -name 'worktree-owner-*' 2>/dev/null | head -1; }

check_e_unreadable() {
  local marker="$1" checkout="$2" mode
  cp "$marker" "$TMPHOME/original" || fail_msg "E: could not save the owner marker"
  chmod 000 "$marker" || fail_msg "E: could not restrict the owner marker"
  [ -w "${marker%/*}" ] || fail_msg "E: state directory must be writable"
  if cat "$marker" >/dev/null 2>&1; then
    fail_msg "E: could still read the mode 000 marker"
  fi
  for mode in start end; do
    run_e "$mode" E2 "$checkout" || fail_msg "E: peer $mode failed on unreadable marker"
    [ -n "$(find "$marker" -type f -perm 000 -print 2>/dev/null)" ] ||
      fail_msg "E: peer $mode removed the marker or changed mode 000"
  done
  chmod 600 "$marker" || fail_msg "E: could not restore marker permissions"
  cmp -s "$TMPHOME/original" "$marker" || fail_msg "E: peer changed the unreadable marker"
}

# First session claims the marker silently.
run_e start E1 "$E_REPO"
[ -n "$(e_marker)" ] || fail_msg "E: first session did not claim owner marker"
[ ! -s "$_e_out" ] || fail_msg "E: first session should emit nothing"

# Same session again: silent reclaim, no advisory.
run_e start E1 "$E_REPO"
[ ! -s "$_e_out" ] || fail_msg "E: owner re-start should emit nothing"

check_e_peer() {
  run_e start "$1" "$2" || fail_msg "E: $1 start failed"
  jq -se 'length == 1 and .[0].hookSpecificOutput.hookEventName == "SessionStart" and
    (.[0].hookSpecificOutput.additionalContext |
      contains("peer_worktree.py") and contains(".worktrees/") and
      (contains("worktree add ../") or contains("EnterWorktree") | not))' "$_e_out" >/dev/null ||
    fail_msg "E: $1 should receive one advisory with the checked launcher"
  run_e end "$1" "$2" || fail_msg "E: $1 end failed"
}

check_e_sweep() {
  local marker="$1" other="$2" expired="$TMPHOME/.claude/state/worktree-owner-expired"
  cp "$marker" "$TMPHOME/fresh" || fail_msg "E: could not save the fresh claim"
  printf 'expired 1\n' >"$expired" || fail_msg "E: could not seed an expired claim"
  touch -t 200001010000 "$expired" || fail_msg "E: could not age the expired claim"

  run_e start E3 "$other" || fail_msg "E: start in the other checkout failed"
  [ ! -s "$_e_out" ] || fail_msg "E: the other checkout should start silently"
  grep -q '^E3 ' "$TMPHOME/.claude/state"/worktree-owner-* ||
    fail_msg "E: the other checkout has no owner"
  [ ! -e "$expired" ] || fail_msg "E: sweep kept an expired claim"
  cmp -s "$TMPHOME/fresh" "$marker" || fail_msg "E: sweep lost the fresh claim"

  check_e_peer E2 "$E_REPO"
  run_e end E3 "$other" || fail_msg "E: end in the other checkout failed"
  cmp -s "$TMPHOME/fresh" "$marker" || fail_msg "E: peer changed the fresh claim"
  run_e end E1 "$E_REPO" || fail_msg "E: owner end failed"
  [ -z "$(e_marker)" ] || fail_msg "E: end did not release owner marker"
}

e_claim=$(e_marker)
e_other="$TMPHOME/other repo"
git init -q "$e_other" || fail_msg "E: could not create another checkout"
touch -t 200001010000 "$e_claim" || fail_msg "E: could not age the owner marker"
check_e_sweep "$e_claim" "$e_other"

if [ "$EUID" -ne 0 ]; then
  run_e start E1 "$E_REPO" || fail_msg "E: could not claim the checkout again"
  check_e_unreadable "$e_claim" "$E_REPO"
  touch -t 200001010000 "$e_claim" || fail_msg "E: could not age the owner marker"
  check_e_unreadable "$e_claim" "$E_REPO"
  e_old="$TMPHOME/.claude/state/worktree-owner-abandoned"
  printf 'abandoned 1\n' >"$e_old" || fail_msg "E: could not seed an expired marker"
  touch -t 200001010000 "$e_old" || fail_msg "E: could not age the abandoned marker"
  check_e_unreadable "$e_claim" "$e_other"
  [ ! -e "$e_old" ] || fail_msg "E: sweep left an abandoned checkout's marker"
  check_e_sweep "$e_claim" "$e_other"
else
  echo "SKIP: unreadable owner marker requires a non-root user"
fi

# After release the next session claims cleanly and silently.
run_e start E2 "$E_REPO"
[ ! -s "$_e_out" ] || fail_msg "E: post-release claim should emit nothing"
run_e end E2 "$E_REPO"

check_e_claim() {
  run_e start "$1" "$2" || fail_msg "E: $1 start failed"
  [ ! -s "$_e_out" ] || fail_msg "E: $1 should claim silently"
  grep -qs "^$1 " "$TMPHOME/.claude/state"/worktree-owner-* ||
    fail_msg "E: $1 has no owner marker"
}

check_e_distinct() {
  local first="$1" second="$2" marker
  git init -q "$first" || fail_msg "E: could not create the first checkout"
  git init -q "$second" || fail_msg "E: could not create the second checkout"
  check_e_claim Alpha "$first"
  marker=$(e_marker)
  check_e_claim Bravo "$second"
  check_e_peer PeerA "$first"
  check_e_peer PeerB "$second"
  run_e end Alpha "$first" || fail_msg "E: Alpha end failed"
  [ ! -e "$marker" ] || fail_msg "E: Alpha kept its marker"
  grep -qs '^Bravo ' "$(e_marker)" || fail_msg "E: Alpha released Bravo's claim"
  run_e end Bravo "$second" || fail_msg "E: Bravo end failed"
  [ -z "$(e_marker)" ] || fail_msg "E: Bravo kept its marker"
}

e_dot="$TMPHOME/shared.one"
e_under="$TMPHOME/shared_one"
check_e_distinct "$e_dot" "$e_under"
ln -s "$e_dot" "$TMPHOME/alias" || fail_msg "E: could not link the checkout"
check_e_claim Alpha "$e_dot"
check_e_peer PeerA "$TMPHOME/alias"
run_e end Alpha "$e_dot" || fail_msg "E: Alpha end failed"

if [ "$EUID" -ne 0 ]; then
  check_e_claim Alpha "$e_dot"
  e_alpha=$(e_marker)
  cp "$e_alpha" "$TMPHOME/alpha" || fail_msg "E: could not save Alpha's claim"
  chmod 000 "$e_alpha" || fail_msg "E: could not restrict Alpha's marker"
  check_e_claim Bravo "$e_under"
  check_e_peer PeerB "$e_under"
  run_e end Bravo "$e_under" || fail_msg "E: Bravo end failed"
  [ -z "$(find "$TMPHOME/.claude/state" -name 'worktree-owner-*' ! -name "${e_alpha##*/}")" ] ||
    fail_msg "E: Bravo kept its marker while Alpha's marker was unreadable"
  [ ! -r "$e_alpha" ] || fail_msg "E: Bravo changed Alpha's permissions"
  chmod 600 "$e_alpha" || fail_msg "E: could not restore Alpha's marker"
  cmp -s "$TMPHOME/alpha" "$e_alpha" || fail_msg "E: Bravo changed Alpha's claim"
  run_e end Alpha "$e_dot" || fail_msg "E: Alpha end failed"
  [ -z "$(e_marker)" ] || fail_msg "E: a marker survived both releases"
fi

check_e_distinct "$TMPHOME/plain" "$TMPHOME/plain"$'\n'
e_deep="$TMPHOME/$(printf '%0240d' 0)"
check_e_distinct "$e_deep/a" "$e_deep/b"

check_e_release() {
  local marker="$2" owner="$3" other="$4"
  cp "$marker" "$TMPHOME/claimed" || fail_msg "E: $1 could not save the marker"
  run_e end "$other" "$E_REPO" || fail_msg "E: $1 peer end failed"
  cmp -s "$TMPHOME/claimed" "$marker" || fail_msg "E: $1 peer changed the owner marker"
  run_e end "$owner" "$E_REPO" || fail_msg "E: $1 owner end failed"
  [ -z "$(e_marker)" ] || fail_msg "E: $1 owner did not release the marker"
}

check_e_owner() {
  local marker="$2" owner other
  owner=$(cut -d' ' -f1 "$marker")
  case "$owner" in
  E4) other=E5 ;;
  E5) other=E4 ;;
  *)
    fail_msg "E: $1 starts left no valid owner"
    return
    ;;
  esac
  [ ! -s "$TMPHOME/$owner" ] || fail_msg "E: $1 owner received output"
  jq -se 'length == 1 and (.[0].hookSpecificOutput |
    .hookEventName == "SessionStart" and (.additionalContext | contains("peer_worktree.py")))' \
    "$TMPHOME/$other" >/dev/null || fail_msg "E: $1 peer should receive one advisory"

  check_e_release "$1" "$marker" "$owner" "$other"
}

check_e_pair() {
  local first
  run_e start E4 "$E_REPO" "$TMPHOME/E4" &
  first=$!
  run_e start E5 "$E_REPO" "$TMPHOME/E5" || fail_msg "E: $1 start failed"
  wait "$first" || fail_msg "E: $1 background start failed"
  check_e_owner "$1" "$(e_marker)"
}

check_e_pair unclaimed
run_e start old "$E_REPO"
: >"$(e_marker)" || fail_msg "E: could not empty the marker"
check_e_pair empty
run_e start old "$E_REPO"
printf 'old 1\n' >"$(e_marker)" || fail_msg "E: could not expire the marker"
check_e_pair expired

# Outside a git repo: no marker, no output.
run_e start E3 "$TMPHOME"
[ -z "$(e_marker)" ] || fail_msg "E: non-repo cwd should not claim a marker"
[ ! -s "$_e_out" ] || fail_msg "E: non-repo cwd should emit nothing"

HOME="$TMPHOME" python3 tests/test_peer_worktree.py ||
  fail_msg "E: peer worktree launcher"

# === Hook F: stop-guard.sh -- re-prompt cap and background-agent wait ===
F="hooks/stop-guard.sh"
_f_out="$(mktemp "$TMPHOME/f_out.XXXXXX")"

run_f() { # sid stop_hook_active background_tasks_json
  jq -nc --arg s "$1" --argjson a "$2" --argjson b "$3" \
    '{session_id:$s,hook_event_name:"Stop",stop_hook_active:$a,background_tasks:$b}' |
    HOME="$TMPHOME" bash "$F" >"$_f_out" 2>/dev/null ||
    fail_msg "F: hook exited non-zero"
}
f_stops() { jq -e '.continue == false' "$_f_out" >/dev/null 2>&1; }

# A fresh stop and the first three re-prompts pass through; the fourth ends it.
run_f F1 false '[]'
f_stops && fail_msg "F: first stop should not end the turn"
for i in 1 2 3; do
  run_f F1 true '[]'
  f_stops && fail_msg "F: re-prompt $i of 4 should not end the turn"
done
run_f F1 true '[]'
f_stops || fail_msg "F: fourth re-prompt did not end the turn"

# A stop without stop_hook_active resets the count.
run_f F1 false '[]'
run_f F1 true '[]'
f_stops && fail_msg "F: count did not reset on a fresh stop"

# A running subagent or workflow ends the turn; a shell task or finished agent does not.
run_f F2 false '[{"id":"a","type":"subagent","status":"running"}]'
f_stops || fail_msg "F: running subagent did not end the turn"
run_f F2 false '[{"id":"w","type":"workflow","status":"pending"}]'
f_stops || fail_msg "F: pending workflow did not end the turn"
run_f F2 false '[{"id":"s","type":"shell","status":"running"}]'
f_stops && fail_msg "F: running shell task should not end the turn"
run_f F2 false '[{"id":"a","type":"subagent","status":"completed"}]'
f_stops && fail_msg "F: completed subagent should not end the turn"

# A missing background_tasks field and a corrupt counter are both tolerated.
printf 'junk\n' >"$TMPHOME/.claude/state/stop-reprompts-F3"
jq -nc '{session_id:"F3",hook_event_name:"Stop",stop_hook_active:true}' |
  HOME="$TMPHOME" bash "$F" >"$_f_out" 2>/dev/null || fail_msg "F: corrupt counter exited non-zero"
f_stops && fail_msg "F: corrupt counter should restart the count"
[ "$(cat "$TMPHOME/.claude/state/stop-reprompts-F3")" = 1 ] || fail_msg "F: corrupt counter not reset to 1"

# Only known running states defer; an unknown or capitalized terminal status runs the checks.
run_f F4 false '[{"id":"a","type":"subagent","status":"Running"}]'
f_stops || fail_msg "F: capitalized Running subagent did not end the turn"
run_f F4 false '[{"id":"a","type":"subagent","status":"Completed"}]'
f_stops && fail_msg "F: capitalized Completed subagent should not end the turn"
run_f F4 false '[{"id":"a","type":"subagent","status":"some_new_state"}]'
f_stops && fail_msg "F: unknown status should not end the turn"

# An unexpected background_tasks shape counts as no agents; it does not end the turn.
run_f F5 false '[{"id":"a","type":"subagent","status":3}]'
f_stops && fail_msg "F: numeric status should not end the turn"
run_f F5 false '{"a":{"type":"subagent","status":"running"}}'
f_stops && fail_msg "F: object-shaped background_tasks should not end the turn"
run_f F5 false '["a",7,null,{"id":"a","type":"subagent","status":"running"}]'
f_stops || fail_msg "F: running subagent beside non-object entries did not end the turn"

# Unparseable or non-object input ends the turn instead of leaving the loop unbounded.
printf 'not json' | HOME="$TMPHOME" bash "$F" >"$_f_out" 2>/dev/null
f_stops || fail_msg "F: unparseable input did not end the turn"
printf '[]' | HOME="$TMPHOME" bash "$F" >"$_f_out" 2>/dev/null
f_stops || fail_msg "F: non-object input did not end the turn"

# An unwritable counter ends a re-prompted turn but not a fresh stop.
long_sid=$(printf 'x%.0s' $(seq 1 300))
run_f "$long_sid" false '[]'
f_stops && fail_msg "F: unwritable counter on a fresh stop should not end the turn"
run_f "$long_sid" true '[]'
f_stops || fail_msg "F: unwritable counter on a re-prompt did not end the turn"

# Path characters in session_id stay inside the state dir.
run_f '../evil' false '[]'
[ -f "$TMPHOME/.claude/state/stop-reprompts-___evil" ] || fail_msg "F: did not sanitize sid into state dir"

# settings.json wires stop-guard.sh into Stop, and Stop[0].hooks[1] is the
# link-check prompt that docs/HOOKS.md names by index.
jq -e '[.hooks.Stop[].hooks[] | select(.type == "command")
        | .command | test("[ /]stop-guard\\.sh$")] | any' settings.json >/dev/null ||
  fail_msg "F: settings.json hooks.Stop does not run stop-guard.sh"
jq -e '.hooks.Stop[0].hooks[1] | .type == "prompt"
       and (.prompt | contains("links the GitHub, Linear, and Notion items"))' \
  settings.json >/dev/null ||
  fail_msg "F: settings.json hooks.Stop[0].hooks[1] is not the link-check prompt"

echo "convention-hooks: checks ran"
[ "$fail" -eq 0 ] || {
  echo "FAILED: $fail check(s)" >&2
  exit 1
}
echo "ALL CONVENTION-HOOK TESTS PASSED"
