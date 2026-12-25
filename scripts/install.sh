#!/usr/bin/env bash
set -euo pipefail
umask 077
# Old installers interpolated this into JSON. Do not pass it to children.
unset EXA_API_KEY

# Hybrid installer: symlinks for content, jq-merge for settings.json.
#
# Usage:
#   ./scripts/install.sh [--dry-run] [--force] [component...]
#   Components: settings, mcp, claude-md, statusline, commands, hooks, agents,
#               skills, logs-dir, all
#   Default: all
#
# - settings.json: jq-merged into ~/.claude/settings.json (preserves
#   enabledPlugins, machine-specific entries). Original backed up first.
# - CLAUDE.md, hooks/*, hooks/lib/*, commands/*, agents/*, statusline.sh:
#   per-file symlinks pointing into the repo.
# - skills/<each>/: per-skill directory symlinks; existing non-symlink dirs
#   in ~/.claude/skills/ are preserved untouched.
# - logs/: real directory, never a symlink.

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLAUDE_DIR="${HOME}/.claude"
DRY_RUN=0
FORCE=0
COMPONENTS=()
BACKUP_TS="$(date +%Y%m%d-%H%M%S)-$$"
BACKUP_DIR="${CLAUDE_DIR}/backups/pre-claude-defaults-${BACKUP_TS}"
# Records files install created fresh (no prior version) and home-dir backups,
# so uninstall can reverse them. Files under ~/.claude that already existed are
# captured by the backup snapshot; this manifest covers what that can't.
MANIFEST="${CLAUDE_DIR}/.claude-defaults-install.manifest"

usage() {
  echo "Usage: $0 [--dry-run] [--force] [component...]"
  echo ""
  echo "Components:"
  echo "  settings    Install/merge ~/.claude/settings.json"
  echo "  mcp         Explicitly create a private empty ~/.mcp.json if absent"
  echo "  claude-md   Symlink ~/.claude/CLAUDE.md -> repo template"
  echo "  statusline  Symlink ~/.claude/statusline.sh -> repo script"
  echo "  commands    Symlink each commands/*.md"
  echo "  hooks       Symlink each hooks/*.sh and hooks/lib/*"
  echo "  agents      Symlink each agents/*.md"
  echo "  skills      Per-skill directory symlinks (skips pre-existing dirs)"
  echo "  logs-dir    Create ~/.claude/logs/ (real dir)"
  echo "  all         Install defaults; do not change MCP configuration (default)"
  echo ""
  echo "Options:"
  echo "  --dry-run   Show what would be done without making changes"
  echo "  --force     Overwrite existing entries even if they're foreign symlinks"
  echo "  --help, -h  Show this help"
}

log() { echo "  $1"; }
ok() { echo "  OK: $1"; }
skip() { echo "  SKIP: $1"; }
warn() { echo "  WARN: $1" >&2; }
dry() { echo "  DRY-RUN: $1"; }

ensure_install_dir() {
  if [ "$DRY_RUN" != "1" ]; then
    mkdir -p "$1"
  fi
}

ensure_backup_dir() {
  [ -d "$BACKUP_DIR" ] && return 0
  if [ "$DRY_RUN" = "1" ]; then return 0; fi
  mkdir -p "$BACKUP_DIR"
}

manifest_add() {
  [ "$DRY_RUN" = "1" ] && return 0
  mkdir -p "$(dirname "$MANIFEST")"
  echo "$1" >>"$MANIFEST"
}

# Print the sha256 hex digest of a file, empty if no checksum tool is available.
# Recorded in the manifest for `created` entries so uninstall can detect
# post-install edits and refuse to delete a file the user has changed.
file_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" 2>/dev/null | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'
  fi
}

# Resolve a symlink to the real file it points at (absolute path), handling both
# absolute and relative link targets. Empty output if it can't be resolved.
resolve_link() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1" 2>/dev/null
  else
    readlink "$1" 2>/dev/null
  fi
}

