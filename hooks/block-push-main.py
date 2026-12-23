#!/usr/bin/env python3
"""PreToolUse(Bash) hook: block any direct push to main/master.

Broader than safety-block.py (which only blocks *force*-pushes): this enforces
the project policy of no direct push to main/master at all. It shares cmdscan's
tokenizer, so a payload tucked inside `bash -c '...'` and unspaced separators
are unwrapped and checked too -- the previous shell guard stripped quoted
strings with `sed`, which any wrapper defeated. It also catches a *bare*
`git push` (no refspec): if the current branch resolves to main/master, that
push goes to a protected branch and is blocked.

Does NOT cover force-push or production branches -- that's safety-block.py's job.

Listed repos: ~/.claude/push-main-allowlist pairs an absolute repo root with
the one push URL that repo may push main to (`<root> <push-url>` per line, `#`
comments). A matching push is not blocked but asks the user to approve it, so
an entry added behind the user's back still cannot push main unattended. The
hook cannot see shell state, so the prompt replaces the block only for a narrow
shape: the whole command is one `git push <remote> <refspec>...` with
plain-character arguments (no shell expansion) and only -u/-q/-v style flags,
every resolved push URL of <remote> equals the listed URL, no refspec deletes a
branch, no git redirect, config or transport variable is set, no git config
overrides the transport, and the envelope cwd and the hook's own cwd resolve to
the listed root. A repo's own contents cannot add it to the list, and a Bash
command that names the list is blocked unless it only reads it.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))

from cmdscan import (  # noqa: E402  # ty: ignore[unresolved-import]
    command_index,
    iter_segments,
)
from guard_io import (  # noqa: E402  # ty: ignore[unresolved-import]
    block,
    fail_closed,
    fail_closed_unverified,
    command_of,
    read_envelope,
)


class _BranchResolutionError(Exception):
    """git itself could not be run or answered, so the current branch is
    unknown. Raised (not collapsed to None) so a bare push fails closed rather
    than silently allowing a possible push to a protected branch."""


_PROTECTED = ("main", "master")
_ALLOWLIST_NAME = "push-main-allowlist"
# git-level options (before the `push` subcommand) that consume the next token
# as their value, so it must be skipped when locating `push`.
_GIT_OPTS_WITH_VALUE = {
    "-C",
    "-c",
    "--git-dir",
    "--work-tree",
    "--namespace",
    "--exec-path",
}


def _push_dest(ref: str) -> str:
    """The destination branch of a push refspec (the part after the last ':').

    Strips a leading `+` (force refspec) and a `refs/heads/` prefix, so
    `HEAD:main`, `+main`, and `refs/heads/main` all resolve to `main`, while
    `main:feature` (pushing main INTO feature) resolves to `feature`.
    """
    dest = ref.lstrip("+").rsplit(":", 1)[-1]
    prefix = "refs/heads/"
    if dest.startswith(prefix):
        dest = dest[len(prefix) :]
    return dest


def _current_branch() -> str | None:
    """The checked-out branch name.

    Returns None where a bare push legitimately cannot reach a protected branch:
    outside a repo, or on a detached HEAD. Raises `_BranchResolutionError` when
    git could not be run or failed for any other reason -- that is a verification
    failure, not a clean "no branch", so the caller fails closed.

    git runs under `LC_ALL=C` so the outside-a-repo case is detected by git's
    English diagnostic regardless of the user's locale -- otherwise a non-English
    git would fail closed (block) a bare push run outside any repo.
    """
    try:
        out = subprocess.run(
            ["git", "rev-parse", "--abbrev-ref", "HEAD"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
            env={**os.environ, "LC_ALL": "C"},
        )
    except (OSError, subprocess.SubprocessError) as exc:
        raise _BranchResolutionError("git could not be run") from exc
    if out.returncode != 0:
        if "not a git repository" in out.stderr.lower():
            return None
        raise _BranchResolutionError(f"git rev-parse failed (rc={out.returncode})")
    branch = out.stdout.strip()
    if not branch or branch == "HEAD":  # empty, or a detached HEAD
        return None
    return branch


def _push_args(seg: list[str]) -> list[str] | None:
    """Tokens after `push` in a `git push ...` segment, or None if not one.

    Skips launcher prefixes and git-level options (and the value of those that
    take one), so `sudo git -C /repo push origin main` is recognized.
    """
    i = command_index(seg, "git")
    if i < 0:
        return None
    j = i + 1
    while j < len(seg) and seg[j].startswith("-"):
        if seg[j] in _GIT_OPTS_WITH_VALUE:
            j += 1
        j += 1
    if j >= len(seg) or seg[j] != "push":
        return None
    return seg[j + 1 :]


def _refspecs(args: list[str]) -> list[str]:
    """The refspec positionals in `git push` args.

    The first positional is normally the remote and is dropped -- unless
    `--repo[=]<remote>` supplied the remote, in which case every positional is a
    refspec (`git push --repo=origin main` pushes `main`, not to a remote named
    `main`). `--repo`'s separate-token value is consumed, not counted.
    """
    repo_supplied = False
    remote_seen = False
    skip_value = False
    refspecs: list[str] = []
    for token in args:
        if skip_value:
            skip_value = False
            continue
        if token == "--repo":
            repo_supplied = True
            skip_value = True
            continue
        if token.startswith("--repo="):
            repo_supplied = True
            continue
        if token.startswith("-"):
            continue
        if not repo_supplied and not remote_seen:
            remote_seen = True
            continue
        refspecs.append(token)
    return refspecs


_SAFE_PUSH_FLAGS = {"-u", "--set-upstream", "-q", "--quiet", "-v", "--verbose"}
# Any shell-active character ($ ` ( < { * ...) or a leading + (force refspec)
# fails this, so the exempt command cannot smuggle a second command or a flag.
_PLAIN_ARG = re.compile(r"[A-Za-z0-9._/:@^-]+")
_GIT_ENV_OVERRIDES = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_CONFIG",
    "GIT_CONFIG_GLOBAL",
    "GIT_CONFIG_SYSTEM",
    "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_COUNT",
    "GIT_SSH",
    "GIT_SSH_COMMAND",
    "GIT_PROXY_COMMAND",
)
# Config that swaps the transport, rewrites the URL, or runs hooks from
# elsewhere, so the push could go somewhere other than the checked URL.
_TRANSPORT_CONFIG = (
    r"^(core\.sshcommand|remote\..*\.(vcs|receivepack)|url\..*|http\..*proxy"
    r"|core\.hookspath)$"
)
_READ_ONLY_COMMANDS = {"cat", "head", "tail", "less", "grep", "rg", "wc"}


def _allowlist() -> dict[Path, str]:
    """`root -> push URL` from ~/.claude/push-main-allowlist; empty if absent.

    Lines that are not an absolute path followed by a URL are ignored, so a
    relative entry such as `.` can never match every repo.
    """
    path = Path.home() / ".claude" / _ALLOWLIST_NAME
    try:
        text = path.read_text()
    except FileNotFoundError:
        return {}
    entries: dict[Path, str] = {}
    for raw in text.splitlines():
        fields = raw.split("#", 1)[0].split()
        if len(fields) == 2 and Path(fields[0]).expanduser().is_absolute():
            entries[Path(fields[0]).expanduser().resolve()] = fields[1]
    return entries


def _git(args: list[str], cwd: str | None = None) -> str | None:
    """stdout of a git command, or None if git failed or could not run."""
    try:
        out = subprocess.run(
            ["git", *args],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
            cwd=cwd,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return out.stdout if out.returncode == 0 else None


def _repo_root(cwd: str | None = None) -> Path | None:
    """Top level of the repo at `cwd` (default: this process's cwd)."""
    out = _git(["rev-parse", "--show-toplevel"], cwd)
    return Path(out.strip()).resolve() if out and out.strip() else None


def _plain_push_remote(seg: list[str]) -> str | None:
    """The remote of a literal `git push [safe flags] <remote> <refspec>...`.

    None for anything else: env prefixes, launchers or git-level options (all
    sit before `push`), unknown flags, a bare push (its remote comes from
    config), or any argument with shell-active characters.
    """
    if seg[:2] != ["git", "push"]:
        return None
    args = seg[2:]
    if not all(_PLAIN_ARG.fullmatch(t) for t in args):
        return None
    if any(t.startswith("-") and t not in _SAFE_PUSH_FLAGS for t in args):
        return None
    positionals = [t for t in args if not t.startswith("-")]
    if len(positionals) < 2:
        return None
    # `:main` (empty source) deletes the remote branch.
    if any(ref.startswith(":") for ref in positionals[1:]):
        return None
    return positionals[0]


def _transport_config_set() -> bool:
    """True if any git config overrides the transport, or git config errors.

    `git config --get-regexp` exits 1 for no match; anything else but 0 is an
    error, which counts as set so the exemption fails closed.
    """
    try:
        out = subprocess.run(
            ["git", "config", "--get-regexp", _TRANSPORT_CONFIG],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return True
    return out.returncode != 1


def _is_allowlisted(segs: list[list[str]], session_cwd: str | None) -> bool:
    """True if this command is a plain push from a listed repo to its listed URL."""
    if len(segs) != 1:
        return False
    remote = _plain_push_remote(segs[0])
    if remote is None or not session_cwd:
        return False
    if any(var in os.environ for var in _GIT_ENV_OVERRIDES):
        return False
    root = _repo_root()
    if root is None or _repo_root(session_cwd) != root:
        return False
    url = _allowlist().get(root)
    if url is None or _transport_config_set():
        return False
    push_urls = _git(["remote", "get-url", "--push", "--all", remote])
    return push_urls is not None and set(push_urls.split()) == {url}


def _is_push_to_protected(seg: list[str]) -> bool:
    """True if `seg` is a `git push` reaching main/master, bare push included."""
    args = _push_args(seg)
    if args is None:
        return False
    # `--all`/`--mirror` push every local branch, main/master included.
    if any(t in ("--all", "--mirror") for t in args):
        return True
    refspecs = _refspecs(args)
    if refspecs:
        protected = any(_push_dest(r) in _PROTECTED for r in refspecs)
    else:
        # Bare push (no refspec): the current branch is the destination.
        protected = _current_branch() in _PROTECTED
    return protected


def writes_allowlist(cmd: str) -> bool:
    """True if the command names the allowlist other than to read it.

    Reading means every segment runs a read-only viewer with no `>` redirect;
    anything else that mentions the file (cp, tee, sed -i, a wrapper) counts.
    """
    segs = list(iter_segments(cmd))
    tokens = [t for seg in segs for t in seg]
    if _ALLOWLIST_NAME not in cmd and not any(_ALLOWLIST_NAME in t for t in tokens):
        return False
    if any(">" in t for t in tokens):
        return True
    return not all(seg and seg[0] in _READ_ONLY_COMMANDS for seg in segs)


def scan(cmd: str, session_cwd: str | None = None) -> str | None:
    """The decision for a push to a protected branch, or None for any other command.

    "ask" when the push is a plain one from a listed repo, otherwise "block".
    """
    segs = list(iter_segments(cmd))
    if not any(_is_push_to_protected(seg) for seg in segs):
        return None
    return "ask" if _is_allowlisted(segs, session_cwd) else "block"


def ask(reason: str) -> int:
    """Print a PreToolUse "ask" decision so the user must approve the command."""
    decision = {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "ask",
            "permissionDecisionReason": f"block-push-main.py: {reason}",
        }
    }
    print(json.dumps(decision))
    return 0


def main() -> int:
    envelope = read_envelope()
    cmd = command_of(envelope)
    if not cmd:
        return 0
    session_cwd = envelope.get("cwd") if envelope else None
    if not isinstance(session_cwd, str):
        session_cwd = None
    try:
        if writes_allowlist(cmd):
            return block(
                f"~/.claude/{_ALLOWLIST_NAME} is user-maintained; only a plain read "
                "(cat/head/tail/less/grep/rg/wc) is allowed. Ask the user to edit it."
            )
        decision = scan(cmd, session_cwd)
    except _BranchResolutionError as exc:
        return fail_closed_unverified(
            "block-push-main.py",
            "Cannot resolve the current branch to check a bare push; refusing "
            "out of caution. Rerun, or push an explicit non-protected refspec.",
            exc,
        )
    except Exception as exc:  # noqa: BLE001 -- fail closed + loud
        return fail_closed("block-push-main.py", exc)
    if decision == "ask":
        return ask(
            f"this repo is listed in ~/.claude/{_ALLOWLIST_NAME}, "
            "so a push to main needs your approval"
        )
    if decision == "block":
        return block("Use feature branches, not direct push to main")
    return 0


if __name__ == "__main__":
    sys.exit(main())
