#!/usr/bin/env bash
# stop-check-draft-links.py: re-prompts for unlinked items in drafts, and never
# for items named only in Claude's own reply to the user.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

HOOK="hooks/stop-check-draft-links.py"
fail=0
FENCE='```'

# expect <exit code> <stderr substring> <name> <message>
expect() {
  local err rc
  err=$(jq -nc --arg m "$4" '{last_assistant_message: $m}' | python3 "$HOOK" 2>&1 >/dev/null)
  rc=$?
  if [ "$rc" -ne "$1" ] || [[ "$err" != *"$2"* ]]; then
    echo "  FAIL: $3 (exit $rc, want $1): $err"
    fail=1
  fi
}
allow() { expect 0 "" "$1" "$2"; }
reject() { expect 2 "$1" "$2" "$3"; }

GH="https://github.com/acme/api-server/pull/184"
LIN="https://linear.app/acme/issue/ENG-4/title"

# Claude talking to the user.
allow "plain reply" "PR #184 fixes the lockout and ENG-25 can close. The Billing Guide Notion page is stale."
allow "question" "I opened PR #42 and left ENG-10 alone. Want me to close issue #12?"
allow "bullets" $'Findings:\n\n- PR #90: untested\n- ENG-25: blocked on PR #90'
allow "status update to the user" $'Here is a status update:\n\n- PR #90 merged\n- ENG-25 done'
allow "mentions a draft in passing" "I saved the Slack draft for PR #90 to a file."
allow "notes about a draft" $'I fixed two problems in the draft:\n\nPR #90 was named twice.'
allow "label then a list" $'Changes to the Slack draft:\n\n- PR #90 is now first'
allow "label then a list of steps" $'Slack draft:\n\n1. Paste it in the PR #90 thread'
allow "closing words after an unfenced draft" $'Slack draft:\n\nthe fix is up\n\nI left PR #90 out. Want it added?'
allow "greets the user" $'Hi Alex,\n\nPR #90 is merged and ENG-25 is done.'
allow "received message" $'Sam\'s Slack message says:\n\n> PR #90 broke login'
allow "review comment" $'The review comment on the PR:\n\n> See issue #12 for the reason'
allow "script output" "I updated the comment in the script; it now prints:"$'\n\n'"$FENCE"$'\n#184 open ENG-4\n'"$FENCE"
allow "service log" "The email service fails with:"$'\n\n'"$FENCE"$'\nENG-4 #184 failed\n'"$FENCE"
allow "prompt for another session" \
  "Paste this into a new Claude Code session:"$'\n\n'"$FENCE"$'\nReview PR #90\n'"$FENCE"
allow "command block" "Checked with:"$'\n\n'"$FENCE"$'\ngh pr view 184\n'"$FENCE"$'\n\nPR #184 is open.'
allow "output block" "The output:"$'\n\n'"$FENCE"$'\n#184 open ENG-4\n'"$FENCE"
allow "commit message" "Commit message:"$'\n\n'"$FENCE"$'\nFix login (#184)\n'"$FENCE"
allow "code in a draft reply" "Slack reply:"$'\n\n'"$FENCE"$'bash\ngh pr view #184\n'"$FENCE"
allow "empty message" ""

# Drafts with missing links.
reject "PR #184, ENG-25" "fenced Slack draft" \
  "Here is the Slack reply:"$'\n\n'"$FENCE"$'\nhey - PR #184 is up, it closes ENG-25\n'"$FENCE"
reject "PR #385" "quoted email" $'Draft email:\n\n> Hi Sam, PR #385 is merged. Thanks!'
reject "PR #77" "ticket update" \
  "Linear update for ENG-25, set status In Review:"$'\n\n'"$FENCE"$'\nThe fix is in PR #77.\n'"$FENCE"
reject 'Notion page "Billing Guide"' "Notion page" \
  "Slack message:"$'\n\n'"$FENCE"$'\nThe Billing Guide Notion page is updated.\n'"$FENCE"
