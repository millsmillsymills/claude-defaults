#!/usr/bin/env bash
set -euo pipefail

# Reverse a claude-defaults install: remove symlinks pointing into the repo,
# restore the latest backup snapshot.
#
# Usage: ./scripts/uninstall.sh [--dry-run]

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLAUDE_DIR="${HOME}/.claude"
MANIFEST="${CLAUDE_DIR}/.claude-defaults-install.manifest"
DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

log() { echo "  $1"; }
ok() { echo "  OK: $1"; }
warn() { echo "  WARN: $1" >&2; }
dry() { echo "  DRY-RUN: $1"; }

# Print the sha256 hex digest of a file, empty if no checksum tool is available.
# Used to compare a `created` file's current content against the digest install
# recorded, so post-install edits are preserved instead of deleted.
file_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" 2>/dev/null | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'
  fi
}

# shellcheck source=scripts/merge-settings.sh
source "$REPO_DIR/scripts/merge-settings.sh"

hold() {
  warn "$1. Keep backups and manifest for manual recovery."
  exit 1
}

managed_link() {
  local path="$1" rel
  rel="${path#"$CLAUDE_DIR"/}"
  case "$rel" in
  settings.json) return 1 ;;
  CLAUDE.md) rel=claude-md-template.md ;;
  statusline.sh) rel=scripts/statusline.sh ;;
  esac
  [ -L "$path" ] && [ "$(readlink "$path")" = "$REPO_DIR/$rel" ]
}

check_destination() {
  local src="$1" dst="$2"
  if [ ! -e "$dst" ] && [ ! -L "$dst" ]; then return 0; fi
  if managed_link "$dst"; then return 0; fi
  if [ "$dst" = "$CLAUDE_DIR/settings.json" ] && [ -f "$dst" ] && [ ! -L "$dst" ]; then
    if merged_settings "$src" | cmp -s - "$dst"; then return 0; fi
  fi
  hold "Restore would overwrite $dst"
}

restore_entry() {
  local src="$1" dst="$2"
  mkdir -p "$(dirname "$dst")" || hold "Failed to create parent of $dst"
  cp -pPR "$src" "$dst" || hold "Failed to restore $dst"
  if [ -L "$src" ]; then
    [ -L "$dst" ] && [ "$(readlink "$src")" = "$(readlink "$dst")" ] ||
      hold "Restored link differs at $dst"
  else
    cmp -s "$src" "$dst" || hold "Restored file differs at $dst"
  fi
  log "restored: $dst"
}

check_older_entry() {
  local backup="$1" rel="$2"
  if [ ! -f "$LATEST_BACKUP/$rel" ] && [ ! -L "$LATEST_BACKUP/$rel" ]; then
    hold "Latest backup omits $rel from $backup"
  fi
}

walk_backup() {
  local backup="$1" phase="$2" src rel dst
  find "$backup" \( -type f -o -type l \) -print0 |
    while IFS= read -r -d '' src; do
      rel="${src#"$backup"/}"
      # The legacy manifest restores the home-level MCP file separately.
      [ "$rel" != mcp.json ] || continue
      dst="$CLAUDE_DIR/$rel"
      case "$phase" in
      older) check_older_entry "$backup" "$rel" ;;
      check) check_destination "$src" "$dst" ;;
      restore) restore_entry "$src" "$dst" ;;
      esac
    done || hold "Incomplete $phase pass over $backup"
}

# The suffix is a PID. It cannot order backups taken within the same second.
LATEST_BACKUP=""
backups=()
[ ! -L "$CLAUDE_DIR" ] || hold "Unexpected directory link at $CLAUDE_DIR"
for dir in backups hooks hooks/lib commands agents skills; do
  [ ! -L "$CLAUDE_DIR/$dir" ] || hold "Unexpected directory link at $CLAUDE_DIR/$dir"
done
for backup in "$CLAUDE_DIR"/backups/pre-claude-defaults-*; do
  [ ! -L "$backup" ] || hold "Unexpected backup link at $backup"
  [ -d "$backup" ] || continue
  [[ ${backup##*/} =~ ^pre-claude-defaults-[0-9]{8}-[0-9]{6}-[0-9]+$ ]] ||
    hold "Unrecognized backup directory $backup"
  backups+=("$backup")
  LATEST_BACKUP="$backup"
done
if [ -n "$LATEST_BACKUP" ]; then
  for backup in "${backups[@]}"; do
    [ "$backup" != "$LATEST_BACKUP" ] || continue
    if [ "${backup%-*}" = "${LATEST_BACKUP%-*}" ]; then
      hold "Cannot order $backup and $LATEST_BACKUP"
    fi
    walk_backup "$backup" older
  done
  walk_backup "$LATEST_BACKUP" check
fi

# Archive every consumed generation so the next uninstall cannot replay an
# older snapshot. Move the newest last in case an earlier move fails.
archive_backups() {
  local archive backup
  archive=$(mktemp -d "$CLAUDE_DIR/backups/restored-XXXXXXXX") ||
    hold "Cannot create a backup archive"
  for backup in "${backups[@]}"; do
    mv "$backup" "$archive/" || hold "Failed to archive $backup in $archive"
    [ ! -e "$backup" ] && [ -d "$archive/${backup##*/}" ] ||
      hold "Cannot verify archive of $backup in $archive"
  done
  log "restored backups retained in $archive"
}

check_created() {
  local arg="$1" digest="$2"
  case "$arg" in
  "$CLAUDE_DIR/settings.json")
    if [ -n "$LATEST_BACKUP" ] && [ -f "$LATEST_BACKUP/settings.json" ]; then
      hold "Both a creation record and backup exist for $arg"
    fi
    ;;
  "$HOME/.mcp.json") ;;
  *) hold "Unexpected creation record in $MANIFEST" ;;
  esac
  [[ $digest =~ ^[[:xdigit:]]{64}$ ]] || hold "Missing or invalid checksum for $arg"
}

