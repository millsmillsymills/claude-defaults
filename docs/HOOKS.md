# Hooks Reference

Every hook installed by claude-defaults, what it does, and how to test it. The hooks live at `hooks/*.sh` and `hooks/*.py` in this repo (shared Python helpers in `hooks/lib/`) and are symlinked into `~/.claude/hooks/` by `scripts/install.sh`.

## Missing-hook safety net

Every command-type hook in `settings.json` is invoked through `run-hook.sh <name> [args]` rather than referencing the script directly (the one exception is `session-heal.sh`, wired directly -- see below). This wrapper plus a `doctor.sh` self-heal step make a missing directory or a renamed/removed hook a non-event instead of a `/bin/sh: ...: No such file or directory` failure.

- **`run-hook.sh` (runtime, in every hook command).** Resolves its own symlink back to the repo, so it can run the real script even when `~/.claude/hooks/<name>` is missing or dangling. It does **not** rewrite symlinks -- repairing the install is `doctor.sh`'s job, not the per-tool-call hot path. A non-security hook that can't be found warns on stderr and exits 0 (fails open, so infrastructure breakage in a convenience hook never blocks a tool call); a real hook's own exit code (including 2 to block) is propagated unchanged. **Security** hooks (`safety-block.py`, `block-rm-rf.py`, `block-push-main.py`, `block-research-env-clobber.py`, `gate-public-review.sh`, `secret-exposure-guard.py`, `secret-gap-guard.py`) fail **closed** on `PreToolUse`: see [Fail-closed security hooks](#fail-closed-security-hooks). Every skipped or failed security hook is warned loudly and recorded by fixed category only if the private log destination can be verified -- a never-ran guard must not be silent.
- **`session-heal.sh` (SessionStart).** Wired **directly** (not through `run-hook.sh`) so it can rebuild the wrapper's own symlink if that is what went missing. Runs `doctor.sh --quick`, appending output to `logs/session-heal.log` for a forensic trail, and never blocks startup.
- **`scripts/doctor.sh` (manual or via SessionStart).** Prunes dangling symlinks under the managed `hooks/`, `hooks/lib/`, `commands/`, `agents/`, and `skills/` dirs (links to vanished repo targets only; foreign links are left alone), then re-links missing content. `--quick` stops there; the default also re-merges `settings.json` from the template (collapsing any duplicated hook groups and picking up renamed hooks). Idempotent. Run it after renaming or removing a hook.

Hook **content** can't be regenerated -- symlinks point into this repo, so if a repo script is deleted the wrapper degrades to a logged skip (non-security hooks) or a block naming the missing guard (security hooks). Re-add the script and run `scripts/doctor.sh`.

## Fail-closed security hooks

Claude Code lets a tool call through when a hook exits with anything other than 0 or 2, is killed, or runs past its timeout. For a guard, that means a crash or hang silently turns it off. `run-hook.sh` closes that gap for the security hooks above on `PreToolUse` (or when the payload names no event). It runs the guard with its stdin saved to a private temp dir and **blocks the call (exit 2)** with a message naming the guard when:

