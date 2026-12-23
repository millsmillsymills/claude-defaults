#!/usr/bin/env python3
"""Install private empty scaffolding and safely write local guard diagnostics."""

import contextlib
import datetime
import hashlib
import os
import stat
import sys

DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
SAFE_MCP = b'{\n  "mcpServers": {}\n}\n'
MCP_NAME = ".mcp.json"
MANIFEST_NAME = ".claude-defaults-install.manifest"


@contextlib.contextmanager
def directory(name, *, parent=None, create=False):
    if create:
        try:
            os.mkdir(name, 0o700, dir_fd=parent)
        except FileExistsError:
            pass
    fd = os.open(name, DIR_FLAGS, dir_fd=parent)
    try:
        if os.fstat(fd).st_uid != os.geteuid():
            raise PermissionError("directory is not owned by the current user")
        yield fd
    finally:
        os.close(fd)


def require_stable_parent(fd):
    if stat.S_IMODE(os.fstat(fd).st_mode) & 0o022:
        raise PermissionError("parent directory is writable by group or other users")


def protect_logs(fd):
    original = stat.S_IMODE(os.fstat(fd).st_mode)
    private = original & 0o700
    if private != original:
        os.fchmod(fd, private)
    if stat.S_IMODE(os.fstat(fd).st_mode) & 0o077:
        raise PermissionError("could not verify private directory mode")


def write_all(fd, content):
    while content:
        size = os.write(fd, content)
        if size <= 0:
            raise OSError("short write")
        content = content[size:]


@contextlib.contextmanager
def append_private(parent, name):
    flags = os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
    fd = os.open(name, flags, 0o600, dir_fd=parent)
    try:
        info = os.fstat(fd)
        if (
            not stat.S_ISREG(info.st_mode)
            or info.st_uid != os.geteuid()
            or info.st_nlink != 1
        ):
            raise PermissionError(
                "append destination is not an owner-owned regular file"
            )
        if stat.S_IMODE(info.st_mode) & 0o077:
            raise PermissionError("append destination is not private")
        yield fd
    finally:
        os.close(fd)


def create_mcp(home, home_fd):
    try:
        os.stat(MCP_NAME, dir_fd=home_fd, follow_symlinks=False)
    except FileNotFoundError:
        pass
    else:
        print("existing")
        return

    with directory(".claude", parent=home_fd, create=True) as claude:
        require_stable_parent(claude)
        with append_private(claude, MANIFEST_NAME) as manifest:
            flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
            try:
                fd = os.open(MCP_NAME, flags, 0o600, dir_fd=home_fd)
            except FileExistsError:
                print("existing")
                return
            try:
                write_all(fd, SAFE_MCP)
                manifest_line = f"created {os.path.join(home, MCP_NAME)} {hashlib.sha256(SAFE_MCP).hexdigest()}\n"
                write_all(manifest, os.fsencode(manifest_line))
            finally:
                os.close(fd)
    print("created")


GUARD_NAMES = {
    "safety-block.py",
    "block-rm-rf.py",
    "block-push-main.py",
    "block-research-env-clobber.py",
    "gate-public-review.sh",
    "secret-exposure-guard.py",
}
GUARD_TAGS = {
    "not-found",
    "scan-error",
    "unverified",
    "timed-out",
    "bad-input",
    "bad-output",
}


def guard_diagnostic(name, tag):
    name = name if name in GUARD_NAMES else "unknown-guard"
    tag = tag if tag in GUARD_TAGS else "unknown-error"
    stamp = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
    with directory(os.environ["HOME"]) as home:
        require_stable_parent(home)
        with directory(".claude", parent=home) as claude:
            require_stable_parent(claude)
            with directory("logs", parent=claude) as logs:
                if stat.S_IMODE(os.fstat(logs).st_mode) & 0o077:
                    raise PermissionError("log directory is not private")
                with append_private(logs, "hook-errors.log") as fd:
                    write_all(fd, f"{stamp} {name} {tag}\n".encode("ascii"))


def run():
    mode = sys.argv[1]
    if mode == "guard-skip":
        guard_diagnostic(*sys.argv[2:])
        return
    home = os.environ["HOME"]
    with directory(home) as home_fd:
        require_stable_parent(home_fd)
        if mode == "mcp":
            create_mcp(home, home_fd)
            return
        create = mode == "logs-install"
        with directory(".claude", parent=home_fd, create=create) as claude:
            require_stable_parent(claude)
            with directory("logs", parent=claude, create=create) as logs:
                if create:
                    protect_logs(logs)
                elif stat.S_IMODE(os.fstat(logs).st_mode) & 0o077:
                    raise PermissionError("log directory is not private")


if __name__ == "__main__":
    try:
        run()
    except (KeyError, IndexError, OSError) as exc:
        # Never include payloads or resolved path/link targets.
        message = (
            exc.strerror
            if isinstance(exc, OSError) and exc.strerror
            else "owner/type/private-mode check failed"
        )
        print(f"Refusing unsafe private path: {message}.", file=sys.stderr)
        sys.exit(1)
