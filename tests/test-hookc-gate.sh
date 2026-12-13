#!/usr/bin/env bash
# hookc gate in front of secret-exposure-guard.py (hooks/lib/hookc.toml).
#
# hookc skips the guard when no trigger matches, so a trigger list narrower
# than the guard's rules is a silent bypass. This replays the guard's own
# CASES and PATH_CASES through the exact settings.json commands, with hookc
# present and with it absent, and fails on any byte of difference from
# running the guard through run-hook.sh without hookc.
#
# hookc is optional. Set HOOKC to a built binary (CI builds the pinned
# commit); without one, only the no-hookc fallback is checked.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
REPO="$PWD"

fail=0
fail_msg() {
  echo "FAIL: $1" >&2
  fail=$((fail + 1))
}

TEST_HOME=$(mktemp -d -t claude-hookc-test.XXXXXX)
trap 'rm -rf "$TEST_HOME"' EXIT
mkdir -p "$TEST_HOME/.local/bin"
HOME="$TEST_HOME" bash scripts/install.sh settings hooks >/dev/null 2>&1 ||
  fail_msg "install into the test home failed"

hookc_bin="${HOOKC:-}"
if [ -n "$hookc_bin" ]; then
  [ -x "$hookc_bin" ] || fail_msg "HOOKC=$hookc_bin is not executable"
  "$hookc_bin" check -c hooks/lib/hookc.toml >/dev/null ||
    fail_msg "hookc check rejected hooks/lib/hookc.toml"
  cp "$hookc_bin" "$TEST_HOME/.local/bin/hookc"
else
  echo "  hookc not provided (HOOKC unset): checking the no-hookc fallback only"
fi

python3 -I - "$REPO" "$TEST_HOME" <<'PY' || fail_msg "gate replay differs from the guard"
import importlib.util, json, os, subprocess, sys

repo, home = sys.argv[1:3]
spec = importlib.util.spec_from_file_location(
    "guard", os.path.join(repo, "hooks/secret-exposure-guard.py")
)
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)

settings = json.load(open(os.path.join(home, ".claude/settings.json")))
cmds = {}
for group in settings["hooks"]["PreToolUse"]:
    for h in group["hooks"]:
        if "secret-exposure-guard" in h.get("command", ""):
            for tool in group["matcher"].split("|"):
                cmds[tool] = h["command"]
for tool in ("Bash", "Read", "Edit", "NotebookEdit"):
    if tool not in cmds:
        sys.exit(f"settings.json wires no secret-exposure-guard for {tool}")

env = {"PATH": "/usr/bin:/bin", "HOME": home}
# The reference is the guard as installed without hookc: run-hook.sh, so
# whatever the dispatcher adds (logging, fail-closed checks) is compared too.
direct = [os.path.join(home, ".claude/hooks/run-hook.sh"), "secret-exposure-guard.py"]


def payload(tool, tool_input):
    return json.dumps(
        {"hook_event_name": "PreToolUse", "session_id": "t", "cwd": "/tmp",
         "tool_name": tool, "tool_input": tool_input}
    )


cases = [("Bash", payload("Bash", {"command": c})) for c, _, _ in guard.CASES]
for tool, path, _, _ in guard.PATH_CASES:
    if tool == "NotebookEdit":
        cases.append((tool, payload(tool, {"notebook_path": path, "new_source": "x"})))
    elif tool in cmds:
        cases.append((tool, payload(tool, {"file_path": path})))
for c in ("git status", "ls -la src", "npm test"):
    cases.append(("Bash", payload("Bash", {"command": c})))
cases.append(("Bash", "not json{"))

bad = 0
for tool, stdin in cases:
    want = subprocess.run(direct, input=stdin, capture_output=True, text=True, env=env)
    got = subprocess.run(
        ["/bin/sh", "-c", cmds[tool]], input=stdin, capture_output=True, text=True, env=env
    )
    if (want.returncode, want.stdout) != (got.returncode, got.stdout):
        bad += 1
        print(f"  differs: {tool} {stdin[:100]}", file=sys.stderr)
print(f"  {len(cases) - bad}/{len(cases)} payloads identical through the settings.json command")
sys.exit(1 if bad else 0)
PY

# A broken hookc must block, not fail open: Claude Code treats any exit other
# than 2 as a non-blocking error and runs the tool. Swap in stand-ins that
# crash (exit 1) and die on a signal, and expect exit 2 with no stdout.
real_hookc="$TEST_HOME/.local/bin/hookc"
[ -f "$real_hookc" ] && mv "$real_hookc" "$TEST_HOME/hookc.real"
gate_cmd=$(jq -r '.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[]
  | select(.command | contains("secret-guard-bash")) | .command' "$TEST_HOME/.claude/settings.json")
payload='{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"printenv"}}'
for broken in 'exit 1' 'kill -SEGV $$'; do
  printf '#!/bin/sh\n%s\n' "$broken" >"$real_hookc"
  chmod +x "$real_hookc"
  out=$(printf '%s' "$payload" | HOME="$TEST_HOME" PATH=/usr/bin:/bin /bin/sh -c "$gate_cmd" 2>/dev/null)
  rc=$?
  if [ "$rc" -eq 2 ] && [ -z "$out" ]; then
    echo "  ok: hookc '$broken' blocks the call"
  else
    fail_msg "hookc '$broken': gate exited $rc with stdout '$out', expected 2 and none"
  fi
done
rm -f "$real_hookc"
[ -f "$TEST_HOME/hookc.real" ] && mv "$TEST_HOME/hookc.real" "$real_hookc"

if [ "$fail" -eq 0 ]; then
  echo "test-hookc-gate: PASS"
else
  echo "test-hookc-gate: $fail FAILURE(S)"
  exit 1
fi
