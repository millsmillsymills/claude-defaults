#!/usr/bin/env bash
# PreToolUse hook (matcher: Bash, exit 2 to block): issue/PR write actions to a
# PUBLIC GitHub repo are blocked until both a standard review and an adversarial
# review have run this session. Those reviews leave per-session markers written
# by mark-review.sh when their subagents complete; this gate refuses the write
# until both markers exist.
#
# Scope: gh issue create/edit/comment/close/reopen/... , gh pr
# create/edit/comment/close/reopen/merge/ready/review, and `gh api` with a
# mutating method against an /issues or /pulls path. Read-only gh (list/view/
# status/diff/checks) is never gated.
#
# Visibility: each write's repos come from its --repo/-R flags and gh api
# repos/<owner>/<repo> paths, else the cwd remote, and `gh repo view --json
# nameWithOwner,visibility` is consulted once per repo identity per session
# (cached on nameWithOwner). The write is exempt only when every one of those
# repos is PRIVATE/INTERNAL. If visibility cannot be confirmed the write is gated
# (fail closed) -- the write itself needs the same network, so an offline session
# was going to fail regardless.
set -uo pipefail

# A security gate must fail closed: without jq it cannot parse the command and so
# cannot tell a benign call from a public write -- refuse rather than allow blind.
command -v jq >/dev/null || {
  echo "BLOCKED: gate cannot parse input (jq unavailable)" >&2
  exit 2
}

input=$(cat)
cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // ""')
sid=$(printf '%s' "$input" | jq -r '.session_id // ""')
# A parsed-but-empty command genuinely means "no Bash command to gate" -> allow.
[ -n "$cmd" ] || exit 0
[ -n "$sid" ] || sid="unknown"
# session_id is untrusted input; sanitize before it reaches a filesystem path
# (mirrors _sanitize in hooks/lib/log_tool_call.py and the other marker writers).
sid="${sid//[^A-Za-z0-9_-]/_}"

# Cheap first bail: any spelling of gh has a g before an h, unless it is built
# from $'...' escapes.
case "$cmd" in *g*h* | *\$\'*) ;; *) exit 0 ;; esac

# The scrubber lives next to this script, which may be reached through a symlink.
src="${BASH_SOURCE[0]}"
[ -L "$src" ] && src=$(readlink "$src")
scrub_awk="$(cd "$(dirname "$src")" 2>/dev/null && pwd)/lib/gate_scrub.awk"
[ -r "$scrub_awk" ] || {
  echo "BLOCKED: gate cannot parse input (missing ${scrub_awk})" >&2
  exit 2
}

# Two readings of the command (see lib/gate_scrub.awk): one tracks quotes,
# comments and heredocs across lines, the other reads line by line. Each misreads
# some case the other gets right, so a write either one shows is gated. When the
# first reading ends inside a quote, its model of the command is wrong, so the
# raw text with quote characters removed is checked as well. Segments split on
# ; & | and newlines, and parentheses become spaces, so `(gh pr ready)` reads as
# plain words.
scrub_fail() {
  echo "BLOCKED: gate cannot parse input (awk failed)" >&2
  exit 2
}
scrubbed=$(LC_ALL=C awk -f "$scrub_awk" <<<"$cmd")
case $? in
0) ;;
3)
  raw="${cmd//$'\\\n'/}"
  raw="${raw//[\"\'\\]/}"
  scrubbed+=$'\n'"$raw"
  ;;
*) scrub_fail ;;
esac
perline=$(LC_ALL=C awk -v perline=1 -f "$scrub_awk" <<<"$cmd") || scrub_fail
# A redirection and its target are not arguments (`gh pr >/dev/null create` runs
# `gh pr create`), so both go; a process substitution's `(` is left in place.
segments=$(sed -E 's/[0-9]*&?(>>?|<>?)[&|]?[[:space:]]*[^[:space:];&|<>()]*/ /g' <<<"${scrubbed}"$'\n'"${perline}")
segments="${segments//[;&|]/$'\n'}"
segments="${segments//[\(\)]/ }"

