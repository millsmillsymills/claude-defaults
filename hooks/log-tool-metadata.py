#!/usr/bin/env python3
"""Write an optional fixed-schema tool-completion marker, never tool content."""

import datetime as dt
import fcntl
import json
import os
import re
import stat
import sys

MAX_EVENT_BYTES = 1024 * 1024
MAX_DAY_BYTES = 1024 * 1024
DIRECTORY_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
NAME = re.compile(r"tool-metadata-(\d{4}-\d{2}-\d{2})\.jsonl", re.ASCII)
CATEGORIES = {
    "Bash": "shell",
    "Read": "read",
    "Grep": "read",
    "Glob": "read",
    "Edit": "write",
    "Write": "write",
    "MultiEdit": "write",
    "NotebookEdit": "write",
    "Agent": "agent",
    "Task": "agent",
}


def tool_class(name):
    if not isinstance(name, str):
        return "other"
    if name.startswith("mcp__"):
        return "mcp"
    return CATEGORIES.get(name, "other")


def private(st, file_type):
    return (
        file_type(st.st_mode) and st.st_uid == os.geteuid() and st.st_mode & 0o077 == 0
    )


def prune(directory, cutoff):
    for name in os.listdir(directory):
        match = NAME.fullmatch(name)
        if not match:
            continue
        try:
            day = dt.date.fromisoformat(match[1])
            st = os.stat(name, dir_fd=directory, follow_symlinks=False)
            if day < cutoff and private(st, stat.S_ISREG) and st.st_nlink == 1:
                os.unlink(name, dir_fd=directory)
        except (OSError, ValueError):
            continue


def append(directory, day, row):
    name = f"tool-metadata-{day.isoformat()}.jsonl"
    fd = os.open(
        name,
        os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW | os.O_NONBLOCK,
        0o600,
        dir_fd=directory,
    )
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        st = os.fstat(fd)
        if (
            private(st, stat.S_ISREG)
            and st.st_nlink == 1
            and st.st_size + len(row) <= MAX_DAY_BYTES
        ):
            os.write(fd, row)
    finally:
        os.close(fd)


def record(data):
    retain = os.environ.get("CLAUDE_DEFAULTS_METADATA_RETAIN_DAYS", "30")
    if not re.fullmatch(r"[1-9][0-9]{0,2}", retain, re.ASCII) or int(retain) > 365:
        return
    row = (
        json.dumps(
            {
                "schema_version": 1,
                "event": "tool_completed",
                "tool_class": tool_class(data.get("tool_name")),
            },
            separators=(",", ":"),
        ).encode("ascii")
        + b"\n"
    )
    day = dt.datetime.now(dt.timezone.utc).date()
    parent = os.open(os.path.join(os.environ["HOME"], ".claude"), DIRECTORY_FLAGS)
    try:
        try:
            os.mkdir("tool-metadata", 0o700, dir_fd=parent)
        except FileExistsError:
            pass
        directory = os.open("tool-metadata", DIRECTORY_FLAGS, dir_fd=parent)
        try:
            if private(os.fstat(directory), stat.S_ISDIR):
                append(directory, day, row)
                prune(directory, day - dt.timedelta(days=int(retain) - 1))
        finally:
            os.close(directory)
    finally:
        os.close(parent)


def main():
    if os.environ.get("CLAUDE_DEFAULTS_TOOL_LOG") != "metadata":
        return
    try:
        payload = sys.stdin.buffer.read(MAX_EVENT_BYTES + 1)
        if len(payload) > MAX_EVENT_BYTES:
            return
        data = json.loads(payload)
        if isinstance(data, dict) and data.get("hook_event_name") == "PostToolUse":
            record(data)
    except (OSError, KeyError, ValueError, RecursionError):
        # Diagnostics cannot affect permission decisions; never echo payloads.
        pass


if __name__ == "__main__":
    main()
