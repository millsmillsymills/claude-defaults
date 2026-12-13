#!/usr/bin/env bash
# hookc gate in front of secret-exposure-guard.py (hooks/lib/hookc.toml).
#
# hookc skips the guard when no trigger matches, so a trigger list narrower
# than the guard's rules is a silent bypass. This replays the guard's own
# CASES and PATH_CASES through the exact settings.json commands, with hookc
# present and with it absent, and fails on any byte of difference from
# running the guard directly.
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
direct = ["python3", os.path.join(repo, "hooks/secret-exposure-guard.py")]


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

if [ "$fail" -eq 0 ]; then
  echo "test-hookc-gate: PASS"
else
  echo "test-hookc-gate: $fail FAILURE(S)"
  exit 1
fi
