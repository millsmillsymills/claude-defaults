#!/usr/bin/env bash
set -euo pipefail

# Verify claude-defaults installation.
# Checks expected symlinks, real files, log directory, executability.
#
# Usage: ./scripts/validate.sh
# Exit 0 = all checks pass, exit 1 = issues found

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLAUDE_DIR="${HOME}/.claude"
errors=0

# shellcheck source=scripts/hook-events.sh
. "$(dirname "$0")/hook-events.sh"
hook_events_load

pass() { printf "  \033[32mOK\033[0m  %s\n" "$1"; }
fail() {
  printf "  \033[31mFAIL\033[0m  %s\n" "$1"
  ((errors++)) || true
}
warn() { printf "  \033[33mWARN\033[0m  %s\n" "$1"; }

echo "claude-defaults validation"
echo "  repo:   $REPO_DIR"
echo "  target: $CLAUDE_DIR"
echo ""

# Required tools
echo "--- tools ---"
if command -v jq >/dev/null 2>&1; then pass "jq installed"; else fail "jq not installed"; fi
if command -v python3 >/dev/null 2>&1; then pass "python3 installed"; else fail "python3 not installed"; fi

# A settings link is valid only when a normal install would preserve it.
echo "--- settings ---"
settings="$CLAUDE_DIR/settings.json"
if [ -f "$settings" ]; then
  if [ -L "$settings" ]; then
    # shellcheck source=scripts/merge-settings.sh
    source "$REPO_DIR/scripts/merge-settings.sh"
    if merged_settings "$settings" | cmp -s - "$settings"; then
      pass "settings.json link points to unchanged merged settings"
    else
      fail "settings.json link target differs from the expected merge"
    fi
  fi
  if python3 -m json.tool <"${CLAUDE_DIR}/settings.json" >/dev/null 2>&1; then
    pass "settings.json is valid JSON"
  else
    fail "settings.json is invalid JSON"
  fi
  # Hooks wired: pull commands only from the canonical hook events (shared
  # with install.sh via hook-events.sh) and require each to appear as a
  # hooks/<name>.sh path -- not merely as a substring anywhere in the file
  # (the old `.. | objects | .command` walk would pass on a stray reference
  # in any unrelated section). Iterating the full event set means a hook
  # wired only under Stop/UserPromptSubmit is no longer invisible.
  wired=$(jq -r '
        ($ARGS.positional) as $events |
        [ $events[] as $e | (.hooks[$e] // [])[]?.hooks[]?.command ]
        | .[] | select(. != null)
    ' --args "${HOOK_EVENTS[@]}" <"${CLAUDE_DIR}/settings.json" 2>/dev/null) || wired=""
  # run-hook.sh is load-bearing: every command hook is invoked through it, so a
  # missing wrapper silently breaks all of them. Check it explicitly alongside
  # the security/logging hooks it dispatches. The hook name appears as a bare
  # argument to run-hook.sh, so match the basename anywhere in the command
  # rather than anchoring on a hooks/ path prefix.
  for hook_name in run-hook safety-block block-rm-rf block-push-main block-research-env-clobber secret-exposure-guard safety-warn log-tool-metadata; do
    if echo "$wired" | grep -qE "${hook_name}\.(sh|py)($|[[:space:];])"; then
      pass "settings.json wires ${hook_name}"
    else
      fail "settings.json does NOT wire ${hook_name} under a hook event"
    fi
  done
else
  fail "${CLAUDE_DIR}/settings.json missing"
fi

# Symlinked content. Derive expectations from the repo (mirroring install.sh's
# globs) so a new/renamed/removed file is caught automatically instead of
# drifting from a hardcoded list.
echo "--- symlinks ---"
declare -a EXPECTED_SYMLINKS=(
  "${CLAUDE_DIR}/CLAUDE.md|${REPO_DIR}/claude-md-template.md"
  "${CLAUDE_DIR}/statusline.sh|${REPO_DIR}/scripts/statusline.sh"
)
for f in "${REPO_DIR}"/hooks/*.sh "${REPO_DIR}"/hooks/*.py "${REPO_DIR}"/hooks/lib/* \
  "${REPO_DIR}"/commands/*.md "${REPO_DIR}"/agents/*.md; do
  [ -f "$f" ] || continue
  rel="${f#"${REPO_DIR}"/}"
  EXPECTED_SYMLINKS+=("${CLAUDE_DIR}/${rel}|${f}")
done
for entry in "${EXPECTED_SYMLINKS[@]}"; do
  path="${entry%|*}"
  expected="${entry#*|}"
  if [ -L "$path" ] && [ -f "$path" ]; then
    actual=$(readlink "$path")
    if [ "$actual" = "$expected" ]; then
      pass "$path -> $expected"
    else
      fail "$path -> $actual (expected $expected)"
    fi
  else
    fail "$path is missing or does not link to a file"
  fi
done
# Skills: install symlinks each repo skill dir unless a real dir pre-exists,
# so a real dir is acceptable (preserved), a correct symlink is ideal, and
# missing is a failure.
for d in "${REPO_DIR}"/skills/*/; do
  [ -d "$d" ] || continue
  name=$(basename "$d")
  dst="${CLAUDE_DIR}/skills/${name}"
  if [ -L "$dst" ]; then
    actual=$(readlink "$dst")
    if [ "$actual" = "${d%/}" ]; then pass "skill $name -> ${d%/}"; else fail "skill $name -> $actual (expected ${d%/})"; fi
  elif [ -d "$dst" ]; then
    warn "skill $name is a real dir (pre-existing; install preserves it)"
  else
    fail "skill $name not installed"
  fi
done

# Read-only validation: never probe legacy log files or follow log-directory links.
echo "--- logs ---"
if python3 "${REPO_DIR}/hooks/lib/private_paths.py" logs-check; then
  pass "${CLAUDE_DIR}/logs is owner-owned and private (mode bits)"
  pass "tool-call logging requires explicit metadata opt-in"
else
  fail "diagnostic directory is missing, unsafe, or could not be verified"
fi

# Hook executability (through symlinks); derived from the repo's hooks.
echo "--- executable ---"
for f in "${REPO_DIR}"/hooks/*.sh "${REPO_DIR}"/hooks/*.py; do
  [ -f "$f" ] || continue
  inst="${CLAUDE_DIR}/hooks/$(basename "$f")"
  if [ -x "$inst" ]; then pass "$inst executable"; else fail "$inst not executable"; fi
done
if [ -x "${CLAUDE_DIR}/statusline.sh" ]; then pass "statusline.sh executable"; else fail "statusline.sh not executable"; fi

# Only standalone validation checks the user's optional MCP configuration.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  echo "--- mcp ---"
  if [ -L "${HOME}/.mcp.json" ]; then
    warn "Skipping optional symlinked MCP config; not managed by defaults"
  elif [ -f "${HOME}/.mcp.json" ]; then
    if jq empty "${HOME}/.mcp.json" 2>/dev/null; then
      pass "${HOME}/.mcp.json valid JSON"
    else
      fail "${HOME}/.mcp.json invalid JSON"
    fi
    if grep -q "your-.*-here" "${HOME}/.mcp.json" 2>/dev/null; then
      warn "${HOME}/.mcp.json contains placeholder values"
    fi
  else
    pass "No optional MCP scaffold or config present; default install does not create one"
  fi
fi

echo ""
if [ "$errors" -gt 0 ]; then
  echo "FAILED: $errors issue(s)"
  exit 1
else
  echo "PASSED: All checks OK"
  exit 0
fi