backup_existing() {
  local path="$1"
  [ -e "$path" ] || [ -L "$path" ] || return 0
  if [ "$DRY_RUN" = "1" ]; then
    dry "backup $path -> $BACKUP_DIR/"
    return 0
  fi
  ensure_backup_dir
  local rel="${path#"${CLAUDE_DIR}"/}"
  local target="${BACKUP_DIR}/${rel}"
  mkdir -p "$(dirname "$target")"
  mv "$path" "$target"
  log "backed up: $path -> $target"
}

install_symlink() {
  local src="$1" dst="$2" desc="$3"
  if [ "$DRY_RUN" = "1" ]; then
    dry "symlink $desc -> $dst -> $src"
    return 0
  fi
  if [ -L "$dst" ]; then
    local current
    current=$(readlink "$dst")
    if [ "$current" = "$src" ]; then
      ok "$dst (already symlinked)"
      return 0
    fi
    if [ "$FORCE" != "1" ]; then
      backup_existing "$dst"
    else
      rm -f "$dst"
    fi
  elif [ -f "$dst" ]; then
    backup_existing "$dst"
  elif [ -e "$dst" ]; then
    warn "Expected a file or symlink at $dst. Move the existing entry manually."
    return 1
  fi
  mkdir -p "$(dirname "$dst")"
  ln -s "$src" "$dst"
  ok "$desc -> $dst"
}

# shellcheck source=scripts/merge-settings.sh
source "$REPO_DIR/scripts/merge-settings.sh"

settings_source() {
  local target="$1" current
  if [ -L "$target" ]; then
    current=$(resolve_link "$target")
    if [ ! -f "$target" ] || [ ! -f "$current" ]; then
      warn "Cannot merge settings.json through a broken or non-file link. Check $target."
      return 1
    fi
    printf '%s\n' "$current"
  elif [ -f "$target" ]; then
    printf '%s\n' "$target"
  elif [ -e "$target" ]; then
    warn "Expected a file at $target. Check the settings path."
    return 1
  fi
}

install_settings() {
  log "--- settings ---"
  local target="${CLAUDE_DIR}/settings.json"

  if [ "$DRY_RUN" = "1" ]; then
    if [ -f "$target" ]; then
      dry "merge settings into $target"
    else
      dry "install settings to $target"
    fi
    return
  fi

  mkdir -p "$CLAUDE_DIR"

  local current
  current=$(settings_source "$target")

  # Without jq we can't compute a merge; refuse rather than clobber existing
  # settings (or write a non-canonical fresh copy), and say what's needed.
  if ! command -v jq >/dev/null 2>&1; then
    warn "jq not installed; cannot install settings into $target. Install jq and re-run."
    return
  fi

  write_settings "$target" "$current"
}

# Keep cleanup local to this merge. A fixed sibling could be the target of
# settings.json itself, even if its name looks like a scratch file.
write_settings() (
  local target="$1" current="$2" merged
  merged=$(mktemp "$target.XXXXXXXX")
  trap 'rm -f "$merged"' EXIT
  if [ -z "$current" ]; then
    merge_settings - "$merged" <<<'{}'
    mv "$merged" "$target"
    trap - EXIT
    manifest_add "created ${target} $(file_sha256 "$target")"
    ok "settings -> $target"
    return
  fi

  if ! jq -se 'length == 1 and (.[0] | type == "object")' "$current" >/dev/null; then
    warn "Expected one JSON object in $target. Correct the settings before installing."
    return 1
  fi

  merge_settings "$current" "$merged"

  # Content-aware idempotency: a true no-op (merge byte-identical to current)
  # skips with no backup and no rewrite. --force always rewrites.
  if [ "$FORCE" != "1" ] && cmp -s "$merged" "$current"; then
    ok "$target (already up to date -- skipping)"
    return
  fi

  # The merge changes something (or --force): snapshot the original first. A
  # symlink is resolved to its real file -- moving the link instead would break
  # a relative target and silently drop the user's settings.
  if [ -L "$target" ]; then
    ensure_backup_dir
    cp -p "$current" "${BACKUP_DIR}/$(basename "$target")"
    log "backed up (resolved symlink): $target -> ${BACKUP_DIR}/$(basename "$target")"
    # Record that the original was a symlink so uninstall can warn that it
    # restored content as a plain file rather than recreating the link.
    manifest_add "wassymlink ${target} ${current}"
    rm -f "$target"
  else
    backup_existing "$target"
  fi
  mv "$merged" "$target"
  trap - EXIT
  ok "merged settings into $target"
)

