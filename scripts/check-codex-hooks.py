#!/usr/bin/env python3
"""Check that every command in a Codex hooks.json points at something that runs.

Codex runs each hook command with the shell. A command whose script is missing
exits 127 ("command not found"), Codex reports "hook exited with code 127" on
every matching tool call, and the tool call goes ahead anyway, so a guard that
never ran looks like a noisy but harmless warning. This happens when a hooks
file is copied from ~/.claude/settings.json (for example by an import from
Claude Code) with its paths rewritten to ~/.codex but the scripts left behind.

The check reads $CODEX_HOME/hooks.json (default ~/.codex/hooks.json), or the
file given with --file, and for each command hook:

  FAIL  the program or script it runs does not exist, is not executable when
        run directly, or is not on PATH; or the command runs run-hook.sh and
        the hook it names is in neither place run-hook.sh looks.
  WARN  the script path is relative, so it resolves against the session's
        working directory and breaks in any other directory.
  SKIP  the command is a shell expression or uses a variable this check
        cannot expand (for example $PLUGIN_ROOT); it is reported, not judged.
        A shell expression still fails when a script path it spells out
        (from $HOME, $CODEX_HOME, ~ or /, ending in .sh or .py) is missing.

run-hook.sh looks for the hook it names first in ~/.claude/hooks/ and then
beside its own resolved location, and it writes its logs under ~/.claude.
Codex hooks that go through it therefore depend on the Claude install; the
check says so once when it sees one.

Only reads files. Exit 0 when nothing fails (including when there is no hooks
file), 1 when any command fails or the file cannot be read, 2 on bad usage.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import shutil
import sys
from pathlib import Path

INTERPRETERS = {
    "bash",
    "sh",
    "zsh",
    "dash",
    "python",
    "python3",
    "node",
    "perl",
    "ruby",
}
SHELL_WORDS = {
    "if",
    "then",
    "for",
    "while",
    "until",
    "case",
    "[",
    "[[",
    "{",
    "!",
    "exec",
}
SHELL_OPERATORS = {";", "&&", "||", "|", "&", ">", ">>", "<", "2>", "2>&1"}
ASSIGNMENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
VARIABLE = re.compile(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?")
# A script path written out inside a shell expression: one that starts at
# $HOME, $CODEX_HOME, ~ or / (not after another variable) and ends in .sh/.py.
EMBEDDED_SCRIPT = re.compile(
    r"(?:\$\{?(?:HOME|CODEX_HOME)\}?|~|(?<![\w}$]))/[^\s\"';|&()<>]*\.(?:sh|py)\b"
)


def hooks_file(path_arg: str | None) -> Path:
    if path_arg:
        return Path(path_arg)
    codex_home = os.environ.get("CODEX_HOME") or os.path.join(
        os.path.expanduser("~"), ".codex"
    )
    return Path(codex_home) / "hooks.json"


def commands(node: object, event: str = "") -> list[tuple[str, str]]:
    """Every (event, command) pair in a hooks document, wherever it sits."""
    found: list[tuple[str, str]] = []
    if isinstance(node, dict):
        cmd = node.get("command")
        if isinstance(cmd, str) and node.get("type", "command") == "command":
            found.append((event, cmd))
        for key, value in node.items():
            inner = key if isinstance(key, str) and key[:1].isupper() else event
            found.extend(commands(value, inner))
    elif isinstance(node, list):
        for item in node:
            found.extend(commands(item, event))
    return found


def expand(word: str, env: dict[str, str]) -> str | None:
    """Expand ~, $HOME, ${CODEX_HOME} and the like; None if a variable is unknown."""
    if word.startswith("~/") or word == "~":
        word = env["HOME"] + word[1:]
    missing = [name for name in VARIABLE.findall(word) if name not in env]
    if missing:
        return None
    return VARIABLE.sub(lambda m: env[m.group(1)], word)


def run_hook_dirs(script: Path, env: dict[str, str]) -> list[Path]:
    """The two places run-hook.sh looks for the hook it is asked to run."""
    return [Path(env["HOME"]) / ".claude" / "hooks", script.resolve().parent]


def check_expression(cmd: str, env: dict[str, str]) -> tuple[str, str, bool]:
    """A shell expression is not run here; only scripts it names are checked."""
    missing = []
    for match in EMBEDDED_SCRIPT.finditer(cmd):
        path = expand(match.group(0), env)
        if (
            path
            and os.path.isabs(path)
            and not os.path.exists(path)
            and path not in missing
        ):
            missing.append(path)
    uses_run_hook = "run-hook.sh" in cmd
    if missing:
        return (
            "FAIL",
            "shell expression names scripts that do not exist: " + ", ".join(missing),
            uses_run_hook,
        )
    return (
        "SKIP",
        "shell expression; scripts it names exist, the rest is not checked",
        uses_run_hook,
    )


def check(cmd: str, env: dict[str, str]) -> tuple[str, str, bool]:
    """Return (status, detail, uses_run_hook) for one hook command."""
    if "$(" in cmd or "`" in cmd:
        return check_expression(cmd, env)
    try:
        words = shlex.split(cmd)
    except ValueError as exc:
        return "SKIP", f"cannot split command ({exc}), not checked", False
    if not words:
        return "FAIL", "empty command", False
    if words[0] in SHELL_WORDS or any(w in SHELL_OPERATORS for w in words):
        return check_expression(cmd, env)

    while words and ASSIGNMENT.match(words[0]):
        words.pop(0)
    if words and words[0] == "env":
        words.pop(0)
        while words and (words[0].startswith("-") or ASSIGNMENT.match(words[0])):
            words.pop(0)
    if not words:
        return "SKIP", "only variable assignments, not checked", False

    program = expand(words[0], env)
    if program is None:
        return "SKIP", f"uses a variable this check cannot expand: {words[0]}", False

    args = words[1:]
    run_directly = True
    if "/" not in program and os.path.basename(program) in INTERPRETERS:
        if shutil.which(program, path=env.get("PATH")) is None:
            return "FAIL", f"interpreter not on PATH: {program}", False
        script_args = [a for a in args if not a.startswith("-")]
        if not script_args:
            return "SKIP", f"{program} with no script argument, not checked", False
        script_word = script_args[0]
        args = args[args.index(script_word) + 1 :]
        program = expand(script_word, env)
        if program is None:
            return (
                "SKIP",
                f"uses a variable this check cannot expand: {script_word}",
                False,
            )
        run_directly = False

    if "/" not in program:
        if shutil.which(program, path=env.get("PATH")) is None:
            return "FAIL", f"command not on PATH: {program}", False
        return "OK", program, False

    if not os.path.isabs(program):
        if not os.path.exists(program):
            return (
                "WARN",
                f"relative path, depends on the working directory: {program}",
                False,
            )
        return (
            "WARN",
            f"relative path, works only from this directory: {program}",
            False,
        )

    path = Path(program)
    if not path.exists():
        hint = ""
        claude_copy = Path(env["HOME"]) / ".claude" / "hooks" / path.name
        if claude_copy.exists() and claude_copy != path:
            hint = f" (an installed copy exists at {claude_copy})"
        return "FAIL", f"script does not exist: {path}{hint}", False
    if run_directly and not os.access(path, os.X_OK):
        return "FAIL", f"script is not executable: {path}", False

    if path.name != "run-hook.sh":
        return "OK", str(path), False
    if not args:
        return "FAIL", f"run-hook.sh is given no hook name: {cmd}", True
    name = args[0]
    places = run_hook_dirs(path, env)
    if any((place / name).is_file() for place in places):
        return "OK", f"{path} {name}", True
    looked = " and ".join(str(place / name) for place in places)
    return "FAIL", f"run-hook.sh cannot find hook {name} (looked in {looked})", True


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").splitlines()[0])
    parser.add_argument(
        "--file", help="hooks.json to check (default: $CODEX_HOME/hooks.json)"
    )
    opts = parser.parse_args(argv)

    target = hooks_file(opts.file)
    if not target.exists():
        print(f"  no Codex hooks file at {target}")
        return 0
    try:
        document = json.loads(target.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        print(f"  FAIL: cannot read {target}: {exc}")
        return 1

    env = dict(os.environ)
    env.setdefault("HOME", os.path.expanduser("~"))
    env.setdefault("CODEX_HOME", str(target.parent))

    found = commands(document)
    print(f"  file: {target} ({len(found)} command hooks)")
    failures = 0
    via_run_hook = False
    for event, cmd in found:
        status, detail, uses_run_hook = check(cmd, env)
        via_run_hook = via_run_hook or uses_run_hook
        if status == "OK":
            continue
        failures += status == "FAIL"
        label = f" [{event}]" if event else ""
        print(f"  {status}{label}: {detail}")

    if via_run_hook:
        print(
            "  NOTE: these Codex hooks go through run-hook.sh, which looks in "
            "~/.claude/hooks first and logs under ~/.claude; they depend on the "
            "Claude install."
        )
    if failures:
        print(
            f"  {failures} Codex hook command(s) point at something that does not run. "
            "Codex reports each as a failed hook (exit 127 when the script is missing) "
            "and lets the tool call through, so these guards are not running."
        )
        return 1
    print("  OK: every checked Codex hook command resolves")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
