# Claude Defaults

## Pull request review

During manual PR reviews, especially public PRs, use Contrarian
(`$contrarian:contrarian` in Codex, `/contrarian:contrarian` in Claude Code)
to try to disprove material claims about correctness, integration, and safety.
Run only non-destructive checks, at the exact commit under review.

Record the commit SHA and, for each claim checked, the steps, observed result,
and coverage limits. If Contrarian cannot run, disclose that in the review and
independently test the claim with a bounded check. Follow the usual review, test,
and approval requirements.
