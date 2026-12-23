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
  exit 0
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
  elif [ -e "$dst" ]; then
    backup_existing "$dst"
  fi
  mkdir -p "$(dirname "$dst")"
  ln -s "$src" "$dst"
  ok "$desc -> $dst"
}

# Remove only exact current/retired managed handler identities. A mixed group
# keeps its matcher and every other handler in order; unknown/custom groups
# are not sorted or deduplicated. Appending defaults after stripping their
# exact copies makes a normal reinstall idempotent.
merge_settings() {
  local existing="$1" out="$2"
  jq -s --slurpfile historical "${REPO_DIR}/scripts/managed-hook-migrations.json" '
        def identity($event; $group): [$event, ($group.matcher // "*"), .];
        .[0] as $existing | .[1] as $new |
        ($existing.hooks // {}) as $eh |
        ($new.hooks // {}) as $nh |
        ($historical[0] + [
            $nh | to_entries[] | .key as $event | .value[] as $group |
            $group.hooks[] | identity($event; $group)
        ]) as $managed |
        $existing * $new |
        .cleanupPeriodDays = ($existing.cleanupPeriodDays // $new.cleanupPeriodDays) |
        .permissions.deny = (
            ($existing.permissions.deny // []) +
            ($new.permissions.deny // []) | unique
        ) |
        .permissions.allow = (
            ($existing.permissions.allow // []) +
            ($new.permissions.allow // []) | unique
        ) |
        .hooks = (
            reduce ((($eh | keys) + ($nh | keys)) | unique[]) as $event ({};
                .[$event] = (
                    [ ($eh[$event] // [])[] as $group |
                      if (($group.hooks | type) != "array") or (($group.hooks | length) == 0)
                      then $group
                      else
                        $group | .hooks |= map(
                            identity($event; $group) as $id | select(any($managed[]; . == $id) | not)
                        ) | select((.hooks | length) > 0)
                      end
                    ]
                    + ($nh[$event] // [])
                )
            )
        )
    ' "$existing" "${REPO_DIR}/settings.json" >"$out"
  jq . <"$out" >/dev/null # validate before the caller renames it into place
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

  # Resolve the current settings content (following a symlink) without mutating
  # anything yet, so we can compute the prospective merge and skip only when it
  # would change nothing. "Already installed" then means "up to date" rather
  # than merely "our hooks are present" -- so a later template edit (a new
  # permission or hook) propagates on a plain re-run instead of being silently
  # swallowed by a presence check that can never deliver a template change.
  local current="" is_symlink=0
  if [ -L "$target" ]; then
    is_symlink=1
    current=$(resolve_link "$target")
    { [ -n "$current" ] && [ -f "$current" ]; } || current=""
  elif [ -f "$target" ]; then
    current="$target"
  fi

  # Without jq we can't compute a merge; refuse rather than clobber existing
  # settings (or write a non-canonical fresh copy), and say what's needed.
  if ! command -v jq >/dev/null 2>&1; then
    warn "jq not installed; cannot install settings into $target. Install jq and re-run."
    return
  fi

  # Fresh install: merge against an empty document so the file lands in the same
  # canonical (sorted/deduped) form a re-merge produces -- otherwise the first
  # later re-run would rewrite it just to sort, defeating the no-op check below.
  if [ -z "$current" ]; then
    local empty="${target}.empty"
    printf '{}' >"$empty"
    merge_settings "$empty" "$target"
    rm -f "$empty"
    manifest_add "created ${target} $(file_sha256 "$target")"
    ok "settings -> $target"
    return
  fi

  local merged="${target}.tmp"
  merge_settings "$current" "$merged"

  # Content-aware idempotency: a true no-op (merge byte-identical to current)
  # skips with no backup and no rewrite. --force always rewrites.
  if [ "$FORCE" != "1" ] && cmp -s "$merged" "$current"; then
    rm -f "$merged"
    ok "$target (already up to date -- skipping)"
    return
  fi

  # The merge changes something (or --force): snapshot the original first. A
  # symlink is resolved to its real file -- moving the link instead would break
  # a relative target and silently drop the user's settings.
  if [ "$is_symlink" = "1" ]; then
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
  ok "merged settings into $target"
}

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
    chmod +x "${REPO_DIR}/scripts/statusline.sh" 2>/dev/null || true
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
  if [ "$DRY_RUN" != "1" ]; then
    chmod +x "${REPO_DIR}"/hooks/*.sh "${REPO_DIR}"/hooks/*.py 2>/dev/null || true
    chmod +x "${REPO_DIR}"/hooks/lib/*.py 2>/dev/null || true
  fi
  for hook in "${REPO_DIR}"/hooks/*.sh "${REPO_DIR}"/hooks/*.py; do
    [ -f "$hook" ] || continue
    local name
    name=$(basename "$hook")
    install_symlink "$hook" "${CLAUDE_DIR}/hooks/${name}" "hook: ${name}"
  done
  for libfile in "${REPO_DIR}"/hooks/lib/*; do
    [ -f "$libfile" ] || continue
    local name
    name=$(basename "$libfile")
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
    log "  (no skills in repo yet — empty scaffold)"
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

# Parse arguments
while [ $# -gt 0 ]; do
  case "$1" in
  --dry-run)
    DRY_RUN=1
    shift
    ;;
  --force)
    FORCE=1
    shift
    ;;
  --help | -h) usage ;;
  *)
    COMPONENTS+=("$1")
    shift
    ;;
  esac
done

if [ ${#COMPONENTS[@]} -eq 0 ]; then
  COMPONENTS=("all")
fi

echo "claude-defaults installer"
echo "  repo: $REPO_DIR"
echo "  target: $CLAUDE_DIR"
[ "$DRY_RUN" = "1" ] && echo "  mode: DRY RUN"
[ "$FORCE" = "1" ] && echo "  mode: FORCE"
echo ""

if ! command -v jq >/dev/null 2>&1; then
  warn "jq is not installed. Hooks and statusline require jq."
fi
if ! command -v python3 >/dev/null 2>&1; then
  warn "python3 is not installed. Logging hooks require python3."
fi

for component in "${COMPONENTS[@]}"; do
  case "$component" in
  settings) install_settings ;;
  mcp) install_mcp ;;
  claude-md) install_claude_md ;;
  statusline) install_statusline ;;
  commands) install_commands ;;
  hooks) install_hooks ;;
  agents) install_agents ;;
  skills) install_skills ;;
  logs-dir) install_logs_dir ;;
  all) install_all ;;
  *)
    echo "Unknown component: $component"
    usage
    ;;
  esac
done

echo ""
echo "Done. Run 'scripts/validate.sh' to verify installation."
if [ -d "$BACKUP_DIR" ]; then echo "Backup created: $BACKUP_DIR"; fi