remove_created() {
  local arg="$1" digest="$2" current
  [ -f "$arg" ] && [ ! -L "$arg" ] || return 0
  current=$(file_sha256 "$arg") || hold "Cannot checksum $arg"
  [ -n "$current" ] || hold "No checksum tool available for $arg"
  if [ "$current" != "$digest" ]; then
    warn "kept (edited since install): $arg"
  elif [ "$DRY_RUN" = "1" ]; then
    dry "remove install-created file $arg"
  else
    rm -f "$arg" || hold "Failed to remove $arg"
    ok "removed (created by install): $arg"
  fi
}

restore_mcp() {
  local src="$1" phase="$2" dst="$HOME/.mcp.json"
  if [ ! -f "$src" ] || [ -L "$src" ] || [ -e "$dst" ] || [ -L "$dst" ]; then
    hold "Cannot safely restore $src to $dst"
  fi
  if [ "$phase" = check ]; then return 0; fi
  if [ "$DRY_RUN" = "1" ]; then
    dry "restore $src -> $dst"
  else
    cp -p "$src" "$dst" || hold "Failed to restore $dst"
  fi
}

manifest_record() {
  local phase="$1" record="$2" value
  value="${record#* }"
  case "$record" in
  "created "*)
    # Only the final space separates the digest. A path may contain repeated spaces.
    check_created "${value% *}" "${value##* }"
    if [ "$phase" = restore ]; then remove_created "${value% *}" "${value##* }"; fi
    ;;
  "wassymlink "* | "mcpsymlink "*)
    if [ "$phase" = restore ]; then warn "Original link not recreated: $value"; fi
    ;;
  "mcpbackup "*)
    restore_mcp "$value" "$phase"
    ;;
  "") ;;
  *) hold "Unrecognized record in $MANIFEST" ;;
  esac
}

process_manifest() {
  local phase="$1" record
  [ ! -L "$MANIFEST" ] || hold "Unexpected manifest link"
  [ -e "$MANIFEST" ] || return 0
  [ -f "$MANIFEST" ] && [ -r "$MANIFEST" ] || hold "Cannot read manifest $MANIFEST"
  while IFS= read -r record || [ -n "$record" ]; do
    manifest_record "$phase" "$record"
  done <"$MANIFEST"
}

process_manifest check
echo "claude-defaults uninstaller"
echo "  repo: $REPO_DIR"
echo "  target: $CLAUDE_DIR"
[ -n "$LATEST_BACKUP" ] && echo "  restore from: $LATEST_BACKUP" || echo "  no backup found"
[ "$DRY_RUN" = "1" ] && echo "  mode: DRY RUN"
echo ""

# Remove all per-file symlinks that point into our repo
for path in \
  "${CLAUDE_DIR}/CLAUDE.md" \
  "${CLAUDE_DIR}/statusline.sh" \
  "${CLAUDE_DIR}"/hooks/*.sh \
  "${CLAUDE_DIR}"/hooks/*.py \
  "${CLAUDE_DIR}"/hooks/lib/* \
  "${CLAUDE_DIR}"/commands/*.md \
  "${CLAUDE_DIR}"/agents/*.md \
  "${CLAUDE_DIR}"/skills/*; do
  [ -e "$path" ] || [ -L "$path" ] || continue
  managed_link "$path" || continue
  if [ "$DRY_RUN" = "1" ]; then
    dry "remove symlink $path"
  else
    rm "$path" || hold "Failed to remove $path"
    ok "removed: $path"
  fi
done

if [ -n "$LATEST_BACKUP" ]; then
  if [ "$DRY_RUN" = "1" ]; then
    dry "restore files from $LATEST_BACKUP into $CLAUDE_DIR"
  else
    walk_backup "$LATEST_BACKUP" restore
  fi
fi
process_manifest restore
if [ "$DRY_RUN" != "1" ] && [ -n "$LATEST_BACKUP" ]; then
  archive_backups
fi
if [ "$DRY_RUN" != "1" ] && [ -f "$MANIFEST" ]; then
  rm -f "$MANIFEST" || hold "Could not remove the processed manifest"
fi
echo "Done."