install_mcp() {
  log "--- mcp ---"
  local target="${HOME}/.mcp.json" result
  if [ "$DRY_RUN" = "1" ]; then
    dry "create empty private scaffold at $target only if missing"
    return
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    warn "python3 is required to create an MCP scaffold safely."
    return 1
  fi
  result=$( (
    unset EXA_API_KEY
    exec python3 "${REPO_DIR}/hooks/lib/private_paths.py" mcp
  )) ||
    return 1
  case "$result" in
  created) ok "empty MCP scaffold -> $target (no connectors installed)" ;;
  existing) skip "$target (existing file or link retained, even with --force)" ;;
  *)
    warn "Could not verify the MCP scaffold result."
    return 1
    ;;
  esac
}

install_claude_md() {
  log "--- claude-md ---"
  install_symlink "${REPO_DIR}/claude-md-template.md" "${CLAUDE_DIR}/CLAUDE.md" "CLAUDE.md template"
}

install_statusline() {
  log "--- statusline ---"
  if [ "$DRY_RUN" != "1" ]; then
    chmod +x "${REPO_DIR}/scripts/statusline.sh"
  fi
  install_symlink "${REPO_DIR}/scripts/statusline.sh" "${CLAUDE_DIR}/statusline.sh" "statusline"
}

install_commands() {
  log "--- commands ---"
  ensure_install_dir "${CLAUDE_DIR}/commands"
  for cmd in "${REPO_DIR}"/commands/*.md; do
    [ -f "$cmd" ] || continue
    local name
    name=$(basename "$cmd")
    install_symlink "$cmd" "${CLAUDE_DIR}/commands/${name}" "command: ${name}"
  done
}

install_hooks() {
  log "--- hooks ---"
  ensure_install_dir "${CLAUDE_DIR}/hooks/lib"
  for hook in "${REPO_DIR}"/hooks/*.sh "${REPO_DIR}"/hooks/*.py; do
    [ -f "$hook" ] || continue
    local name
    name=$(basename "$hook")
    if [ "$DRY_RUN" != "1" ]; then chmod +x "$hook"; fi
    install_symlink "$hook" "${CLAUDE_DIR}/hooks/${name}" "hook: ${name}"
  done
  for libfile in "${REPO_DIR}"/hooks/lib/*; do
    [ -f "$libfile" ] || continue
    local name
    name=$(basename "$libfile")
    if [ "$DRY_RUN" != "1" ] && [[ "$name" = *.py ]]; then chmod +x "$libfile"; fi
    install_symlink "$libfile" "${CLAUDE_DIR}/hooks/lib/${name}" "lib: ${name}"
  done
}

install_agents() {
  log "--- agents ---"
  ensure_install_dir "${CLAUDE_DIR}/agents"
  local found=0
  for a in "${REPO_DIR}"/agents/*.md; do
    [ -f "$a" ] || continue
    found=1
    local name
    name=$(basename "$a")
    install_symlink "$a" "${CLAUDE_DIR}/agents/${name}" "agent: ${name}"
  done
  if [ "$found" = "0" ]; then
    log "  (no agents in repo yet — empty scaffold)"
  fi
}

install_skills() {
  log "--- skills ---"
  ensure_install_dir "${CLAUDE_DIR}/skills"
  local found=0
  for skill_dir in "${REPO_DIR}"/skills/*/; do
    [ -d "$skill_dir" ] || continue
    found=1
    local name
    name=$(basename "$skill_dir")
    local dst="${CLAUDE_DIR}/skills/${name}"
    if [ -e "$dst" ] && [ ! -L "$dst" ]; then
      warn "skill exists as non-symlink dir: $dst — skipping (move/remove manually to bring under symlink management)"
      continue
    fi
    install_symlink "${skill_dir%/}" "$dst" "skill: ${name}"
  done
  if [ "$found" = "0" ]; then
    log "  (no bundled skills)"
  fi
}

