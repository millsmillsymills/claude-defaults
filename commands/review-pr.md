# Review PR

Review a GitHub pull request with parallel agents, fix findings, and push.

## Usage

```
/review-pr <pr-number>
```

## Steps

1. **Fetch PR details**

   Before checkout or any write, confirm that `git` and `gh` resolve to trusted
   executables in this session. Read the PR and its repository visibility.

   ```bash
   gh pr view "$ARGUMENTS" \
     --json number,title,body,baseRefName,headRefName,baseRefOid,headRefOid,files
   gh pr diff "$ARGUMENTS"
   gh repo view --json visibility
   ```

   Check the following prerequisites without running plugins or changing the installation.

   - Check the active command list for `/pr-review-toolkit:review-pr` and verify its
     source and enabled status in this scope. Read its argument and diff rules.
     Require a way to review the PR changes even in a clean checkout. A local
     `/review-pr` or an installed plugin alone cannot establish that.
   - For ordinary `PRIVATE` or `INTERNAL` work, the toolkit suffices. Require
     `/writing-voice-review` for `PUBLIC`, failed or unknown visibility, and final
     bug bounty drafts in research repositories regardless of visibility.
   - When required, match the active voice skill to its trusted version and resolve
     its absolute root, following links. Verify readable `SKILL.md`,
     `scripts/voice_grep.py`, `references/banned-phrases.txt` and
     `references/writing-voice.md` in that same bundle. Check that `uv` resolves
     to a trusted executable. Commit input needs `git` and issue input needs `gh`.
     Keep the target repository as the working directory. Reject stale or ambiguous roots.

   Report missing or uncertain requirements locally with the reason and pause the
   affected review. Availability proves neither review coverage nor permission to publish.

2. **Check out the PR branch**
   ```bash
   gh pr checkout $ARGUMENTS
   ```

   Recheck both PR revisions and verify that `HEAD` matches `headRefOid`. Use the
   recorded SHAs in `git diff BASE...HEAD` and compare with the fetched patch and
   paths. A plain `git diff` can be empty for a changed PR. Stop on missing objects,
   changed revisions or a mismatch.

3. **Run parallel review agents**

   Launch these review agents in parallel using the Task tool:

   - Use `/pr-review-toolkit:review-pr` with supported review aspects. Keep the PR
     number out of the aspect list. Verify the agents covered the confirmed diff
     and report any missing coverage before claiming a completed review.
   - **Architecture review**: Evaluate system design, module boundaries, dependency direction
   - **Security review**: Check for injection, auth bypass, secret leaks, OWASP top 10
   - For a public PR or unknown visibility, run `/writing-voice-review` over the PR
     body and branch commit messages. Include added or edited prose in user-facing
     copy, docs, Markdown, data files, READMEs and changelogs. Respect an established
     product voice and report conflicts before rewriting. For a final bug bounty
     report draft in a research repository, review only the draft for voice.

4. **Collect and deduplicate findings**

   Merge results from all agents. Remove duplicates. Group by severity:
   - **Must fix**: Security issues, correctness bugs, data loss risks
   - **Should fix**: Code quality, missing tests, poor error handling
   - **Consider**: Style, naming, minor simplifications

5. **Fix must-fix and should-fix issues**

   For each finding:
   - Read the relevant file
   - Apply the fix
   - Run the project's test suite to verify

6. **Run quality gates**
   ```bash
   # Detect and run project-specific checks
   # Python: ruff check --fix && ruff format && ty check && pytest -q
   # Node: pnpm lint && pnpm typecheck && pnpm test
   # Rust: cargo clippy && cargo test
   ```

7. **Commit and push fixes**
   ```bash
   git add -u  # Stage only modified tracked files, never use git add -A
   git commit -m "fix: address PR review findings"
   git push
   ```

8. **Post summary as PR comment**
   ```bash
   gh pr comment $ARGUMENTS --body "## Review Summary
   - X must-fix issues found and resolved
   - Y should-fix issues found and resolved
   - Z suggestions for consideration"
   ```
