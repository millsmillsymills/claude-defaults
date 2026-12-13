#!/usr/bin/env python3
"""PreToolUse(Bash) hook: require approval for direct pushes to main/master.

Broader than safety-block.py (which only blocks *force*-pushes): this enforces
the project policy of no automatic push to main/master. It shares cmdscan's
tokenizer, so a payload tucked inside `bash -c '...'` and unspaced separators
are unwrapped and checked too -- the previous shell guard stripped quoted
strings with `sed`, which any wrapper defeated. It also catches a *bare*
`git push` (no refspec): if the current branch resolves to main/master, that
push goes to a protected branch and requires approval.

Does NOT cover force-push or production branches -- that's safety-block.py's job.

Protected pushes return Claude Code's `permissionDecision: "ask"`, including
when a broad Bash allow rule would otherwise approve them automatically. This
keeps the authorization decision in the per-command user approval channel;
there is no agent-writable file that can grant a standing exemption. Commands
that do not push to a protected branch produce no decision and continue through
the normal permission flow.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))

from cmdscan import (  # noqa: E402  # ty: ignore[unresolved-import]
    command_index,
    iter_segments,
)
from guard_io import (  # noqa: E402  # ty: ignore[unresolved-import]
    command_of,
    fail_closed,
    fail_closed_unverified,
    read_envelope,
)


class _BranchResolutionError(Exception):
    """git itself could not be run or answered, so the current branch is
    unknown. Raised (not collapsed to None) so a bare push fails closed rather
    than silently allowing a possible push to a protected branch."""


_PROTECTED = ("main", "master")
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


def scan(cmd: str) -> bool:
    """True if the command pushes to a protected branch."""
    return any(_is_push_to_protected(seg) for seg in iter_segments(cmd))


def _ask_user() -> None:
    """Require an explicit user decision for this protected push."""
    print(
        json.dumps(
            {
                "hookSpecificOutput": {
                    "hookEventName": "PreToolUse",
                    "permissionDecision": "ask",
                    "permissionDecisionReason": (
                        "Direct pushes to main/master require explicit user approval. "
                        "Prefer a feature branch and pull request."
                    ),
                }
            }
        )
    )


def main() -> int:
    envelope = read_envelope()
    cmd = command_of(envelope)
    if not cmd:
        return 0
    try:
        hit = scan(cmd)
    except _BranchResolutionError as exc:
        return fail_closed_unverified(
            "block-push-main.py",
            "Cannot resolve the current branch to check a bare push; refusing "
            "out of caution. Rerun, or push an explicit non-protected refspec.",
            exc,
        )
    except Exception as exc:  # noqa: BLE001 -- fail closed + loud
        return fail_closed("block-push-main.py", exc)
    if hit:
        _ask_user()
    return 0


if __name__ == "__main__":
    sys.exit(main())