install_logs_dir() {
  log "--- logs-dir ---"
  if [ "$DRY_RUN" = "1" ]; then
    dry "create real dir ${CLAUDE_DIR}/logs/"
    return
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    warn "python3 is required to verify and protect the diagnostic directory."
    return 1
  fi
  python3 "${REPO_DIR}/hooks/lib/private_paths.py" logs-install || return 1
  ok "logs directory: ${CLAUDE_DIR}/logs"
}

install_all() {
  install_logs_dir
  install_settings
  install_claude_md
  install_statusline
  install_commands
  install_hooks
  install_agents
  install_skills
}

# Resolve every name before dispatch so a typo cannot leave a partial install.
show_help=0
full=0
for arg in "$@"; do
  case "$arg" in
  --dry-run) DRY_RUN=1 ;;
  --force) FORCE=1 ;;
  --help | -h) show_help=1 ;;
  settings) COMPONENTS+=(install_settings) ;;
  mcp) COMPONENTS+=(install_mcp) ;;
  claude-md) COMPONENTS+=(install_claude_md) ;;
  statusline) COMPONENTS+=(install_statusline) ;;
  commands) COMPONENTS+=(install_commands) ;;
  hooks) COMPONENTS+=(install_hooks) ;;
  agents) COMPONENTS+=(install_agents) ;;
  skills) COMPONENTS+=(install_skills) ;;
  logs-dir) COMPONENTS+=(install_logs_dir) ;;
  all)
    COMPONENTS+=(install_all)
    full=1
    ;;
  *)
    echo "Unknown component: $arg" >&2
    usage >&2
    exit 2
    ;;
  esac
done

if [ "$show_help" = 1 ]; then
  usage
  exit 0
fi
if [ ${#COMPONENTS[@]} -eq 0 ]; then
  COMPONENTS=(install_all)
  full=1
fi

echo "claude-defaults installer"
echo "  repo: $REPO_DIR"
echo "  target: $CLAUDE_DIR"
[ "$DRY_RUN" = "1" ] && echo "  mode: DRY RUN"
[ "$FORCE" = "1" ] && echo "  mode: FORCE"
echo ""

if [ "$full" = 1 ] && [ "$DRY_RUN" = 0 ]; then
  trap 'warn "Full installation incomplete. Resolve the errors above and retry."' EXIT
  for tool in jq python3; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      warn "Full installation requires $tool."
      exit 1
    fi
  done
else
  if ! command -v jq >/dev/null 2>&1; then
    warn "jq is not installed. Hooks and statusline require jq."
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    warn "python3 is not installed. Logging hooks require python3."
  fi
fi

for component in "${COMPONENTS[@]}"; do
  "$component"
done

echo ""
if [ "$full" = 1 ] && [ "$DRY_RUN" = 0 ]; then
  # Isolate the validator's exit and leave optional MCP reads to standalone validation.
  (
    # shellcheck source=scripts/validate.sh
    source "$REPO_DIR/scripts/validate.sh"
  )
  trap - EXIT
  echo "Done. Verified required components."
elif [ "$DRY_RUN" = 1 ]; then
  echo "Done. Preview only."
else
  echo "Done. Run 'scripts/validate.sh' to verify installation."
fi
if [ -d "$BACKUP_DIR" ]; then echo "Backup created: $BACKUP_DIR"; fi
