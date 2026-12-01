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

Opt-out: a repo whose root is listed in ~/.claude/push-main-allowlist (one
absolute path per line, `#` comments) may push to main/master. The list lives
outside every repo so a repo cannot exempt itself, and the exemption is
narrow on purpose: the whole command must be one plain `git push` (no other
segment, wrapper, env prefix or git-level option), its only flags are
-u/--set-upstream/-q/--quiet/-v/--verbose, its remote is a configured remote
name, no GIT_DIR-style variable is set, and the session cwd from the envelope
and the hook's own cwd resolve to the same listed repo root.

Exit 2 blocks; exit 0 allows. Malformed input fails open; a matcher crash fails
closed and is logged loudly, mirroring safety-block.py.
"""

from __future__ import annotations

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
_GIT_REDIRECT_ENV = ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR")


def _allowlisted_roots() -> set[Path]:
    """Repo roots from ~/.claude/push-main-allowlist; empty if the file is absent."""
    path = Path.home() / ".claude" / _ALLOWLIST_NAME
    try:
        text = path.read_text()
    except FileNotFoundError:
        return set()
    roots: set[Path] = set()
    for raw in text.splitlines():
        line = raw.split("#", 1)[0].strip()
        if line:
            roots.add(Path(line).expanduser().resolve())
    return roots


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


def _is_plain_push(seg: list[str]) -> bool:
    """True if `seg` is literally `git push [safe flags] [remote [refspecs]]`.

    Rejects env prefixes, launchers and git-level options (all sit before
    `push`), unknown flags such as --repo/--all/--mirror, and a remote that is
    not a configured remote name (a URL or path would push somewhere else).
    """
    if seg[:2] != ["git", "push"]:
        return False
    args = seg[2:]
    flags = [t for t in args if t.startswith("-")]
    if any(f not in _SAFE_PUSH_FLAGS for f in flags):
        return False
    positionals = [t for t in args if not t.startswith("-")]
    if not positionals:
        return True
    remotes = _git(["remote"])
    return remotes is not None and positionals[0] in remotes.split()


def _is_allowlisted(segs: list[list[str]], session_cwd: str | None) -> bool:
    """True if this command is a plain push from a listed repo.

    The hook cannot see shell state, so it trusts only the narrowest shape: a
    single plain push segment, no GIT_DIR-style variable in the environment,
    and the envelope's session cwd agreeing with the hook's own cwd.
    """
    if len(segs) != 1 or not _is_plain_push(segs[0]):
        return False
    if any(os.environ.get(var) for var in _GIT_REDIRECT_ENV):
        return False
    if not session_cwd:
        return False
    root = _repo_root()
    if root is None or _repo_root(session_cwd) != root:
        return False
    return root in _allowlisted_roots()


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


def scan(cmd: str, session_cwd: str | None = None) -> bool:
    """True if the command pushes to a protected branch of a non-listed repo."""
    segs = list(iter_segments(cmd))
    if not any(_is_push_to_protected(seg) for seg in segs):
        return False
    return not _is_allowlisted(segs, session_cwd)


def main() -> int:
    envelope = read_envelope()
    cmd = command_of(envelope)
    if not cmd:
        return 0
    session_cwd = envelope.get("cwd") if envelope else None
    if not isinstance(session_cwd, str):
        session_cwd = None
    try:
        hit = scan(cmd, session_cwd)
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
        return block("Use feature branches, not direct push to main")
    return 0


if __name__ == "__main__":
    sys.exit(main())
