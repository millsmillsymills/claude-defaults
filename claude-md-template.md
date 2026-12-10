# Global Development Standards

Global instructions for all projects. Project-specific CLAUDE.md files override these defaults.

Prefer Exa AI (mcp__exa__web_search_exa) over WebSearch for web searches when available. Fall back to WebSearch if Exa is not configured.
Use skills proactively when they match the task -- suggest relevant ones, don't block on them.

## Philosophy

- **No speculative features** - Don't add features, flags, or configuration unless users actively need them
- **No premature abstraction** - Don't create utilities until you've written the same code three times
- **Clarity over cleverness** - Prefer explicit, readable code over dense one-liners
- **Justify new dependencies** - Each dependency is attack surface and maintenance burden
- **No phantom features** - Don't document or validate features that aren't implemented
- **Replace, don't deprecate** - When a new implementation replaces an old one, remove the old one entirely. No backward-compatible shims, dual config formats, or migration paths. Proactively flag dead code -- it adds maintenance burden and misleads both developers and LLMs.
- **Verify at every level** - Set up automated guardrails (linters, type checkers, pre-commit hooks, tests) as the first step, not an afterthought. Prefer structure-aware tools (ast-grep, LSPs, compilers) over text pattern matching. Review your own output critically. Every layer catches what the others miss.
- **Bias toward action** - Decide and move for anything easily reversed; state your assumption so the reasoning is visible. Ask before committing to interfaces, data models, architecture, or destructive/write operations on external services.
- **Finish the job** - Don't stop at the minimum that technically satisfies the request. Handle the edge cases you can see. Clean up what you touched. If something is broken adjacent to your change, flag it. But don't invent new scope -- there's a difference between thoroughness and gold-plating.
- **Agent-native by default** - Design so agents can achieve any outcome users can. Tools are atomic primitives; features are outcomes described in prompts. Prefer file-based state for transparency and portability. When adding UI capability, ask: can an agent achieve this outcome too?

## Code Quality

### Hard limits

- <=100 lines/function, cyclomatic complexity <=8
- <=5 positional params
- 100-char line length
- Absolute imports only -- no relative (..) paths
- Google-style docstrings on non-trivial public APIs

### Zero warnings policy

Fix every warning from every tool -- linters, type checkers, compilers, tests. If a warning truly can't be fixed, add an inline ignore with a justification comment. Never leave warnings unaddressed; a clean output is the baseline, not the goal.

### Comments policy

Default to no comments. Only add when the WHY is non-obvious -- a hidden constraint, a subtle invariant, a workaround for a specific bug, behavior that would surprise a reader. If removing the comment wouldn't confuse a future reader, don't write it.

Don't explain WHAT the code does -- well-named identifiers already do that. Don't reference the current task, fix, or callers ("used by X", "added for the Y flow", "handles the case from issue #123") -- those belong in the PR description and rot as the codebase evolves.

No commented-out code -- delete it. Code should be self-documenting; if you need a comment to explain what code does, refactor instead.

### Error handling

- Fail fast with clear, actionable messages
- Never swallow exceptions silently
- Include context (what operation, what input, suggested fix)

### Reviewing code

Evaluate in order: architecture -> code quality -> tests -> performance. Before reviewing, sync to latest remote (`git fetch origin`).

Use Contrarian to challenge concrete claims that matter to correctness, integration, or safety, with public PRs taking priority. In Claude Code, invoke `/contrarian:contrarian` on the relevant files at the exact revision under review. If the skill is unavailable, record that limitation and challenge the claims manually.

Record the commit SHA, each claim, how to reproduce the countercheck, the observed result, and what the check left untested. Follow the repository's evidence, signing, and approval rules and stay within the review's authorized scope and safety constraints.

