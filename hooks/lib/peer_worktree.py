#!/usr/bin/env python3
"""Run a peer command in a new worktree under the primary checkout."""

from __future__ import annotations

from contextlib import contextmanager
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import time

from private_paths import directory, require_stable_parent


def git(*args: str, cwd: Path | None = None) -> str:
    result = subprocess.run(["git", *args], cwd=cwd, check=True, stdout=subprocess.PIPE)
    return os.fsdecode(result.stdout).removesuffix("\n")


def git_with_registration_retry(*args: str, cwd: Path | None = None) -> str:
    """Retry a Git scan that caught another worktree writing its commondir."""
    for delay in (0, 0.025, 0.05, 0.1, 0.2, 0.4):
        if delay:
            time.sleep(delay)
        result = subprocess.run(["git", *args], cwd=cwd, capture_output=True)
        # Translations can put words or punctuation immediately after the filename.
        if result.returncode != 128 or not re.search(
            rb"/worktrees/[^/\n]+/commondir(?![\w./-])", result.stderr
        ):
            break
    sys.stderr.buffer.write(result.stderr)
    result.check_returncode()
    return os.fsdecode(result.stdout).removesuffix("\n")


def registrations(cwd: Path) -> list[list[str]]:
    listing = git_with_registration_retry(
        "worktree", "list", "--porcelain", "-z", cwd=cwd
    )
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


def inside_checkout(path: Path, checkout: Path) -> bool:
    """Match missing registrations by name and existing ancestors by identity."""
    if path.is_relative_to(checkout):
        return True
    if not checkout.exists():
        return False
    return any(
        parent.exists() and parent.samefile(checkout)
        for parent in (path, *path.parents)
    )


def destinations(primary: Path, name: str) -> tuple[Path, Path]:
    """Keep report and scratch directories outside every registered checkout."""
    home = Path(os.environ.get("HOME", ""))
    if not home.is_absolute() or home.resolve(strict=True) != home:
        raise ValueError("set HOME to a physical absolute directory")
    reports = home / ".claude/artifacts" / name
    temporary = Path(os.environ.get("TMPDIR") or "/tmp").resolve(strict=True)
    for row in registrations(primary):
        checkout = Path(row[0].removeprefix("worktree "))
        if inside_checkout(reports, checkout) or inside_checkout(temporary, checkout):
            raise ValueError(
                "choose HOME and TMPDIR outside the repository's checkouts"
            )
    if temporary.samefile(primary.parent):
        raise ValueError(
            "choose a TMPDIR other than the parent of the primary checkout"
        )
    existing = next(parent for parent in reports.parents if parent.exists())
    if existing.samefile(primary.parent):
        raise ValueError(
            "the report directory would add a sibling to the primary checkout"
        )
    return reports, temporary


def check_ignored(primary: Path, name: str) -> None:
    if os.path.lexists(primary / ".worktrees/.git"):
        raise ValueError("the .worktrees directory is itself a checkout")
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
    if os.fstat(fd).st_mode & 0o077:
        raise PermissionError(f"directory is no longer private at {path}")


@contextmanager
def reserve(path: Path, parent: int):
    """Keep the first observed directory identity until the command exits."""
    os.mkdir(path.name, 0o700, dir_fd=parent)
    created = os.stat(path.name, dir_fd=parent, follow_symlinks=False)
    with directory(path.name, parent=parent) as fd:
        if not os.path.samestat(created, os.fstat(fd)):
            raise ValueError(f"directory changed during reservation at {path}")
        check_path(path, fd)
        yield fd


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
    key = f"worktree {peer}"
    rows = [r[:3] for r in registrations(primary) if r[0] == key]
    if rows != [[key, f"HEAD {revision}", f"branch refs/heads/{peer.name}"]]:
        raise ValueError("unexpected peer registration, branch or revision")
    if git("symbolic-ref", "HEAD") != f"refs/heads/{peer.name}":
        raise ValueError("unexpected worktree branch")
    if git("rev-parse", "--verify", "HEAD") != revision:
        raise ValueError("worktree revision changed during registration")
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
        with reserve(peer, pool) as fd:
            os.fchdir(fd)
            os.environ["PWD"] = str(peer)
            git_dir = f"--git-dir={primary / '.git'}"
            # A failed worktree add -b can leave the new branch behind.
            git(git_dir, "branch", peer.name, revision)
            git_with_registration_retry(
                git_dir, "worktree", "add", "-q", "--no-checkout", ".", peer.name
            )
            verify(primary, peer, fd, revision)
            git("read-tree", "-m", "-u", revision)
            with reserve(peer.with_suffix(".output"), pool) as output_fd:
                yield fd, output_fd


@contextmanager
def report_directory(path: Path):
    """Reserve private report storage without following installed directory links."""
    with directory(os.environ["HOME"]) as root:
        require_stable_parent(root)
        with directory(".claude", parent=root, create=True) as claude:
            require_stable_parent(claude)
            with directory("artifacts", parent=claude, create=True) as artifacts:
                if os.fstat(artifacts).st_mode & 0o077:
                    raise PermissionError("make ~/.claude/artifacts private first")
                with reserve(path, artifacts) as fd:
                    yield fd


@contextmanager
def scratch_directory(temporary: Path):
    """Keep the scratch directory open through handoff and verify it before cleanup."""
    scratch = Path(tempfile.mkdtemp(dir=temporary, prefix="peer-"))
    with directory(scratch) as fd:
        try:
            yield scratch, fd
        finally:
            # Never clean a replacement if the command moved its temporary directory.
            check_path(scratch, fd)
            shutil.rmtree(scratch)


def launch(label: str, command: list[str]) -> int:
    """Start the command at the caller's commit and remove its scratch on exit."""
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}", label):
        raise ValueError(
            "use a short alphanumeric label with optional hyphens or underscores"
        )
    primary = primary_checkout()
    revision = git("rev-parse", "--verify", "HEAD")
    name = f"{label}-{secrets.token_hex(6)}"
    reports, temporary = destinations(primary, name)
    peer = primary / ".worktrees" / name
    output = peer.with_suffix(".output")
    with (
        create_peer(primary, peer, revision) as (fd, output_fd),
        report_directory(reports) as report_fd,
        scratch_directory(temporary) as (scratch, scratch_fd),
    ):
        env = dict(
            os.environ,
            CLAUDE_REPORT_DIR=str(reports),
            CLAUDE_OUTPUT_DIR=str(output),
            TMPDIR=str(scratch),
        )
        check_ignored(primary, name)
        verify(primary, peer, fd, revision)
        check_path(reports, report_fd)
        check_path(output, output_fd)
        check_path(scratch, scratch_fd)
        return subprocess.run(command, env=env).returncode


if __name__ == "__main__":
    if len(sys.argv) < 3:
        sys.exit("usage: peer_worktree.py NAME COMMAND [ARG ...]")
    os.umask(0o077)
    try:
        sys.exit(launch(sys.argv[1], sys.argv[2:]))
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f"Cannot start peer worktree. {exc}")
