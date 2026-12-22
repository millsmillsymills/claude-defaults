#!/usr/bin/env python3
"""Run a peer command in a new worktree under the primary checkout."""

from __future__ import annotations

from contextlib import contextmanager
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile

from private_paths import directory, require_stable_parent


def git(*args: str, cwd: Path | None = None) -> str:
    result = subprocess.run(["git", *args], cwd=cwd, check=True, stdout=subprocess.PIPE)
    return os.fsdecode(result.stdout).removesuffix("\n")


def registrations(cwd: Path) -> list[list[str]]:
    listing = git("worktree", "list", "--porcelain", "-z", cwd=cwd)
    return [row.split("\0") for row in listing.split("\0\0") if row]


def primary_checkout() -> Path:
    """Confirm the first registration owns the caller's common Git directory."""
    if any(
        key in os.environ for key in git("rev-parse", "--local-env-vars").splitlines()
    ):
        raise ValueError("unset repository-specific Git environment variables")
    here = Path(git("rev-parse", "--show-toplevel"))
    records = registrations(here)
    if not records or "bare" in records[0]:
        raise ValueError("a non-bare primary checkout is required")
    primary = Path(records[0][0].removeprefix("worktree "))
    common = git("rev-parse", "--path-format=absolute", "--git-common-dir")
    if (
        not primary.is_absolute()
        or (primary / ".git").resolve(strict=True) != primary / ".git"
        or str(primary / ".git") != common
        or git("rev-parse", "--show-toplevel", cwd=primary) != str(primary)
    ):
        raise ValueError("cannot identify the primary checkout")
    for path in (primary, here):
        if sum(row[0] == f"worktree {path}" for row in records) != 1:
            raise ValueError("missing or ambiguous worktree registration")
    return primary


def check_ignored(primary: Path, name: str) -> None:
    if git("ls-files", "-z", "--", ".worktrees", cwd=primary):
        raise ValueError("the primary checkout tracks files under .worktrees")
    for path in (".worktrees/", f".worktrees/{name}", f".worktrees/{name}.output"):
        try:
            git("check-ignore", "-q", "--", path, cwd=primary)
        except subprocess.CalledProcessError as exc:
            raise ValueError(
                "verify that Git ignores /.worktrees/ in the primary checkout"
            ) from exc


def check_path(path: Path, fd: int) -> None:
    if path.resolve(strict=True) != path or not os.path.samestat(
        path.lstat(), os.fstat(fd)
    ):
        raise ValueError(f"reserved directory changed at {path}")


def verify(primary: Path, peer: Path, fd: int, revision: str) -> None:
    """Require Git and the reserved directory to agree before writing any files."""
    check_path(peer, fd)
    if Path.cwd() != peer or (peer / ".git").is_symlink():
        raise ValueError("worktree moved or has a redirected Git directory")
    if git("rev-parse", "--show-toplevel") != str(peer):
        raise ValueError("Git selected a different checkout")
    common = git("rev-parse", "--path-format=absolute", "--git-common-dir")
    if common != str(primary / ".git"):
        raise ValueError("worktree belongs to a different repository")
    if git("symbolic-ref", "HEAD") != f"refs/heads/{peer.name}":
        raise ValueError("unexpected worktree branch")
    key = f"worktree {peer}"
    rows = [r[:3] for r in registrations(primary) if r[0] == key]
    if rows != [[key, f"HEAD {revision}", f"branch refs/heads/{peer.name}"]]:
        raise ValueError("unexpected peer registration, branch or revision")
    check_path(peer, fd)


@contextmanager
def create_peer(primary: Path, peer: Path, revision: str):
    """Pin the new directory as cwd so a later symlink cannot redirect the command."""
    check_ignored(primary, peer.name)
    with (
        directory(primary) as root,
        directory(".worktrees", parent=root, create=True) as pool,
    ):
        require_stable_parent(root)
        require_stable_parent(pool)
        os.mkdir(peer.name, 0o700, dir_fd=pool)
        with directory(peer.name, parent=pool) as fd:
            os.fchdir(fd)
            os.environ["PWD"] = str(peer)
            check_path(peer, fd)
            git(
                f"--git-dir={primary / '.git'}",
                "worktree",
                "add",
                "-q",
                "--no-checkout",
                "-b",
                peer.name,
                ".",
                revision,
            )
            verify(primary, peer, fd, revision)
            git("read-tree", "-m", "-u", revision)
            os.mkdir(f"{peer.name}.output", 0o700, dir_fd=pool)
            yield fd


def report_directory(name: str) -> Path:
    home = Path(os.environ.get("HOME", ""))
    if not home.is_absolute() or home.resolve(strict=True) != home:
        raise ValueError("set HOME to an absolute directory")
    with directory(home) as root:
        require_stable_parent(root)
        with directory(".claude", parent=root, create=True) as claude:
            require_stable_parent(claude)
            with directory("artifacts", parent=claude, create=True) as artifacts:
                if os.fstat(artifacts).st_mode & 0o077:
                    raise PermissionError("make ~/.claude/artifacts private first")
                os.mkdir(name, 0o700, dir_fd=artifacts)
    return home / ".claude/artifacts" / name


def launch(label: str, command: list[str]) -> int:
    """Start the command at the caller's commit and remove its scratch on exit."""
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}", label):
        raise ValueError(
            "use a short alphanumeric label with optional hyphens or underscores"
        )
    primary = primary_checkout()
    revision = git("rev-parse", "--verify", "HEAD")
    temporary = Path(os.environ.get("TMPDIR") or "/tmp").resolve(strict=True)
    if temporary.is_relative_to(primary) or temporary == primary.parent:
        raise ValueError(
            "choose a temporary directory outside the checkout and its parent"
        )
    name = f"{label}-{secrets.token_hex(6)}"
    peer = primary / ".worktrees" / name
    output = peer.with_suffix(".output")
    with (
        create_peer(primary, peer, revision) as fd,
        tempfile.TemporaryDirectory(dir=temporary, prefix="peer-") as scratch,
    ):
        reports = report_directory(name)
        env = dict(
            os.environ,
            CLAUDE_REPORT_DIR=str(reports),
            CLAUDE_OUTPUT_DIR=str(output),
            TMPDIR=scratch,
        )
        with directory(reports) as report_fd, directory(output) as output_fd:
            check_ignored(primary, name)
            verify(primary, peer, fd, revision)
            check_path(reports, report_fd)
            check_path(output, output_fd)
            return subprocess.run(command, env=env).returncode


if __name__ == "__main__":
    if len(sys.argv) < 3:
        sys.exit("usage: peer_worktree.py NAME COMMAND [ARG ...]")
    os.umask(0o077)
    try:
        sys.exit(launch(sys.argv[1], sys.argv[2:]))
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f"Cannot start peer worktree. {exc}")