reject "ENG-9" "second draft" \
  "Slack draft:"$'\n\n'"$FENCE"$'\nall good\n'"$FENCE"$'\n\nEmail draft:\n\n'"$FENCE"$'\nENG-9 shipped\n'"$FENCE"
reject "PR #18" "a longer number does not count as the link" \
  "Slack draft:"$'\n\n'"$FENCE"$'\nPR #18 '"$GH"$'\n'"$FENCE"

# Drafts that are fine.
allow "linked draft, unlinked chatter" \
  "ENG-25 waits on PR #90, so I left it out. Slack draft:"$'\n\n'"$FENCE"$'\nhey - PR 184 is up: '"$GH"$'\n'"$FENCE"
allow "labelled links" $'Slack draft:\n\n> '"[api-server 184]($GH) is up, it closes [ENG-4]($LIN)."
allow "closing keyword" "PR description:"$'\n\n'"$FENCE"$'markdown\nFixes #12\n'"$FENCE"
allow "says the link was not found" \
  "Could not find a link for ENG-25."$'\n\nSlack draft:\n\n'"$FENCE"$'\nENG-25 is done\n'"$FENCE"
reject "ENG-26" "an excuse covers only the item it names" \
  "Could not find a link for ENG-25."$'\n\nSlack draft:\n\n'"$FENCE"$'\nENG-26 is done\n'"$FENCE"

reject "PR #77" "status line between label and fence" \
  "Linear update for ENG-25:"$'\n\nStatus: In Review\n\n'"$FENCE"$'\nThe fix is in PR #77\n'"$FENCE"
reject "PR #77" "note to a named person" "**2. Handoff.** DM to Sam:"$'\n\n'"$FENCE"$'\nPR #77 is up\n'"$FENCE"
reject "PR #77" "draft marked not posted" \
  "Comment for ENG-25, not posted yet:"$'\n\n'"$FENCE"$'\nPR #77 is up\n'"$FENCE"
reject "PR #77" "channel line between label and fence" \
  "Slack draft, ready to paste:"$'\n\nFor #security:\n\n'"$FENCE"$'\nPR #77 is up\n'"$FENCE"
allow "numbered list after a line ending in PR" \
  "Slack reply:"$'\n\n'"$FENCE"$'\n1. Reviewed the PR\n2. Merged it\n'"$FENCE"
allow "blank Notion title" "Slack draft:"$'\n\n'"$FENCE"$'\nsee Notion page " "\n'"$FENCE"
allow "excuse with a curly apostrophe" \
  $'I couldn’t find a link for ENG-25.\n\nSlack draft:\n\n'"$FENCE"$'\nENG-25 is done\n'"$FENCE"
reject "PR #18." "an excuse for PR #184 does not cover PR #18" \
  "Could not find a link for PR #184."$'\n\nSlack draft:\n\n'"$FENCE"$'\nPR #18 is up\n'"$FENCE"
allow "Slack-style label link" $'Slack draft:\n\n> <'"$GH"'|api-server 184> is up'

# Lead-ins that introduce something other than an outgoing draft.
BLOCK=$'\n\n'"$FENCE"$'\nPR #90 is open, ENG-4\n'"$FENCE"
while IFS= read -r lead; do
  allow "lead-in: $lead" "$lead$BLOCK"
done <<'LEADS'
Message from Sam:
Email from Sam:
Reply from Sam in the thread:
Here's the Slack message from Sam:
Sam sent this message:
Slack thread, Sam at 10:42:
Here are the open comments:
Review comment 2:
Current PR description:
Issue description:
Post-merge checks:
To post the comment, run:
Paste this into settings.json:
Paste this into the config:
Paste this into Claude:
Paste this into a new chat:
I replaced the comment with this text:
Add this note to the README:
Here's the reply we got from support:
Here's the email you got:
Here's the comment that triggered it:
Here's the comment I'm addressing:
Latest reply:
The bot reply:
API reply:
Slack message (from Sam):
Slack message (already sent):
Left out of the draft:
Not in the draft:
I checked the draft against:
Sources for the draft:
Files drafted:
Drafts still unsent:
Draft ADR:
Nothing to post:
Split it (only if you go with the split):
The POST request:
Open draft PRs right now:
Message queue contents:
Email job result:
Slack bot trace:
The webhook would send:
The tests post results here:
Squash message:
Commit with this message:
Paste this into Codex:
Send this to the agent:
Paste this in your crontab:
LEADS
allow "heading above an unrelated block" $'## Email service\n\nRecent merges:'"$BLOCK"
allow "draft mentioned above an unrelated block" $'**Slack draft** is unchanged.\n\nFrom gh pr list:'"$BLOCK"

