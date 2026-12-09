# Tool-call logging and retention

Tool-call logging is off unless you explicitly opt in. For a shell session:

```bash
CLAUDE_DEFAULTS_TOOL_LOG=metadata claude
```

For persistent machine-only opt-in, set the same variable in your local shell
or user settings. The PostToolUse hook writes private, UTC-day-partitioned files
under `~/.claude/tool-metadata/`. An entry has exactly these fields:

```json
{"schema_version":1,"event":"tool_completed","tool_class":"mcp"}
```

Tool classes are `shell`, `read`, `write`, `agent`, `mcp`, and `other`. These
are best-effort completion counts, not timings, success rates, or a complete
audit. No arguments, output, working directory, usernames, session/tool IDs
or private MCP names are copied from the event. The day is in the filename.
Malformed or oversized events, write failures and contested locks can skip a
row without affecting the tool. Each day's file is capped at 1 MiB.

The logger prunes its own older dated files during opted-in completions. It
keeps the current UTC day and the prior 29 days by default. To choose a
different window, set `CLAUDE_DEFAULTS_METADATA_RETAIN_DAYS` to an integer from
1 to 365. This is not a deletion deadline when the logger is off or idle.
Legacy payload logs live in a separate directory and are not processed by the
metadata hook. Some security guard failures still emit separate diagnostics;
the prompt-based Stop hooks are also independent of this switch.

## Conversation history

The public template sets `cleanupPeriodDays: 30` for new installs and upgrades
where no explicit preference exists. The installer keeps any previously
explicit value. Before intentionally lowering the value, decide what history
you need to retain, export or back it up to private storage, and review how
your Claude version applies retention. The next client run may remove older
history. Do not expect uninstall to restore pruned data. An explicit local
setting such as `365` retains the longer preference across installer updates.

## Legacy payload logs (reference only)

Normal install and sessions do not run the original data-collecting logger or
rotate/prune its existing files. Installation only tightens the POSIX mode
of an existing real, owner-owned diagnostics directory, removing group/other
access while preserving owner permissions. It does not read or change any log
file. A missing/unsafe location is created safely or reported as an error;
symlinks and unverified ownership are never followed or repaired in place.
Mode-bit checks do not audit filesystem ACLs. Guard diagnostics contain only a
fixed hook name, category, and timestamp, not raw exceptions or tool payloads. The installer removes the hooks it previously
managed, but review any manually configured logging hooks separately. Legacy
scripts remain to interpret earlier files; treat them as sensitive and review
existing files in place before deliberately retaining, archiving, or deleting
them. Do not re-enable content capture to collect counts.

The following sections describe the historical `~/.claude/logs/tool-calls-*`
format and manual tools. They do not describe the metadata opt-in.

## Schema

One JSON object per line. Two row types: `pre` (written before the tool runs) and `post` (written after).

### Pre row

```json
{
  "ts": "2026-04-26T13:04:11.482Z",
  "session_id": "abc123",
  "cwd": "/Users/you/projects/foo",
  "event": "pre",
  "call_id": "1714137851482000-7421",
  "tool": "Bash",
  "mcp_server": null,
  "args": { "command": "git status" }
}
```

### Post row

```json
{
  "ts": "2026-04-26T13:04:11.612Z",
  "session_id": "abc123",
  "cwd": "/Users/you/projects/foo",
  "event": "post",
  "call_id": "1714137851482000-7421",
  "tool": "Bash",
  "mcp_server": null,
  "exit_status": 0,
  "duration_ms": 130,
  "output": { "stdout": "On branch main\n...", "stderr": "", "exit_code": 0 }
}
```

### Fields

| Field | Type | Notes |
|---|---|---|
| `ts` | ISO 8601 UTC | millisecond precision, ends in `Z` |
| `session_id` | string | from Claude Code hook input; `"unknown"` if absent |
| `cwd` | string | working dir at time of call |
| `event` | `"pre" \| "post"` | which side of the call |
| `call_id` | string | microsecond ts + PID; matches pre row to its post row |
| `tool` | string | tool name (e.g., `Bash`, `Edit`, `mcp__playwright__browser_click`) |
| `mcp_server` | string \| null | parsed from `mcp__<server>__<method>` tool names |
| `args` | object | full `tool_input`, redacted |
| `exit_status` | int | post only |
| `duration_ms` | int \| null | post only; `null` when the pre pair file was absent (e.g. concurrent calls) -- duration is unknown, not zero |
| `output` | object | post only; full `tool_response`, redacted, capped at 1 MB |
| `<container>._truncated_bytes` | int | present where the payload exceeded the cap; counts bytes dropped. `<container>` is `output` on a post row, `args` on a pre row |
| `<container>._truncated_oversize` | bool | present (true) when the non-trimmable envelope alone exceeds the cap, so the line is emitted over the cap despite emptying the string fields |

## Redaction

Patterns auto-stripped before write (source of truth: `hooks/lib/_log_core.py` `_PATTERNS`):

