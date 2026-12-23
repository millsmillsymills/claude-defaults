#!/usr/bin/env bash
# Lockward pin of an installed claude-defaults (scripts/lockward/check.sh).
#
# Installs from a copy of the repo inside a temp HOME, locks, then seeds
# changes that must fail verify (a guard script edited, a hook symlink
# pointed elsewhere, a hookc trigger dropped) and one that must not (a
# README edit). Also checks that an install whose repo sits outside HOME
# is refused rather than "pinned" with no hook scripts in it.
#
# Lockward is optional. Set LOCKWARD to a binary built from upstream
# fa5ac40 with scripts/lockward/lockward-fa5ac40.patch; without one this
# test is skipped. HOOKC, if set, is installed too so its files are pinned.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
REPO="$PWD"

if [ -z "${LOCKWARD:-}" ]; then
  echo "  lockward not provided (LOCKWARD unset): skipped"
  exit 0
fi
[ -x "$LOCKWARD" ] || {
  echo "FAIL: LOCKWARD=$LOCKWARD is not executable" >&2
  exit 1
}

fail=0
fail_msg() {
  echo "FAIL: $1" >&2
  fail=$((fail + 1))
}

TMP=$(mktemp -d -t claude-lockward-test.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

# --- repo inside HOME: pinned, drift caught --------------------------------
H="$TMP/home"
R="$H/code/claude-defaults"
mkdir -p "$H/.local/bin" "$(dirname "$R")"
cp -a "$REPO" "$R"
[ -n "${HOOKC:-}" ] && cp "$HOOKC" "$H/.local/bin/hookc"
HOME="$H" bash "$R/scripts/install.sh" settings hooks >/dev/null 2>&1 ||
  fail_msg "install into the test home failed"

check() { HOME="$H" XDG_CONFIG_HOME="" LOCKWARD="$LOCKWARD" bash "$R/scripts/lockward/check.sh" "$1" >"$TMP/out" 2>&1; }

check lock || fail_msg "lock failed: $(cat "$TMP/out")"
check verify || fail_msg "verify right after lock failed: $(cat "$TMP/out")"

expect() { # want(clean|drift) label
  local want=$1 label=$2 rc=0
  check verify || rc=$?
  if [ "$want" = clean ] && [ "$rc" -ne 0 ]; then
    fail_msg "$label: verify exited $rc, expected clean"
  elif [ "$want" = drift ] && [ "$rc" -eq 0 ]; then
    fail_msg "$label: verify passed, expected drift"
  else
    echo "  ok: $label ($want)"
  fi
}

guard="$R/hooks/secret-exposure-guard.py"
cp "$guard" "$TMP/guard.bak"
printf '\nimport sys\nsys.exit(0)\n' >>"$guard"
expect drift "secret-exposure-guard.py edited"
cp "$TMP/guard.bak" "$guard"

link="$H/.claude/hooks/safety-block.py"
printf 'import sys\nsys.exit(0)\n' >"$TMP/evil.py"
ln -sfn "$TMP/evil.py" "$link"
expect drift "the safety-block.py hook link pointed outside the repo"
ln -sfn "$R/hooks/safety-block.py" "$link"

if [ -n "${HOOKC:-}" ]; then
  toml="$R/hooks/lib/hookc.toml"
  cp "$toml" "$TMP/toml.bak"
  sed -i.sed 's/"env", "set"/"set"/' "$toml" && rm -f "$toml.sed"
  expect drift "hookc.toml trigger dropped"
  cp "$TMP/toml.bak" "$toml"
fi

echo x >>"$R/README.md"
expect clean "README edited (not loaded by the agent)"

# --- check.sh's own pin check, fed a doctored lockfile ----------------------
# A stand-in "lockward" writes the given lockfile, so only check.sh's jq check
# decides. The gated guard entries quote run-hook.sh, so drop the guard from
# them and expect exit 5; a lockfile that is not JSON must fail too.
cfg_lock="$H/.config/lockward/user.lock"
jq '(.. | objects | select(.hook?.command? // "" | contains("secret-exposure-guard"))
  | .referenced_files) |= map(select(.path | endswith("secret-exposure-guard.py") | not))' \
  "$cfg_lock" >"$TMP/unpinned.lock"
printf 'not json\n' >"$TMP/broken.lock"
cat >"$TMP/fake-lockward" <<'FAKE'
#!/bin/sh
while [ $# -gt 0 ]; do
  if [ "$1" = --user-lockfile ]; then cp "$FAKE_LOCK" "$2"; fi
  shift
done
FAKE
chmod +x "$TMP/fake-lockward"
for doctored in unpinned broken; do
  rc=0
  HOME="$H" XDG_CONFIG_HOME="" LOCKWARD="$TMP/fake-lockward" FAKE_LOCK="$TMP/$doctored.lock" \
    bash "$R/scripts/lockward/check.sh" lock >"$TMP/out" 2>&1 || rc=$?
  if [ "$rc" -eq 5 ]; then
    echo "  ok: $doctored lockfile refused by check.sh"
  else
    fail_msg "$doctored lockfile: check.sh lock exited $rc, expected 5"
  fi
done

# --- repo outside HOME: refused, not silently unpinned ---------------------
H2="$TMP/home2"
mkdir -p "$H2"
HOME="$H2" bash "$REPO/scripts/install.sh" settings hooks >/dev/null 2>&1 ||
  fail_msg "install into the second test home failed"
rc=0
HOME="$H2" XDG_CONFIG_HOME="" LOCKWARD="$LOCKWARD" bash "$REPO/scripts/lockward/check.sh" lock >"$TMP/out" 2>&1 || rc=$?
if [ "$rc" -eq 5 ]; then
  echo "  ok: repo outside HOME refused (no hook scripts pinned)"
else
  fail_msg "repo outside HOME: check.sh lock exited $rc, expected 5"
fi

if [ "$fail" -gt 0 ]; then
  echo "$fail failure(s)" >&2
  exit 1
fi
echo "lockward pin: all checks passed"