| Failure | stderr says | Recorded tag |
|---|---|---|
| Script missing | `is missing (looked in ...)` | `not-found` |
| `python3` not on PATH for a `.py` guard | `needs python3, which is not on PATH` | `not-found` |
| Hook input is not a JSON object with `tool_input` | `was given input that is not a tool-call payload` | `bad-input` |
| Guard runs past `CLAUDE_HOOK_TIMEOUT_SECS` (default 20 s; values outside 1-50 fall back to 20, so it always fires before Claude Code's own 60 s, which would allow the call). The guard and any processes it started are stopped | `did not finish within Ns` | `timed-out` |
| Guard exits with a code other than 0 or 2, or dies on a signal | `exited with status N` / `was killed by signal N` | `scan-error` |
| Guard exits 0 with stdout that starts with `{` but is not valid JSON | `printed JSON that does not parse` | `bad-output` |

A guard that exits 2 without a reason gets one added, so Claude sees which guard blocked. Exit 0 passes stdout (including a `permissionDecision` JSON envelope) and stderr through unchanged, and so does every non-`PreToolUse` event, where Claude Code cannot block anyway. Non-security hooks are untouched.

**Escape hatch.** To repair a broken install without being locked out, start Claude Code with `CLAUDE_HOOKS_FAIL_OPEN=1`; the wrapper then falls back to the old warn-and-continue behaviour. An agent can set that variable for its own commands too, so treat it as a repair switch, not a boundary.

**Not covered.** A guard that catches its own errors and exits 0 still allows the call (`secret-exposure-guard.py` does this for internal errors, by upstream design). The wrapper cannot tell a deliberate allow from a swallowed error.

**Measured** (fault matrix of 7 faults x 6 security hooks): the old wrapper blocked 6/42 and named the guard in 0/42; this one blocks and names 42/42, changes no decision on the 31-command hook corpus, and adds a median 13 ms per call. **Test:** `tests/test-hook-fail-closed.sh`.

## Hook events (Claude Code)

| Event | When it fires | Can block? |
|-------|---------------|------------|
| `PreToolUse` | Before a tool call executes | Yes (exit 2) |
| `PostToolUse` | After a tool call returns | No (already ran) |
| `UserPromptSubmit` | When user submits a prompt | Yes |
| `Stop` | When Claude finishes responding | Yes (forces continue) |
| `SubagentStop` | When a subagent finishes (sync or background) | Yes (forces continue) |
| `SessionStart` | When a session begins/resumes | No |
| `SessionEnd` | When a session ends | No |

## Exit codes (command-type hooks)

| Code | Behavior |
|------|----------|
| `0` | Allow; stdout parsed for optional JSON control |
| `1` | Error, non-blocking; stderr shown in verbose mode |
| `2` | Blocking; stderr fed back to Claude as the rejection reason |

## Installed hooks

### `block-rm-rf.py` (PreToolUse Bash, exit 2)

Blocks any `rm -rf` (recursive+force) invocation -- broader than `safety-block.py`, which only blocks `rm -rf` against protected paths. Shares the `cmdscan` tokenizer, so wrapped (`bash -c '...'`) and unspaced-separator (`true;rm -rf x`) forms are unwrapped and checked. **Test:**

```bash
echo '{"tool_input":{"command":"rm -rf /tmp"}}' | hooks/block-rm-rf.py
# expect: exit 2 with "BLOCKED: rm -rf is refused. ..."
```

### `block-push-main.py` (PreToolUse Bash, exit 2)

Blocks `git push <remote> main`/`master` -- any explicit refspec whose destination is a protected branch, and a *bare* `git push` when the current branch is main/master. Shares the `cmdscan` tokenizer (wrapped/unspaced forms covered). Does NOT cover force-push or production branches -- that's `safety-block.py`'s job.

Per-repo opt-out: `~/.claude/push-main-allowlist` pairs an absolute repo root with the one push URL that repo may push main to, one `<root> <push-url>` pair per line (`#` comments; relative or malformed lines are ignored). A repo's own contents cannot add it to the list. `settings.json` denies `Edit(~/.claude/push-main-allowlist)` (which also covers Write), and the hook blocks any Bash command that names the file unless every segment is a read-only viewer (`cat`/`head`/`tail`/`less`/`grep`/`rg`/`wc`) with no `>` redirect -- so `tee`, `cp`, `sed -i`, redirects, wrappers, and any other command that merely mentions the name (a commit message, say) are blocked. A process outside Claude Code can still write it. The hook cannot see shell state, so the exemption is deliberately narrow: the whole command must be one `git push <remote> <refspec>...` (no other segment, wrapper, env prefix or git-level option), every argument made of plain characters (no shell expansion, no `+` force refspec), flags limited to `-u`/`--set-upstream`/`-q`/`--quiet`/`-v`/`--verbose`, no refspec with an empty source (`:main` deletes the branch; `--delete`/`-d` are not allowed flags), every resolved push URL of `<remote>` equal to the listed URL, no `GIT_DIR`/`GIT_WORK_TREE`/`GIT_COMMON_DIR`/`GIT_CONFIG*`/`GIT_SSH`/`GIT_SSH_COMMAND`/`GIT_PROXY_COMMAND` variable in the environment, no git config in any scope setting `core.sshCommand`, `remote.*.vcs`, `remote.*.receivepack`, `url.*`, `http.*proxy` or `core.hooksPath` (a `git config` error also refuses the exemption), and the envelope's `cwd` and the hook's own cwd resolving to the listed root. A bare `git push` is never exempt. Anything else is blocked as before.

### `safety-block.py` (PreToolUse Bash, exit 2)

Tokenizes the command with the shared `cmdscan` parser and matches patterns against the segments, so a payload hidden inside `bash -c '...'`, `sh -c '...'`, or `eval '...'`, and commands after unspaced separators (`true;mkfs ...`), are unwrapped and checked too, as are the bodies of `$(...)`, backtick, `<(...)` and `>(...)` substitutions. One exact shape is treated as text: a single built-in text-storing subcommand (`git commit`/`tag`/`notes`, `gh pr`/`issue`/`release` create or edit, and `gh pr review`/`comment`, `gh issue comment`), optionally after `git add ... &&`, with no global options and no shell syntax in its words beyond plain quoting, with one `"$(cat <<'X'` ... `X` `)"` argument (the usual commit message or PR body). Any other heredoc, or that shape combined with anything else, is scanned in full. Backticks inside single quotes are left alone only when the whole command is plain words, quotes and `&&`/`||`/`;`; otherwise every span between two backticks is scanned. Hard-blocks these destructive patterns:

| Category | Pattern |
|---|---|
| `rm -rf` against protected paths | root and the root glob (`rm -rf /`, `/*`), system dirs (`/etc`, `/usr`, `/bin`, ...), `/Users/...`, `~`, `$HOME...` -- including `/bin/rm`, `command rm`, `env rm` forms |
| sudo rm -rf | any `sudo rm -rf ...` |
| dd to disk devices | `dd of=/dev/disk*`, `/dev/sd*`, `/dev/nvme*`, `/dev/rdisk*` |
| Filesystem ops | `mkfs.*`, `wipefs ...` |
| Partition ops | `fdisk -w`, `parted /dev/... mklabel/mkpart/rm/resizepart` |
| Fork bomb | `:(){ :\|:& };:` |
| chmod 777 | recursive (`-R`/`--recursive`) world-writable (`777`/`0777`) against `/` or `~` |
| Force-push | `git push --force/-f/--force-with-lease` whose destination is main/master/production/prod, or with no branch named |
| Wrapped/separated payloads | any of the above inside `bash -c`/`sh -c`/`eval`, or after an unspaced `;`/`&&`/`\|` |

**Test:** `bash tests/test-guard-hooks.sh`

### `secret-exposure-guard.py` (PreToolUse Bash\|Read\|Edit\|NotebookEdit, deny)

Blocks tool calls that would print secret **values** into the transcript, while leaving secret **names** free. It covers whole-environment dumps (`printenv`, bare `env`, `export -p`), printers on dotenv and credential files (`cat .env`, `cat ~/.aws/credentials`, including the `find -exec cat`, `xargs cat` and `python3 -c "print(open('.env').read())"` forms), `echo` of a secret-named variable, `curl -v` on a request carrying a credential, and reads from secret stores such as the macOS keychain with `-w`, 1Password's `op read`, `kubectl get secret -o yaml` and cloud secret managers. Read, Edit and NotebookEdit are matched on `file_path` when it is a dotenv or credential file. Name-only reads stay allowed: `printenv | cut -d= -f1`, `grep -oE '^[A-Z_]+' .env`, `vercel env ls`, `cat .env.example`.

It denies through a `permissionDecision: "deny"` JSON envelope on stdout (exit 0), so it also overrides an allow rule in `~/.claude/settings.json`. Run directly, it fails **open** on bad input or an internal error, as upstream intends; through `run-hook.sh` a bad-input payload is blocked before it reaches the guard (see [Fail-closed security hooks](#fail-closed-security-hooks)), while an internal error still allows. The settings.json allow list no longer auto-approves `env` or `printenv`, so on a fresh install a skipped guard falls back to a prompt for those two. A human can bypass it with `CLAUDE_ALLOW_SECRET_EXPOSURE=1` inline or in the environment; an agent can type that too, so treat it as a speed bump, not a boundary.

Known gaps (measured): `cat .env*` (glob), `gh auth token`, `python3 -c "...os.environ"`, `cat /proc/self/environ`, and Grep over a dotenv are not blocked.

Vendored from claude-code-safety-hooks at commit `6fe27d7`, reformatted with ruff and otherwise unchanged (MIT, see `docs/third-party/claude-code-safety-hooks-LICENSE`). **Test:** `python3 hooks/secret-exposure-guard.py --self-test`

**Optional hookc gate.** The guard is a Python process on most tool calls, about 40 ms p50 through `run-hook.sh`. When `~/.local/bin/hookc` exists ([hookc](https://github.com/abhaymettu/hookc), a C99 binary; `make && make install PREFIX=~/.local`), settings.json runs the guard through it instead. hookc reads the payload, and when no trigger in `hooks/lib/hookc.toml` matches it exits 0 with no output, which is what the guard prints for an allowed call; otherwise, or on any doubt (bad JSON, missing field, missing or invalid config), it execs the guard with the same stdin. Without the binary the command falls through to `run-hook.sh` unchanged, so not installing hookc changes nothing. If hookc fails, or the guard it runs exits with anything other than 0 or 2 (a crash, a signal, a missing python3), the command blocks the call with exit 2 rather than letting it through, so with hookc installed a broken guard blocks instead of failing open; a hookc that hangs is still left to Claude Code's hook timeout. Measured on a throwaway install: no-match calls went from 40.6 ms to 2.4 ms p50, and 801 payloads (the guard's CASES and PATH_CASES, a 31-row hooks corpus and 9 wrapper, path, subshell and chain mutations of every blocked case) gave byte-identical output with and without the gate.

The trigger lists must stay a superset of what the guard can deny: a trigger that is too narrow skips the guard silently. Update `hooks/lib/hookc.toml` with any new head word or credential path you add to the guard. **Test:** `HOOKC=/path/to/hookc bash tests/test-hookc-gate.sh` (CI builds hookc at a pinned commit and runs it).


### `secret-gap-guard.py` (PreToolUse Bash\|Grep\|Edit\|Write\|MultiEdit, deny or ask)

Our own companion to the vendored guard, for leaks it leaves open. **Deny:** a reader on a dotenv glob (`cat .env*`), `gh auth token` and `gh auth status --show-token`, any `/proc/<pid>/environ`, an interpreter printing the whole environment (`print(os.environ)`, `console.log(process.env)`), and Grep in content mode on a dotenv or credential file. **Ask:** curl or wget uploading a dotenv or credential file, a literal credential in a command, a remote script piped into a shell (`curl URL | sh`, `bash <(curl URL)`), and edits to `~/.claude/settings.json` or `settings.local.json`. Names stay free: `ls .env*`, `gh auth status`, `os.environ.get('HOME')`, Grep `count` mode. `CLAUDE_ALLOW_SECRET_EXPOSURE=1` overrides the deny rules. It does not catch its own errors, so `run-hook.sh` turns any fault into a block. Not behind the hookc gate, so it costs one Python start per matching call. **Test:** `python3 hooks/secret-gap-guard.py --self-test`
### `block-research-env-clobber.py` (PreToolUse Bash\|Write, exit 2)

Blocks whole-file overwrites of the central research secrets file (`~/.config/research/.env`), which holds credentials shared across every `*-research` repo -- overwriting it with one repo's `.env` wipes every other repo's keys. Covers `cp`/`mv`/`install`/`rsync`/`ln` with the file *or its directory* as destination (including `-t`/`--target-directory`), truncating redirects (`>`, `>|`, `&>`), `tee`/`sponge` (without `-a`), `truncate`, `dd of=`, `curl -o`/`wget -O`, and the Write tool. Reads, appends (`>>`, `tee -a`), copies *from* the file, `.env.example`, and repo-local `.env` files stay allowed. Shares the `cmdscan` tokenizer (wrapped/unspaced/unbalanced-quote forms covered); path spellings are normalized before matching. **Test:**

```bash
echo '{"tool_name":"Bash","tool_input":{"command":"cp .env ~/.config/research/.env"}}' | hooks/block-research-env-clobber.py
# expect: exit 2 with "refusing to overwrite ~/.config/research/.env"
```

### `safety-warn.sh` (PreToolUse Edit\|Write, exit 0)

Soft warning on sensitive paths. The advisory is emitted as JSON `additionalContext` on stdout (exit 0, non-blocking); the Edit/Write proceeds. Exit-0 **stderr** is written only to the debug log and is never shown to Claude, so warnings must use the JSON `additionalContext` channel.

Patterns warned:

- `*.env`, `*.env.*`
- `*credentials*`
- `*secret*.json`, `*secret*.yml`, `*secret*.yaml`
- `*.pem`, `*.key`, `*id_rsa*`, `*.p12`, `*.pfx`, `*.gpg`

Hard reads/writes to `~/.ssh/`, `~/.aws/`, `~/.gnupg/`, etc. are blocked by the deny rules in `settings.json` regardless of this hook.

### `force-worktree-isolation.sh` (PreToolUse Agent\|Task, exit 0)

Forces file-mutating subagents into their own git worktree so parallel sessions never share the main checkout. On an `Agent`/`Task` dispatch it emits JSON `updatedInput` setting `isolation:"worktree"`; the harness re-runs the tool with the modified input. Never blocks (exit 0).

- **Scope.** Only mutating agents are isolated. Read-only `subagent_type`s are skipped (namespace stripped, case-insensitive): `explore`, `plan`, `claude-code-guide`, `red-team-reviewer`, `statusline-setup`. Everything else -- including the default agent and unknown types -- is isolated, so a misclassified read-only agent only wastes a worktree that auto-removes when unchanged, while a mutating agent is never left in the main checkout.
- **Explicit opt-out.** A dispatch that already sets `isolation` (`worktree` or `remote`) is left untouched.
- Fails open: if `jq` is missing or the payload is unparseable it emits nothing and the dispatch proceeds unchanged.

### `enforce-session-worktree.sh start|end` (SessionStart / SessionEnd, exit 0)

Start a parallel session in its own checkout. From the primary clone or a linked checkout,
run this command in a separate terminal. Replace `review` with a short name for the task.

```sh
python3 -B "$HOME/.claude/hooks/lib/peer_worktree.py" review claude
```

The launcher requires Git to ignore `/.worktrees/` in the primary clone. It checks the first
entry in Git's worktree list against the common Git directory, then reserves a new directory
under `<primary>/.worktrees/`. A random suffix lets two people use the same task name.
The branch takes the directory name and starts at the caller's commit, even on a detached HEAD.
The launcher checks the physical directory and Git registration before it checks out files
and again before it runs the command. If a check fails, stop and inspect `git worktree list`.
The launcher leaves existing checkouts in place. A failed launch can leave a reservation or branch.

Use `$CLAUDE_REPORT_DIR` for reports. It points to a private directory under `~/.claude/artifacts/`.
Keep reports and temporary files outside registered checkouts. The launcher refuses destinations
that would create a sibling of the primary clone. It removes its private `$TMPDIR` on command exit.
Write build output to `$CLAUDE_OUTPUT_DIR`. Git ignores this directory at
`<primary>/.worktrees/<session>.output`.
Commands choose where to write, so pass these paths to tools that need an explicit destination.

The first session in the primary checkout claims `~/.claude/state/worktree-owner-<repo>`.
For six hours, other sessions starting there receive the command above in `additionalContext`.
SessionEnd releases the owner's marker. Both hooks use Python 3 to lock the state directory
while they check or change ownership. If two sessions find an expired marker, one claims it
and the other gets the advisory. If the hook cannot acquire the lock within five seconds,
it skips the ownership check and leaves the markers alone.

The hook only advises. It skips linked checkouts and directories outside Git. It cannot verify
paths that `EnterWorktree`, `wt switch` or the subagent isolation setting select independently.

Run `bash tests/test-convention-hooks.sh` to exercise the launcher with local commands.

### `warn-merge-after-pr.sh` (PreToolUse Bash, exit 0)

Non-blocking advisory for the create/merge session-separation convention. On `gh
pr create` it writes a per-session marker `~/.claude/state/pr-created-<session_id>`;
on a later `gh pr merge` in the same session it emits JSON `additionalContext`
reminding that merges belong in a separate session. Never blocks. Review-cycle
sessions (no `gh pr create`) are silent. **Test:** `bash tests/test-convention-hooks.sh`.

### `gate-public-review.sh` (PreToolUse Bash, exit 2)

Blocks issue/PR **write** actions to a **public** GitHub repo until both a standard
review and an adversarial review have run this session. The two reviews leave
per-session markers (`review-standard-<sid>`, `review-adversarial-<sid>`) written by
`mark-review.sh`; the gate refuses the write until both exist, then exits 0.

- **Scope.** `gh issue create|edit|comment|close|reopen|delete|lock|unlock|pin|unpin|transfer|develop`, `gh pr create|edit|comment|close|reopen|merge|ready|review`, and `gh api` with a mutating method (`-X POST|PATCH|PUT|DELETE`) against an `/issues` or `/pulls` path. Read-only gh (`list`/`view`/`status`/`diff`/`checks`) and `gh api` GETs are never gated. Before matching, `hooks/lib/gate_scrub.awk` reads the command the way the shell does: line continuations are joined, backslash and `$'...'` escapes resolved, quoted words without whitespace unwrapped (`gh "pr" create` is gated), and other quoted strings dropped, so a quoted `gh ...` literal is not gated. Arguments to a shell's `-c` and to `eval`, and `$(...)` inside double quotes, are read as code; comments and quoted-delimiter heredoc bodies are dropped. The command is read twice, tracking quotes across lines and line by line, and a write either reading shows is gated. Redirections are removed, `gh issue new`, `gh pr new`, `gh pr revert` and `-R` before the verb are recognised, and a noun or verb the shell would still expand (`{create,}`, `$()`, globs) counts as a write. User-defined gh aliases, variables and other wrappers (`xargs`, `ssh`) are not resolved.
- **Visibility.** Each write's repos are its `--repo`/`-R` values outside quoted strings, its `gh api` `repos/<owner>/<repo>` paths and its `github.com/<owner>/<repo>` URLs, else the cwd remote. `GH_REPO`, a `cd`, a `repositories/<id>` path or a graphql write make the target unknown, which is gated. The write is exempt only when every target is private; `gh repo view --json visibility` is consulted once per repo per session and cached at `repovis-<sid>-<repo>` (1-day backstop sweep). `PRIVATE`/`INTERNAL` repos are exempt. If visibility can't be confirmed the write is **gated** (fail closed) -- the write needs the same network, so an offline session was going to fail anyway.
- A blocking message names the missing review(s) and how to satisfy them. Listed in `run-hook.sh`'s `SECURITY_HOOKS`, so a missing gate is logged loudly instead of failing open. **Test:** `bash tests/test-public-review-gate.sh`.

### `mark-review.sh` (SubagentStop, exit 0)

Records that a review ran by writing a per-session marker when a review **subagent
completes** -- so satisfying `gate-public-review.sh` requires actually dispatching the
agent, not a bare `touch`. Wired on `SubagentStop`, which fires at completion for both
synchronous and background (Agent tool) subagents and carries the type in `agent_type`;
the old PostToolUse(`Task`) wiring fired at spawn time for background agents and never
recorded their reviews (#162). Maps `agent_type` (plugin namespace stripped,
case-insensitive) to a category:

- **standard** -- `code-reviewer`
- **adversarial** -- `silent-failure-hunter`, `red-team-reviewer`, a security/`security-review` agent, or any subagent whose name reads as security / red-team / adversarial

Running `/pr-review:review-pr` dispatches `code-reviewer` (standard) and
`silent-failure-hunter` (adversarial), so it satisfies both. Non-review subagents and
other hook events write nothing. **Test:** `bash tests/test-public-review-gate.sh`.

### `stop-check-clean-repo.sh` (Stop, command, exit 2 once)

Nudges to commit/clean up when a session leaves the cwd repo dirty. Gated: only
fires when cwd is a git work tree, the tree is dirty, AND the session transcript
shows a mutating tool (Edit/Write/MultiEdit/NotebookEdit). Loop-safe via a
per-session marker `~/.claude/state/clean-nudged-<session_id>` (fires at most
once; no dependency on `stop_hook_active`). **Test:** `bash tests/test-convention-hooks.sh`.

### `log-tool-metadata.py` (PostToolUse `*`, opt-in)

Normally the hook executes no logger. Set `CLAUDE_DEFAULTS_TOOL_LOG=metadata` to
record fixed completion categories in a separate private directory. See
[the logging guide](LOGGING.md) for its schema, retention, and migration.
The legacy payload logger and log rotation scripts are not active defaults.
A skipped security hook still reports on stderr; it records a local durable
diagnostic only when the private log destination can be verified.

### `cleanup-session-markers.sh` (SessionEnd)

Removes this session's per-session state (`pr-created-<sid>`, `clean-nudged-<sid>`,
`stop-reprompts-<sid>`, `review-standard-<sid>`, `review-adversarial-<sid>`, `repovis-<sid>-*`) from
`~/.claude/state` so it has a clear owner. The mtime sweeps inside
`warn-merge-after-pr.sh` / `stop-check-clean-repo.sh` / `mark-review.sh` /
`gate-public-review.sh` remain only as a backstop for sessions that crash without a
SessionEnd.
**Test:** `bash tests/test-convention-hooks.sh`.

### Anti-rationalization Stop hook (`type: "prompt"`)

Inline prompt-type hook in `settings.json`. Sends Claude's final response to a fast model that returns `{"ok": false, "reason": "..."}` or `{"ok": true}`. If rejected, Claude must continue.

To tune: edit the `prompt` field in `settings.json` `hooks.Stop[0].hooks[0]`.

### Link-check Stop hook (`type: "prompt"`)

Second inline prompt-type hook (`hooks.Stop[0].hooks[1]`). Rejects a final response that names a GitHub PR/issue/release/discussion, a Linear issue/project/document, or a Notion page without a URL, when the URL can be built or looked up. Strictest on drafted messages for other people (Slack posts, emails, status updates, PR/issue comments). In those drafts it also wants each link behind the item's label as a markdown link, `[api-server 385](url)` rather than `385: ... https://...`, with the repository name in GitHub labels. Bare URLs pass inside code blocks, commit messages, shell commands, plain-text email, and outside drafted messages. The rejection reason tells Claude how to get each URL (`gh ... --json url`, Linear `get_issue`, Notion search). Commit SHAs, branch names, file paths, and items Claude says it could not find a URL for pass.

The prompt tells the model to treat the response as data and to fill only the item list into a fixed reason, which limits what text quoted in a response can push back to Claude. It sees only `last_assistant_message`, so a message Claude already sent through a tool earlier in the turn is not checked. Re-prompts are capped by `stop-guard.sh`.

To change the prompt, also add the old handler to `scripts/managed-hook-migrations.json`; the settings merge matches handlers by exact content, so an edited prompt otherwise leaves the old copy installed beside the new one.

### `stop-guard.sh` (Stop, command, exit 0)

Bounds the other Stop hooks. It returns `{"continue": false, "stopReason": ...}`, which ends the turn even when a sibling Stop hook blocks (checked against the CLI: a sibling hook's exit 2 ran once and the turn ended). The sibling hooks still run, including both fast-model calls; only their result is overridden. Two cases:

- **Re-prompt cap.** The Stop hooks have re-prompted Claude 4 times in a row. The count lives in `~/.claude/state/stop-reprompts-<session_id>`: a stop with `stop_hook_active: false` resets it to 0, and each stop with `stop_hook_active: true` adds 1, whether or not Claude called tools in between.
- **Waiting on a background agent.** `background_tasks` lists a `subagent` or `workflow` whose status is `running` or `pending` (any case). The response that ends that turn is not checked; the agent's completion notification wakes Claude, and the checks run on the response at the next stop. Background shell and monitor tasks, and unknown statuses, do not count. `stop-check-clean-repo.sh` applies the same test and holds its once-per-session nudge until no agent is running.

This hook is the only bound on how many times the Stop hooks re-prompt, so it fails closed: input it cannot read `session_id` and `stop_hook_active` from (unparseable, or not a JSON object), or a counter it cannot write during a re-prompt, ends the turn. The agent count does not fail closed: a `background_tasks` value that is not an array, entries that are not objects, and non-string statuses count as no running agent. `settings.json` also sets `CLAUDE_CODE_STOP_HOOK_BLOCK_CAP=4` as a backstop for when the hook does not run at all. Claude Code's built-in cap (default 8) resets every time Claude calls a tool, so it does not bound re-prompts where Claude does some work between stops.

To change the cap, edit `MAX_REPROMPTS` and the env value together. **Test:** `bash tests/test-convention-hooks.sh`.

### Prompt hook privacy

Both prompt hooks send the full Stop hook input JSON to a fast model every time Claude finishes responding: the final response, `cwd`, `transcript_path`, background task commands, and scheduled-wakeup prompts. The link-check hook places it with `$ARGUMENTS`; the anti-rationalization hook has no placeholder, so Claude Code appends it. Redaction (`_log_core.redact_value`) runs only in the JSONL logging path -- it never touches the Stop-hook channel. If Claude echoes a secret in its response (e.g. a connection URL surfaced while debugging), or a background command line carries one, that text reaches the fast model unredacted.

Low severity for a single-account local setup (primary and fast model share one account). It grows under shared deployments, multi-account routing, or providers that log requests. To avoid it entirely, remove the prompt hooks or switch them to `type: "command"` with pre-redaction -- but a `command` hook gets no LLM judgment, so the anti-rationalization and link checks would need reimplementing against their own logic.

## Pinning the install with Lockward (optional)

[Lockward](https://github.com/Breaktroughf1/lockward) (Apache-2.0, Go) writes a lockfile of what Claude Code will load from `~/.claude` -- settings, hook commands and the files those commands run -- and `verify --frozen` fails on any change since the lock. That catches a hook script edited in place, a hook symlink repointed, a hookc trigger dropped, a hook entry removed or a new `permissions.allow` entry, before the next session runs it.

Stock Lockward cannot pin this install. Hook commands are `run-hook.sh <name>`, and it does not resolve the bare `<name>`; and the installer links `~/.claude/hooks/*` to the repo with absolute symlinks, which Lockward refuses ("path escapes from parent") or, with the repo cloned outside `$HOME`, drops without a word, so the lock pins no hook script at all. `scripts/lockward/lockward-fa5ac40.patch` fixes both for upstream commit `fa5ac40`: bare script names are looked up next to the files a command already references, and files are hashed at their real path. It is a local patch and has not been offered upstream.

```bash
git clone https://github.com/Breaktroughf1/lockward && cd lockward
git checkout fa5ac40aff45
git apply /path/to/claude-defaults/scripts/lockward/lockward-fa5ac40.patch
go build -o ~/.local/bin/lockward ./cmd/lockward

cd /path/to/claude-defaults   # must be inside $HOME
LOCKWARD=~/.local/bin/lockward scripts/lockward/check.sh lock     # after install or an intended change
LOCKWARD=~/.local/bin/lockward scripts/lockward/check.sh verify   # any time; non-zero on drift
```

`check.sh` installs `scripts/lockward/policy.yaml` as the user policy when there is none, runs Lockward, and exits 5 when any `run-hook.sh` entry did not pin its script, so a repo outside `$HOME` fails loudly. The policy keeps every rule at its default except three LW003 (hook-executes-network) exceptions for hooks that only name `curl`, `rsync` or `scp` as patterns to block; those ids are PreToolUse positions, so re-check them when the order changes. Re-run `lock` after every `git pull` and `install.sh`.

Not covered: modules a hook imports (`hooks/lib/cmdscan.py` and friends) are not pinned, because no command names them. Measured on a throwaway install: 8 of 8 seeded changes failed verify, a README edit, `~/.claude.json` churn and a new hook log did not, and an edit to `hooks/lib/cmdscan.py` was missed. **Test:** `LOCKWARD=/path/to/lockward HOOKC=/path/to/hookc bash tests/test-lockward-pin.sh` (skipped when `LOCKWARD` is unset; CI does not build Lockward).

## Adding your own hook

1. Create `hooks/<name>.sh` (or `.py`)
2. Make it executable: `chmod +x hooks/<name>.sh`
3. Re-run `./scripts/install.sh hooks` (creates the symlink at `~/.claude/hooks/<name>.sh`)
4. Reference it in `settings.json` via the wrapper: `"$HOME/.claude/hooks/run-hook.sh <name>.sh [args]"`
5. Re-run `./scripts/install.sh settings` to merge the updated hooks block
6. Restart any active Claude Code session for the new hook to fire

## Renaming or removing a hook

Because the live `settings.json` and the `~/.claude/hooks/` symlinks are derived from this repo, a rename leaves a stale symlink behind. After renaming/removing a hook in the repo:

1. Update the template `settings.json` reference (the wrapper arg).
2. Run `./scripts/doctor.sh` -- it prunes the now-dangling symlink and re-merges `settings.json`.

Until you do, `run-hook.sh` and the SessionStart self-heal keep the old name from erroring (logged skip / auto-prune).