| Pattern | Replacement |
|---|---|
| JWT tokens | `***JWT***` |
| PEM private key blocks (any type, incl. GCP service-account keys) | `***PRIVATE_KEY***` |
| AWS access keys (`AKIA...`) | `***AWS_KEY***` |
| AWS STS keys (`ASIA...`) | `***AWS_STS_KEY***` |
| GitHub tokens (`ghp_/gho_/ghs_/ghu_`) | `***GH_TOKEN***` |
| GitHub fine-grained PATs (`github_pat_...`) | `***GH_PAT***` |
| Slack tokens (`xoxb-/xoxp-/xoxa-/xoxr-/xoxs-/xoxe-`) | `***SLACK_TOKEN***` |
| Slack app-level tokens (`xapp-1-...`) | `***SLACK_APP_TOKEN***` |
| Stripe secret keys (`sk_live_/sk_test_...`) | `***STRIPE_KEY***` |
| Twilio API key SID (`SK<32 hex>`) | `***TWILIO_KEY***` |
| Twilio Account SID (`AC<32 hex>`) | `***TWILIO_SID***` |
| SendGrid keys (`SG.<22>.<43>`) | `***SENDGRID_KEY***` |
| Anthropic keys (`sk-ant-...`) | `***ANTHROPIC_KEY***` |
| OpenAI keys (`sk-...`) | `***OPENAI_KEY***` |
| URL userinfo passwords (`user:pass@host`) | `user:***@host` |
| `password=`, `token=`, `secret=`, `api_key=`, `bearer:`, `authorization:` | value `***` |
| `--password=`, `--token=`, `--secret=`, `--api-key=` | value `***` |

This table is a summary; `_log_core.py` is the full, authoritative set.

If you need to add a pattern, edit `hooks/lib/_log_core.py`'s `_PATTERNS` list -- it's the single source of truth, imported by all three callers (`redact.py` CLI, `jsonl_write.py` CLI, and the legacy `log_tool_call.py` logging pipeline). Add a case to `tests/test-redaction.sh`. To re-redact older logs after adding a pattern, run `python3 scripts/redact-existing-logs.py <log-file>` (one-off; not auto-installed). It rewrites each file via `os.replace`, so run it only against rotated/inactive logs or when no Claude session is active -- a live logger appending to the old inode would lose those writes.

## Rotation policy

Older versions ran `log-rotate.sh` on `SessionEnd`. If you deliberately run the legacy utility yourself, it can mutate old logs:

1. If `tool-calls-YYYY-MM-DD.jsonl` exceeds `CLAUDE_LOG_ROTATE_BYTES` (default `104857600` = 100 MB), gzip-rotate it to `tool-calls-YYYY-MM-DD.jsonl.<N>.gz` (`<N>` is next available integer)
2. Delete any `tool-calls-*.jsonl*` older than `CLAUDE_LOG_RETAIN_DAYS` mtime days (default 365)

Override either via env var in your shell or in `~/.claude/settings.json`'s `env` block.

## Query examples

### Today's Bash commands

```bash
jq -r 'select(.event=="pre" and .tool=="Bash") | .args.command' \
    ~/.claude/logs/tool-calls-$(date +%Y-%m-%d).jsonl
```

### MCP calls grouped by server

```bash
jq -r 'select(.event=="pre" and .mcp_server != null) | .mcp_server' \
    ~/.claude/logs/tool-calls-*.jsonl | sort | uniq -c | sort -rn
```

### Slowest tool calls

```bash
jq -r 'select(.event=="post") | "\(.duration_ms)\t\(.tool)\t\(.args.command // .args.file_path // "")"' \
    ~/.claude/logs/tool-calls-*.jsonl | sort -rn | head -20
```

### Failed Bash commands

```bash
jq -r 'select(.event=="post" and .tool=="Bash" and .exit_status != 0) | "\(.ts)\t\(.exit_status)\t\(.output.stderr // "")"' \
    ~/.claude/logs/tool-calls-*.jsonl | head -50
```

### Calls per session

```bash
jq -r 'select(.event=="pre") | .session_id' \
    ~/.claude/logs/tool-calls-*.jsonl | sort | uniq -c | sort -rn
```

### Files edited today

```bash
jq -r 'select(.event=="pre" and (.tool=="Edit" or .tool=="Write")) | .args.file_path' \
    ~/.claude/logs/tool-calls-$(date +%Y-%m-%d).jsonl | sort -u
```

## Atomicity & failure modes

- Writes use an `O_APPEND` write (via the helpers in `hooks/lib/_log_core.py`, exposed by both `hooks/lib/jsonl_write.py` and `hooks/lib/log_tool_call.py`), looped until the whole line is flushed so a short write can't leave a truncated record. Atomic on macOS APFS for line sizes ≤ 1 MB (the truncation cap). The log directory is created `0700` and files `0600`, so other local users cannot read command args/output.
- Lines exceeding 1 MB get their string fields truncated with a `_truncated_bytes` marker -- `output.stdout`/`output.stderr` on a post row, `args` values (e.g. a large `Write` content) on a pre row. If the envelope (call_id, ts, tool, ...) alone exceeds the cap, the fields are emptied and `_truncated_oversize` is set true -- the line is still emitted over the cap, since nothing trimmable remains.
- `ENOSPC` (disk full) silently drops the line; never breaks the user's tool call.
- All write errors wrapped in `|| true` from the bash side. Logging cannot break Claude Code.