gh_re='(^|[^[:alnum:]])gh(\.exe)?([[:space:]]+[^;&|]*)?[[:space:]]'
# Flags gh accepts between a noun and its verb (`gh pr -R o/r create`).
noun_flags='([[:space:]]+(-R[[:space:]]*[^[:space:]]+|--repo[[:space:]=]+[^[:space:]]+))*'
# A noun or verb the shell would still expand (`gh pr {create,}`, `gh pr
# cr$()eate`, `gh p? create`) cannot be read here, so it counts as a write.
opaque_re="(^|[^[:alnum:]])gh(\\.exe)?${noun_flags}[[:space:]]+([^[:space:]]*[][\$\`{}?*][^[:space:]]*|(issue|pr|api)${noun_flags}[[:space:]]+[^[:space:]]*[][\$\`{}?*])"
gh_segments=$(grep -E "${gh_re}(issue|pr|api)([[:space:]]|$)|${opaque_re}" <<<"$segments" | sort -u) ||
  exit 0

# Accepted gaps: user-defined gh aliases (e.g. `gh ic` for `issue create`) are not
# resolved, since that means shelling out to `gh alias list` on the hot path, and
# neither are commands built from variables or run through wrappers other than a
# shell's -c and eval (`g=gh; $g pr create`, `xargs gh`, `ssh host gh ...`).
is_write() { # segment
  grep -Eq -- "$opaque_re" <<<"$1" && return 0
  grep -Eq "${gh_re}issue${noun_flags}[[:space:]]+(create|new|edit|comment|close|reopen|delete|lock|unlock|pin|unpin|transfer|develop)([[:space:]]|$)" <<<"$1" && return 0
  grep -Eq "${gh_re}pr${noun_flags}[[:space:]]+(create|new|edit|comment|close|reopen|merge|ready|review|revert|update-branch)([[:space:]]|$)" <<<"$1" && return 0
  grep -Eq "${gh_re}api([[:space:]]|$)" <<<"$1" || return 1
  # graphql mutations create/comment/close without a path or method we'd otherwise
  # match. The payload lives inside quotes (dropped by the scrub), so match the
  # mutation keyword against the original $cmd; a query read from a file cannot
  # be checked, so it counts as a write.
  if grep -Eq "${gh_re}api[[:space:]]+graphql([[:space:]]|$)" <<<"$1"; then
    grep -Eqi '(^|[^[:alnum:]_])mutation([^[:alnum:]_]|$)' <<<"$cmd" && return 0
    grep -Eq -- '(=@|--input)' <<<"$1" && return 0
  fi
  # gh api writes to issues/pulls: an explicit mutating method (-XPOST, -X POST,
  # -iXPOST), or an implied POST via a field flag (-f, -F, -ftitle=x, --field,
  # --raw-field, --input). Paths are matched without case, and an encoded one
  # cannot be read, so it counts.
  grep -Eqi '/(issues|pulls)|%' <<<"$1" || return 1
  grep -Eqi -- '(^|[[:space:]])(-[A-Za-z]*X[[:space:]]*|--method[[:space:]=]+)(POST|PATCH|PUT|DELETE)' <<<"$1" && return 0
  # Fields with only an explicit GET (a search, a filtered list) are a read.
  grep -Eqi -- '(^|[[:space:]])(-[A-Za-z]*X[[:space:]]*|--method[[:space:]=]+)(GET|HEAD)([[:space:]]|$)' <<<"$1" &&
    return 1
  grep -Eq -- '(^|[[:space:]])(-[A-Za-z]*[fF]|--(raw-)?field|--input)' <<<"$1" && return 0
  return 1
}

# Every repo a write segment names: each --repo/-R value (`-R o/r`, `-Ro/r`,
# `--repo=o/r`), each `gh api` repos/<owner>/<repo> path and each
# github.com/<owner>/<repo> URL. A segment naming none writes to the cwd repo,
# recorded as an empty line, unless GH_REPO or a cd could have moved it; those
# and repo-by-ID `repositories/` paths are recorded as `?`, a target whose
# visibility is unknown, as is any graphql write. Taking all of them, not the one gh would pick, means
# text that looks like a flag can only add a target, never replace the real one.
targets_of() { # segment
  local found
  found=$(
    grep -Eo -- '(^|[[:space:]])(--repo[[:space:]=]+|-R[[:space:]=]*)[^[:space:]-][^[:space:]]*' <<<"$1" |
      sed -E 's/^[[:space:]]*(--repo|-R)[[:space:]=]*//'
    grep -Eo '(^|[[:space:]=/])repos/[^/[:space:]]+/[^/[:space:]]+' <<<"$1" | sed -E 's#.*repos/##'
    grep -Eo 'github\.com/[^/[:space:]]+/[^/[:space:][:punct:]]+[^/[:space:]]*' <<<"$1" | sed -E 's#^github\.com/##'
    grep -Eq '(^|[[:space:]=/])repositories/' <<<"$1" && echo '?'
    grep -Eq "${gh_re}api[[:space:]]+graphql([[:space:]]|$)" <<<"$1" && echo '?'
  )
  if [ -n "$found" ]; then
    printf '%s\n' "$found"
  elif grep -Eq '(^|[^[:alnum:]_])(GH_REPO|cd|pushd|popd)([^[:alnum:]_]|$)' <<<"$segments"; then
    printf '?\n'
  else
    printf '\n'
  fi
}