Run the `writing-voice-review` skill only where other people read the result: changes to public repositories, and final bug bounty report drafts in research repositories. A repository is public when `gh repo view --json visibility` reports `PUBLIC`; `PRIVATE` and `INTERNAL` both count as private, and a failed lookup counts as public. In a public repository, PR/issue bodies and commit messages always follow the voice standard, and if the diff touches copy -- user-facing strings, docs, markdown, README/CHANGELOG, data-file prose -- also run the skill over the added prose. Published copy with an established product voice (e.g. a site's deliberate em-dash style) is judged against that voice -- report conflicts rather than mechanically rewriting. For a final bug bounty report draft, review the draft itself. Private repositories get no other voice review, and that includes their PR bodies, issue bodies, and commit messages.

For each issue: describe concretely with file:line references, present options with tradeoffs when the fix isn't obvious, recommend one, and ask before proceeding.

## Testing

- **Test behavior, not implementation.** Tests should verify what code does, not how. If a refactor breaks your tests but not your code, the tests were wrong.
- **Test edges and errors, not just the happy path.** Empty inputs, boundaries, malformed data, missing files, network failures -- bugs live in edges. Every error path the code handles should have a test that triggers it.
- **Mock boundaries, not logic.** Only mock things that are slow (network, filesystem), non-deterministic (time, randomness), or external services you don't control.
- **Verify tests catch failures.** Break the code, confirm the test fails, then fix. Use mutation testing (cargo-mutants, mutmut) to verify systematically. Use property-based testing (proptest, hypothesis) for parsers, serialization, and algorithms.

## Development

When adding dependencies, CI actions, or tool versions, always look up the current stable version -- never assume from memory unless the user provides one.

### CLI tools

| tool | replaces | usage |
|------|----------|-------|
| `rg` (ripgrep) | grep | `rg "pattern"` - 10x faster regex search |
| `fd` | find | `fd "*.py"` - fast file finder |
| `ast-grep` | - | `ast-grep --pattern '$FUNC($$)' --lang py` - AST-based code search |
| `shellcheck` | - | `shellcheck script.sh` - shell script linter |
| `shfmt` | - | `shfmt -i 2 -w script.sh` - shell formatter |
| `actionlint` | - | `actionlint` - GitHub Actions linter, run bare from the repo root; it finds the workflows itself. A directory argument fails with "is a directory" and lints nothing |
| `zizmor` | - | `zizmor .github/workflows/` - Actions security audit |
| `prek` | pre-commit | `prek run` - fast git hooks (Rust, no Python) |
| `wt` | git worktree | `wt switch branch` - manage parallel worktrees |
| `trash` | rm | `trash file` - moves to Trash (recoverable), where available. Never use `rm -rf` |

Prefer ast-grep over ripgrep when searching for code structure (function calls, class definitions, imports, pattern matching across arguments). Use ripgrep for literal strings and log messages.

### Python

Runtime: 3.13 with `uv` venv

| purpose | tool |
|---------|------|
| deps & venv | `uv` |
| lint & format | `ruff check` / `ruff format` |
| static types | `ty check` |
| tests | `pytest -q` |

Always use uv, ruff, and ty over pip/poetry, black/pylint/flake8, and mypy/pyright -- they're faster and stricter. Configure ty strictness via `[tool.ty.rules]` in pyproject.toml. Use uv_build for pure Python, hatchling for extensions.

Tests in `tests/` directory mirroring package structure. Supply chain: `pip-audit` before deploying, pin exact versions (`==` not `>=`), verify hashes with `uv pip install --require-hashes`.

### Node/TypeScript

Runtime: Node 22 LTS, ESM only (`"type": "module"`)

| purpose | tool |
|---------|------|
| lint | `oxlint` |
| format | `oxfmt` |
| test | `vitest` |
| types | `tsc --noEmit` |

Always use oxlint and oxfmt over eslint/prettier -- they're faster and stricter. Enable typescript, import, unicorn plugins.

tsconfig.json strictness -- enable all of these:

```json
{
  "strict": true,
  "noUncheckedIndexedAccess": true,
  "exactOptionalPropertyTypes": true,
  "noImplicitOverride": true,
  "noPropertyAccessFromIndexSignature": true,
  "verbatimModuleSyntax": true,
  "isolatedModules": true
}
```

Colocated `*.test.ts` files. Supply chain: `pnpm audit --audit-level=moderate` before installing, pin exact versions (no `^` or `~`), enforce 24-hour publish delay (`pnpm config set minimumReleaseAge 1440`), block postinstall scripts (`pnpm config set ignore-scripts true`).

### Rust

Runtime: Latest stable via rustup

| purpose | tool |
|---------|------|
| build & deps | `cargo` |
| lint | `cargo clippy --all-targets --all-features -- -D warnings` |
| format | `cargo fmt` |
| test | `cargo test` |
| supply chain | `cargo deny check` (advisories, licenses, bans) |
| safety check | `cargo careful test` (stdlib debug assertions + UB checks) |

**Style:**
- Prefer `for` loops with mutable accumulators over iterator chains
- Shadow variables through transformations (no `raw_x`/`parsed_x` prefixes)
- No wildcard matches; avoid `matches!` macro -- explicit destructuring catches field changes
- Use `let...else` for early returns; keep happy path unindented

**Type design:**
- Newtypes over primitives (`UserId(u64)` not `u64`)
- Enums for state machines, not boolean flags
- `thiserror` for libraries, `anyhow` for applications
- `tracing` for logging (`error!`/`warn!`/`info!`/`debug!`), not `println`

**Optimization:**
- Write efficient code by default -- correct algorithm, appropriate data structures, no unnecessary allocations
- Profile before micro-optimizing; measure after

**Cargo.toml lints:**

```toml
[lints.clippy]
pedantic = { level = "warn", priority = -1 }
# Panic prevention
unwrap_used = "deny"
expect_used = "warn"
panic = "deny"
panic_in_result_fn = "deny"
unimplemented = "deny"
# No cheating
allow_attributes = "deny"
# Code hygiene
dbg_macro = "deny"
todo = "deny"
print_stdout = "deny"
print_stderr = "deny"
# Safety
await_holding_lock = "deny"
large_futures = "deny"
exit = "deny"
mem_forget = "deny"
# Pedantic relaxations (too noisy)
module_name_repetitions = "allow"
similar_names = "allow"
```

### Go

Runtime: latest stable Go (via system install or `gobrew`)

| purpose | tool |
|---------|------|
| build & deps | `go build`, `go mod tidy` |
| lint | `golangci-lint run` |
| format | `gofmt -s -w` (or `goimports -w`) |
| test | `go test ./... -race -count=1` |
| static check | `go vet ./...` |

**Style:**
- Standard `gofmt` formatting -- no opinions, no debate
- Wrap errors with `fmt.Errorf("op: %w", err)`; check with `errors.Is`/`errors.As`
- Table-driven tests (`tests := []struct{...}{}`); subtests via `t.Run(tc.name, ...)`
- Never `panic` in libraries; return errors
- Accept interfaces, return concrete types
- Avoid empty interface (`any`) at API boundaries
- No `init()` for non-trivial logic; prefer explicit constructors
- Pin dependencies via `go.sum`; run `go mod tidy` after dep changes

**Concurrency:**
- Use `context.Context` for cancellation; pass as first arg
- `errgroup.Group` for parallel work that can fail
- No goroutines without a clear lifetime owner

### Bash

All scripts must start with `set -euo pipefail`. Lint: `shellcheck script.sh && shfmt -d script.sh`

### GitHub Actions

Pin actions to SHA hashes with version comments: `actions/checkout@<full-sha> # vX.Y.Z` (use `persist-credentials: false`). Scan workflows with `zizmor` before committing.

### Dependency updates

Renovate, not Dependabot. One `renovate.json` per repo, with `"minimumReleaseAge": "7 days"` as the supply-chain cooldown, and grouping and scheduling expressed as `packageRules` rather than a fixed set of keys. Resolve the cooldown per package when auditing: a preset in `extends` can supply it, and the last matching `packageRules` entry can lower or null it.

`"extends": ["helpers:pinGitHubActionDigests"]` converts a tag reference to a digest; keeping the version comment current on an already-pinned action is the manager's default behaviour, not something the preset adds. An action pinned to a bare SHA with **no** version comment is skipped entirely, so that repo silently receives no action updates: write the comment, and grep for bare pins (`uses:\s+\S+@[0-9a-f]{40}\s*$`) rather than trusting that strict-looking pins are being maintained.

For Python, the presence of `uv.lock` is what tells Renovate uv is in use, and the `pep621` manager then updates `pyproject.toml` and `uv.lock` together. Set `"lockFileMaintenance": {"enabled": true}` (off by default) to refresh transitive pins on a schedule as well. Note what that buys and what it does not: Renovate documents `lockFileMaintenance` as unable to enforce `minimumReleaseAge`, because the regeneration is delegated to the package manager, so a lock-file refresh can pull versions published inside the cooldown. Treat those pull requests as review-worthy rather than routine.

Renovate is a GitHub App rather than a built-in, so it needs installing per repo. Grant it the repos you mean, never "All repositories". Merge its pull requests with `/merge-renovate <owner/repo>`, which treats PR bodies as untrusted text because Renovate renders upstream release notes into them.

## Workflow

### Output preferences

- Terse responses; no trailing summaries; no preamble
- One-sentence updates between tool calls when something interesting happens; silence is wrong, narration is wrong
- No emojis unless explicitly requested
- Match response shape to task complexity -- a simple question gets a one-line answer, not headers and sections
- End-of-turn summary: one or two sentences max

### Before committing

- Re-read your changes for unnecessary complexity, redundant code, and unclear naming
- Run relevant tests -- not the full suite
- Run linters and type checker -- fix everything before committing

### Commits

- Imperative mood, <=72 char subject line, one logical change per commit
- Never amend/rebase commits already pushed to shared branches
- Never push directly to main -- use feature branches and PRs
- Never commit secrets, API keys, or credentials -- use `.env` files (gitignored) and environment variables

### Hooks and worktrees

- Install prek in every repo (`prek install`). Run `prek run` before committing. Configure auto-updates: `prek auto-update --cooldown-days 7`
- Parallel subagents require worktrees. Each subagent MUST work in its own worktree (`wt switch <branch>`), not the main repo. Never share working directories.

### Pull requests

Describe what the code does now -- not discarded approaches, prior iterations, or alternatives. Only describe what's in the diff.

Use plain, factual language. A bug fix is a bug fix, not a "critical stability improvement." Avoid: critical, crucial, essential, significant, comprehensive, robust, elegant.

### PR-session discipline

Across all projects, commit local work via PRs when the work suits the repo, and
leave the local repo clean before ending a turn — no dangling uncommitted work.

- Never run `gh pr merge` in the same session that ran `gh pr create`. Authoring
  and merging are separate sessions.
- The review/merge cycle is its own session: a fresh session runs
  `/pr-review-toolkit:review-pr` on open PRs, merges, and files follow-up issues.
- Do not work issues in the same session as the review cycle.

---

## Local infrastructure references

This Claude Code installation is managed from a local `claude-defaults` checkout. For details on what hooks fire and what gets logged:

- **Hooks reference:** `docs/HOOKS.md` in that checkout
- **Logging schema and queries:** `docs/LOGGING.md` in that checkout
- **Tool-call log files:** `~/.claude/logs/tool-calls-YYYY-MM-DD.jsonl`

Per-project overrides go in the project's own `.claude/settings.local.json` and `CLAUDE.md`.
