#!/usr/bin/env python3
"""Check that every command in a Codex hooks config points at something that runs.

Codex runs each hook command with the shell. A command whose script is missing
exits 127 ("command not found"), Codex reports "hook exited with code 127" on
every matching tool call, and the tool call goes ahead anyway, so a guard that
never ran looks like a noisy but harmless warning. This happens when a hooks
file is copied from ~/.claude/settings.json (for example by an import from
Claude Code) with its paths rewritten to ~/.codex but the scripts left behind.

Codex reads user hooks from $CODEX_HOME/hooks.json and from the [hooks] table
of $CODEX_HOME/config.toml (default $CODEX_HOME is ~/.codex), and loads both
when both exist. The check reads both, or only the file given with --file
(read as TOML when its name ends in .toml), and for each command hook:

  FAIL  the program or script it runs does not exist, is not executable when
        run directly, or is not on PATH; or the command runs run-hook.sh and
        the hook it names is in neither place run-hook.sh looks.
  WARN  the script path is relative, so it resolves against the session's
        working directory and breaks in any other directory.
  SKIP  the command is a shell expression, runs inline code (bash -c,
        python3 -m and the like), or uses a variable this check cannot expand
        (for example $PLUGIN_ROOT); it is reported, not judged. A shell
        expression still fails when a script path it spells out (from $HOME,
        $CODEX_HOME, ~ or /, ending in .sh or .py) is missing.

run-hook.sh looks for the hook it names first in ~/.claude/hooks/ and then
beside its own resolved location, and it writes its logs under ~/.claude.
Codex hooks that go through it therefore depend on the Claude install; the
check says so once when it sees one.

Only reads files. Exit 0 when nothing fails (including when there is no hooks
config), 1 when any command fails or a file cannot be read, 2 on bad usage.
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
from typing import NamedTuple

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
INLINE_CODE_FLAGS = {"-c", "-e", "-m"}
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


class Result(NamedTuple):
    status: str
    detail: str
    uses_run_hook: bool = False


class LoadError(Exception):
    """A hooks config exists but cannot be read as one."""


class TomlUnavailable(LoadError):
    """This Python has no tomllib (3.10 and older), so config.toml cannot be read here."""


def config_files(codex_home: Path, path_arg: str | None) -> list[Path]:
    if path_arg:
        return [Path(path_arg)]
    return [codex_home / "hooks.json", codex_home / "config.toml"]


def codex_home_dir() -> Path:
    default = os.path.join(os.path.expanduser("~"), ".codex")
    return Path(os.environ.get("CODEX_HOME") or default)


def load_hooks(path: Path) -> object:
    """The hooks table of one config file: hooks.json's "hooks" or config.toml's [hooks]."""
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as exc:
        raise LoadError(str(exc)) from exc
    if path.suffix == ".toml":
        document = parse_toml(text)
    else:
        try:
            document = json.loads(text)
        except ValueError as exc:
            raise LoadError(f"not valid JSON: {exc}") from exc
    if not isinstance(document, dict):
        raise LoadError("top level is not an object")
    hooks = document.get("hooks", {})
    if not isinstance(hooks, dict):
        raise LoadError('"hooks" is not a table of events')
    return hooks


def parse_toml(text: str) -> object:
    try:
        import tomllib
    except ModuleNotFoundError as exc:
        version = ".".join(str(part) for part in sys.version_info[:2])
        raise TomlUnavailable(
            f"Python {version} has no tomllib; run with Python 3.11+"
        ) from exc
    try:
        return tomllib.loads(text)
    except tomllib.TOMLDecodeError as exc:
        raise LoadError(f"not valid TOML: {exc}") from exc


def commands(node: object, event: str = "") -> list[tuple[str, str]]:
    """Every (event, command) pair under a hooks table, wherever it sits."""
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


def check_expression(cmd: str, env: dict[str, str]) -> Result:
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
        detail = "shell expression names scripts that do not exist: " + ", ".join(
            missing
        )
        return Result("FAIL", detail, uses_run_hook)
    detail = "shell expression; scripts it names exist, the rest is not checked"
    return Result("SKIP", detail, uses_run_hook)


def strip_env_prefix(words: list[str]) -> list[str]:
    """Drop leading VAR=value words and an `env [-flags] [VAR=value]` wrapper."""
    while words and ASSIGNMENT.match(words[0]):
        words = words[1:]
    if words and words[0] == "env":
        words = words[1:]
        while words and (words[0].startswith("-") or ASSIGNMENT.match(words[0])):
            words = words[1:]
    return words


def skip_variable(word: str) -> Result:
    return Result("SKIP", f"uses a variable this check cannot expand: {word}")


def check(cmd: str, env: dict[str, str]) -> Result:
    """Judge one hook command."""
    if "$(" in cmd or "`" in cmd:
        return check_expression(cmd, env)
    try:
        words = shlex.split(cmd)
    except ValueError as exc:
        return Result("SKIP", f"cannot split command ({exc}), not checked")
    if not words:
        return Result("FAIL", "empty command")
    if words[0] in SHELL_WORDS or any(w in SHELL_OPERATORS for w in words):
        return check_expression(cmd, env)
    words = strip_env_prefix(words)
    if not words:
        return Result("SKIP", "only variable assignments, not checked")
    return check_program(cmd, words, env)


def check_program(cmd: str, words: list[str], env: dict[str, str]) -> Result:
    """The first word is the program: an interpreter, a PATH command or a script path."""
    program = expand(words[0], env)
    if program is None:
        return skip_variable(words[0])
    if "/" not in program and program in INTERPRETERS:
        return check_interpreted(cmd, program, words[1:], env)
    if "/" not in program:
        return check_on_path(program, env)
    return check_path(program, words[1:], True, env)


def check_interpreted(
    cmd: str, program: str, args: list[str], env: dict[str, str]
) -> Result:
    """`bash script.sh`, `python3 script.py` and the like: check the script."""
    if shutil.which(program, path=env.get("PATH")) is None:
        return Result("FAIL", f"interpreter not on PATH: {program}")
    for index, arg in enumerate(args):
        if arg in INLINE_CODE_FLAGS:
            return check_expression(cmd, env)
        if arg.startswith("-"):
            continue
        script = expand(arg, env)
        if script is None:
            return skip_variable(arg)
        return check_path(script, args[index + 1 :], False, env)
    return Result("SKIP", f"{program} with no script argument, not checked")


def check_on_path(program: str, env: dict[str, str]) -> Result:
    if shutil.which(program, path=env.get("PATH")) is None:
        return Result("FAIL", f"command not on PATH: {program}")
    return Result("OK", program)


def check_path(
    program: str, args: list[str], run_directly: bool, env: dict[str, str]
) -> Result:
    """A script named by path; run_directly means it needs its own execute bit."""
    if not os.path.isabs(program):
        if not os.path.exists(program):
            return Result(
                "WARN", f"relative path, depends on the working directory: {program}"
            )
        return Result(
            "WARN", f"relative path, works only from this directory: {program}"
        )
    path = Path(program)
    if not path.exists():
        hint = ""
        claude_copy = Path(env["HOME"]) / ".claude" / "hooks" / path.name
        if claude_copy.exists() and claude_copy != path:
            hint = f" (an installed copy exists at {claude_copy})"
        return Result("FAIL", f"script does not exist: {path}{hint}")
    if run_directly and not os.access(path, os.X_OK):
        return Result("FAIL", f"script is not executable: {path}")
    if path.name != "run-hook.sh":
        return Result("OK", str(path))
    return check_run_hook(path, args, env)


def check_run_hook(path: Path, args: list[str], env: dict[str, str]) -> Result:
    """run-hook.sh looks in ~/.claude/hooks first, then beside its resolved self."""
    if not args:
        return Result("FAIL", f"run-hook.sh is given no hook name: {path}", True)
    name = args[0]
    places = [Path(env["HOME"]) / ".claude" / "hooks", path.resolve().parent]
    if any((place / name).is_file() for place in places):
        return Result("OK", f"{path} {name}", True)
    looked = " and ".join(str(place / name) for place in places)
    return Result(
        "FAIL", f"run-hook.sh cannot find hook {name} (looked in {looked})", True
    )


def report(target: Path, env: dict[str, str]) -> tuple[int, bool]:
    """Print the findings for one config file; return (failures, uses_run_hook)."""
    try:
        hooks = load_hooks(target)
    except TomlUnavailable as exc:
        print(f"  SKIP: {target} not checked: {exc}")
        return 0, False
    except LoadError as exc:
        print(f"  FAIL: cannot read {target}: {exc}")
        return 1, False
    found = commands(hooks)
    print(f"  file: {target} ({len(found)} command hooks)")
    failures = 0
    via_run_hook = False
    for event, cmd in found:
        result = check(cmd, env)
        via_run_hook = via_run_hook or result.uses_run_hook
        if result.status == "OK":
            continue
        failures += result.status == "FAIL"
        label = f" [{event}]" if event else ""
        print(f"  {result.status}{label}: {result.detail}")
    return failures, via_run_hook


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").splitlines()[0])
    parser.add_argument(
        "--file",
        help="one hooks config to check (default: $CODEX_HOME/hooks.json and config.toml)",
    )
    opts = parser.parse_args(argv)

    codex_home = codex_home_dir()
    targets = [path for path in config_files(codex_home, opts.file) if path.exists()]
    if not targets:
        shown = (
            opts.file or f"{codex_home / 'hooks.json'} or {codex_home / 'config.toml'}"
        )
        print(f"  no Codex hooks file at {shown}")
        return 0

    env = dict(os.environ)
    env.setdefault("HOME", os.path.expanduser("~"))
    env.setdefault("CODEX_HOME", str(codex_home))

    failures = 0
    via_run_hook = False
    for target in targets:
        file_failures, file_run_hook = report(target, env)
        failures += file_failures
        via_run_hook = via_run_hook or file_run_hook

    if via_run_hook:
        print(
            "  NOTE: these Codex hooks go through run-hook.sh, which looks in "
            "~/.claude/hooks first and logs under ~/.claude; they depend on the "
            "Claude install."
        )
    if failures:
        print(
            f"  {failures} Codex hook problem(s): a command points at something that does "
            "not run, or a config cannot be read. Codex reports a missing script as a failed "
            "hook (exit 127) and lets the tool call through, so these guards are not running."
        )
        return 1
    print("  OK: every checked Codex hook command resolves")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
