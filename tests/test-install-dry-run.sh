#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

scratch=$(mktemp -d -t claude-defaults-preview.XXXXXX)
trap 'find "$scratch" -depth -delete' EXIT
repo="$scratch/repo"
mkdir -p "$repo"/{scripts,commands,hooks/lib,agents,skills/example,skills/kept}
cp scripts/install.sh scripts/merge-settings.sh "$repo/scripts/"
printf '# synthetic fixture\n' >"$scratch/fixture"
for file in claude-md-template.md scripts/statusline.sh commands/example.md hooks/example.sh \
  hooks/example.py hooks/lib/example.py agents/example.md \
  skills/example/SKILL.md skills/kept/SKILL.md; do
  cp "$scratch/fixture" "$repo/$file"
  chmod 644 "$repo/$file"
done

snapshot() {
  python3 - "$1" "$repo" <<'PY'
import hashlib
import json
import os
import stat
import sys
from pathlib import Path

for root in map(Path, sys.argv[1:]):
    for path in [root, *sorted(root.rglob("*"))]:
        mode = path.lstat().st_mode
        value = None
        if stat.S_ISLNK(mode):
            value = os.readlink(path)
        elif stat.S_ISREG(mode):
            value = hashlib.sha256(path.read_bytes()).hexdigest()
        print(json.dumps([root.name, str(path.relative_to(root)), mode, value]))
PY
}

populate_home() {
  local home="$1"
  local claude="$home/.claude"
  mkdir -p "$claude"/{commands,hooks,agents,skills/kept,logs}
  cp "$scratch/fixture" "$home/sentinel"
  cp "$scratch/fixture" "$claude/skills/kept/SKILL.md"
  cp "$scratch/fixture" "$claude/.claude-defaults-install.manifest"
  cp "$scratch/fixture" "$claude/logs/example.log"
  printf '{}\n' >"$claude/settings.json"
  ln -s sentinel "$home/.mcp.json"
  ln -s ../sentinel "$claude/statusline.sh"
  ln -s ../missing "$claude/CLAUDE.md"
  ln -s ../../sentinel "$claude/commands/example.md"
  ln -s ../../sentinel "$claude/hooks/example.sh"
  ln -s ../../sentinel "$claude/agents/example.md"
  ln -s ../../missing "$claude/skills/example"
}

check_preview() {
  local layout="$1" component="$2"
  shift 2
  local home="$scratch/home-$layout-$component"
  mkdir "$home"
  if [ "$layout" = "populated" ]; then
    populate_home "$home"
  fi
  snapshot "$home" >"$scratch/before"
  local status=0
  env -i HOME="$home" PATH="$PATH" bash "$repo/scripts/install.sh" --dry-run "$@" \
    >"$scratch/output" 2>&1 || status=$?
  snapshot "$home" >"$scratch/after"
  if ! diff -u "$scratch/before" "$scratch/after" || [ "$status" -ne 0 ]; then
    printf 'FAIL: %s home, %s preview (exit %s)\n' "$layout" "$component" "$status" >&2
    cat "$scratch/output" >&2
    return 1
  fi
  grep -q 'mode: DRY RUN' "$scratch/output"
  grep -q 'DRY-RUN:' "$scratch/output"
  grep -q '^Done\.' "$scratch/output"
  case "$component" in
  all | default | force-all)
    grep '^  --- ' "$scratch/output" >"$scratch/sections"
    printf '  --- %s ---\n' logs-dir settings claude-md statusline commands hooks agents skills |
      diff -u - "$scratch/sections"
    ;;
  esac
}

for component in settings mcp claude-md statusline commands hooks agents skills logs-dir all; do
  check_preview empty "$component" "$component"
  check_preview populated "$component" "$component"
done
check_preview empty default
check_preview populated force-all --force all
check_preview populated force-mcp --force mcp

echo "test-install-dry-run: PASS"