targets=""
while IFS= read -r seg; do
  is_write "$seg" && targets+="$(targets_of "$seg")"$'\n'
done <<<"$gh_segments"
[ -n "$targets" ] || exit 0

state_dir="${HOME}/.claude/state"
mkdir -p "$state_dir" 2>/dev/null || true
# Visibility can change; expire cache entries after a day. SessionEnd cleanup is
# the normal owner -- this sweep is the backstop for crashed sessions.
find "$state_dir" -name 'repovis-*' -type f -mtime +1 -delete 2>/dev/null || true

# Resolve repo identity and visibility in one gh call: "<nameWithOwner>\t<vis>".
# A flagless write resolves identity from the cwd remote. The cache is keyed on
# that identity (not a shared "__cwd__" slot), so cd-ing from a private to a public
# repo can't reuse a stale PRIVATE verdict.
visibility_of() { # repo, or empty for the cwd remote
  local resolved name vis="" key visfile
  if [ -n "$1" ]; then
    resolved=$(gh repo view "$1" --json nameWithOwner,visibility \
      -q '"\(.nameWithOwner)\t\(.visibility)"' 2>/dev/null || true)
  else
    resolved=$(gh repo view --json nameWithOwner,visibility \
      -q '"\(.nameWithOwner)\t\(.visibility)"' 2>/dev/null || true)
  fi
  name="${resolved%%$'\t'*}"
  [ -n "$resolved" ] && [ "$resolved" != "$name" ] && vis="${resolved#*$'\t'}"
  # Key on the resolved identity; an explicit flag is the identity when resolution
  # failed (offline). Without either there is nothing stable to cache against.
  key="${name:-$1}"
  if [ -n "$key" ]; then
    key="${key//[^A-Za-z0-9_.-]/_}"
    visfile="${state_dir}/repovis-${sid}-${key}"
    if [ -n "$vis" ]; then
      printf '%s' "$vis" >"$visfile" 2>/dev/null || true
    elif [ -s "$visfile" ]; then
      vis=$(cat "$visfile" 2>/dev/null || echo "")
    fi
  fi
  printf '%s' "$vis"
}

# Exempt only when every target is not world-visible.
visibility="PRIVATE"
while IFS= read -r target; do
  if [ "$target" = "?" ]; then
    visibility=""
    continue
  fi
  case "$(visibility_of "$target")" in
  PRIVATE | INTERNAL) ;;
  PUBLIC) [ -n "$visibility" ] && visibility="PUBLIC" ;;
  *) visibility="" ;;
  esac
done < <(sort -u <<<"${targets%$'\n'}")

case "$visibility" in
PRIVATE | INTERNAL) exit 0 ;; # not world-visible -> exempt
esac

std="${state_dir}/review-standard-${sid}"
adv="${state_dir}/review-adversarial-${sid}"
[ -f "$std" ] && [ -f "$adv" ] && exit 0

missing=""
[ -f "$std" ] || missing="${missing} standard"
[ -f "$adv" ] || missing="${missing} adversarial"

vis_note="this repo is public"
[ -n "$visibility" ] || vis_note="this repo's visibility could not be confirmed, so it is treated as public"

cat >&2 <<EOF
BLOCKED: writing to a public GitHub repo requires review first.

Missing review(s):${missing}
Reason: ${vis_note}, and a public issue/PR write must pass a standard review and
an adversarial review this session before it goes out.

To satisfy the gate:
  - Standard review:    dispatch the code-reviewer agent on the change.
  - Adversarial review: run /pr-review:review-pr (covers silent-failure-hunter
                        and security review) or dispatch the red-team-reviewer
                        agent. Either writes the adversarial marker.
Each review's subagent completion records its marker automatically; re-run the
gh command afterward. If this repo is actually private, the visibility check
failed (e.g. offline) -- re-run once gh can reach the network.
EOF
exit 2