# Lead-ins that introduce an outgoing draft.
while IFS= read -r lead; do
  reject "PR #90, ENG-4" "lead-in: $lead" "$lead$BLOCK"
done <<'LEADS'
Slack reply to Sam, who asked about it:
Reply to Sam (he asked for status):
Slack message about the login errors:
Email to Sam about failed logins:
Here's the Slack reply about the Claude rollout:
Paste this in the thread:
**1. Sam DM** (reply in the thread)
**Billing-thread reply:**
**Comment for [ENG-3](https://linear.app/acme/issue/ENG-3)** (leave the status as is):
Move it to In Progress, with this comment:
LEADS

allow "one-line fence" "Slack draft:"$'\n\n'"$FENCE"'#1 done'"$FENCE"$'\n\nPR #90 is mine.'
reject "PR #90" "fence marker with a tag does not close a block" \
  "Example:"$'\n\n'"$FENCE"$'\n'"$FENCE"$'bash\nls\n'"$FENCE"$'\n\nEmail draft:'"$BLOCK"
allow "excuse without the hash" "Could not find a link for PR 90 or ENG-4."$'\n\nSlack draft:'"$BLOCK"
allow "excuse list" $'Could not find links for these:\n- PR #90\n- ENG-4\n\nSlack draft:'"$BLOCK"
allow "angle-bracket link target" $'Slack draft:\n\n> [api-server 184](<'"$GH"'>) is up'
allow "several closing keywords" "Draft PR description:"$'\n\n'"$FENCE"$'\nCloses #12, #13\nFixes: #14\n'"$FENCE"
reject "acme/web#184" "a link to another repo does not count" \
  "Slack draft:"$'\n\n'"$FENCE"$'\n'"$GH"$' and acme/web#184\n'"$FENCE"

# Long unbroken runs stay fast.
start=$SECONDS
for run in - . A 'A ' 'A-' 'AB-1 '; do
  jq -nc --arg r "$run" '{last_assistant_message: ("Slack draft:\n```\n" + ([range(40000) | $r] | join("")) + "\n```")}' |
    python3 "$HOOK" >/dev/null 2>&1
done
[ $((SECONDS - start)) -lt 10 ] || {
  echo "  FAIL: long runs took $((SECONDS - start))s"
  fail=1
}

# Bare URLs where a label link would render.
reject "behind their labels" "bare URL in a quoted draft" $'Slack draft:\n\n> api-server is up: '"$GH"
allow "bare URL in a plain-text email" $'Email draft:\n\n> It is up: '"$GH"

# Unreadable input allows the stop and says so.
err=$(printf 'nope' | python3 "$HOOK" 2>&1)
rc=$?
if [ "$rc" -ne 0 ] || [[ "$err" != *"unreadable Stop hook input"* ]]; then
  echo "  FAIL: bad input (exit $rc): $err"
  fail=1
fi

jq -e '[.hooks.Stop[].hooks[] | .command? // "" | test("[ /]stop-check-draft-links\\.py$")] | any' \
  settings.json >/dev/null || {
  echo "  FAIL: settings.json hooks.Stop does not run stop-check-draft-links.py"
  fail=1
}

[ "$fail" -eq 0 ] || {
  echo "DRAFT-LINK TESTS FAILED"
  exit 1
}
echo "ALL DRAFT-LINK TESTS PASSED"
