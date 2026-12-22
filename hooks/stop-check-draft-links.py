#!/usr/bin/env python3
"""Stop hook (command type): ask for missing links in drafts, and only in drafts.

A draft is a code block or quote block that the response introduces as text for
the user to send to other people. Claude's own replies to the user are never
checked. Exit 2 re-prompts with the reason on stderr; exit 0 allows the stop.
See docs/HOOKS.md.
"""

from __future__ import annotations

import json
import re
import sys
from typing import NamedTuple

TEXT = r"(?:message|reply|comment|post|update|note|dm|e-?mail|announcement|description|body|text)"
CHANNEL = (
    r"(?:slack|e-?mail|linear|ticket|github|status|standup|weekly|team|pr|issue|notion)"
)
# A label that is a message on its own: "Slack reply:", "Linear update for ENG-1, ...:"
LABEL = re.compile(
    rf"[\s*_#\d.)-]{{0,20}}(?:here(?:['\u2019]s| is) )?(?:the |a |your )?"
    rf"(?:{CHANNEL} (?:reply|message|post|update|comment|note|announcement)"
    rf"|(?:[\w-]{{1,30}}[ -]){{0,2}}(?:dm|reply)(?: thread)?|e-?mail)"
    rf"(?=\s*(?:[:,(*]|to\b|for\b|about\b|in\b|on\b|$))",
    re.I,
)
DRAFTING = re.compile(
    rf"\b(?:draft(?:s|ed)?(?! (?:PR|pull|issue)s?\b)"
    rf"|(?:suggested|proposed|revised|updated|new) (?:{CHANNEL} )?{TEXT}"
    rf"|(?:to|ready to) (?:paste|post|send)"
    rf"|(?:paste|post|send|reply with) (?:this|the)(?: (?:{CHANNEL} )?{TEXT})?(?= |:|\*|$)"
    rf"|with (?:this|the) (?:{CHANNEL} )?(?!text){TEXT}"
    rf"|here(?:['\u2019]s| is) (?:the|a|your) (?:{CHANNEL} )?"
    rf"(?:reply|message|comment|post|dm|e-?mail))\b",
    re.I,
)
# "DM to Sam", "comment for [ENG-1](url)": the recipient is capitalized or a channel.
ADDRESSED = re.compile(
    rf"\b(?i:{TEXT})\b(?i: \([^)\n]{{0,40}}\))? (?:to|for) (?:the )?[\[*@#`]{{0,3}}[A-Z#]"
)
# Text that came from someone else, or that goes into a tool instead of to a person.
NOT_OUTGOING = re.compile(
    rf"\b(?:{TEXT} (?:from|by)|sent (?:this|me|you)|(?:says?|said|wrote|writes|reads)\s*:|"
    r"commit|squash|codex|chatgpt|crontab|terminal|shell|session|prompt|agent|"
    r"claude code|(?:checked|tested|ran) with|output|prints?|returns?)\b"
    r"|\brun[\s*_]*:|\b(?:we|you|i) got\b|\balready sent\b|\(from\b"
    r"|\b(?:in|of|for|against|from) the draft\b(?! (?:reply|message|comment)\b)"
    r"|\bdraft against\b|\bfiles? drafted\b|\bdrafts still\b|\bto the (?:readme|changelog)\b"
    r"|\bdraft (?:plan|adr|spec)\b|\bnothing to (?:paste|post|send)\b|\bthings to send\b"
    r"|\binto (?:a new chat|claude|cursor|the (?:config|file)|`?[\w./~-]+\.\w{2,5}\b)"
    r"|\b(?:latest|their|his|her|bot|server|api|support) reply\b"
    r"|\bhere(?:['\u2019]s| is) the \w+ (?:that \w+ed\b|i['\u2019]m )"
    r"|\b(?:says?|said|wrote|writes|reads|asked|replied)[\s*_]*:"
    rf"|\w['\u2019]s (?:{CHANNEL} )?{TEXT}\b(?! (?:to|for)\b)",
    re.I,
)
LEAD_IN_LINES = 3
PROSE_FENCES = {"", "text", "txt", "md", "markdown", "slack", "mrkdwn", "plaintext"}
FENCE = re.compile(r"\s*(`{3,}(?=[^`]*$)|~{3,})\s*([\w-]*)")

URL = re.compile(r"https?://[^\s<>|)\]\"'`]+")
GITHUB_ITEM = re.compile(
    r"\b(?:PRs?|pull requests?|issues?|discussions?)[ \t]{1,5}#?(\d{1,9})\b"
    r"|(?<![\w&/.-])[\w.-]{0,100}(?:/[\w.-]{1,100})?#(\d{1,9})\b",
    re.I,
)
CLOSING_KEYWORD = re.compile(
    r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?):? (?:[\w.-]{1,100}/[\w.-]{1,100})?#\d+"
    r"(?:,? (?:and )?#\d+){0,20}",
    re.I,
)
LINEAR_ITEM = re.compile(r"\b([A-Z][A-Z0-9]{1,6})-\d{1,9}\b")
NOT_LINEAR = set(
    (
        "AES COVID CVE CWE EC GPT HTTP ISO MD PEP Q1 Q2 Q3 Q4 "
        "RFC RS RSA SEV SHA SOC TLS UTC UTF WCAG WPA"
    ).split()
)
NOTION_ITEM = re.compile(
    r"(?<![\w-])((?:[A-Z][\w-]{0,40}[ \t]){1,8})Notion (?:page|doc|database)\b"
    r"|\bNotion (?:page|doc|database) [\"'\u201c]([^\"'\u201d\n]{1,80})[\"'\u201d]"
)
NOTION_URL = re.compile(r"\bnotion\.(?:so|site|com)/")
ARTICLES = {"The", "A", "An", "This", "That", "Our", "My", "Your"}
NO_URL_FOUND = re.compile(
    r"\b(?:(?:could|can|did)(?: ?n[o'\u2019]t|not)|unable to|no) [^.\n]{0,40}\b(?:url|link)",
    re.I,
)
BARE_ITEM_URL = re.compile(
    r"(?<!\]\()(?<!\]\(<)https?://(?:github\.com/[\w.-]{1,100}/([\w.-]{1,100})/"
    r"(?:pull|issues|discussions)/(\d+)"
    r"|linear\.app/[\w-]{1,100}/issue/([A-Z][A-Z0-9]{0,9}-\d+))(?![^\s<>]{0,200}\|)"
)
MAX_DRAFT_CHARS = 20_000
MAX_LISTED = 15


class Draft(NamedTuple):
    text: str
    renders_links: bool


def _is_cue(line: str) -> bool:
    if NOT_OUTGOING.search(line):
        return False
    return (
        any(p.search(line) for p in (DRAFTING, ADDRESSED))
        or LABEL.match(line) is not None
    )


def _introduces_draft(lead_in: list[str]) -> bool:
    """Whether the lines above a block, nearest last, introduce it as a draft."""
    if not lead_in:
        return False
    if _is_cue(lead_in[-1]):
        return True
    # A status or channel line may sit between the label and the block.
    detail = re.compile(
        r"[\s*_]*(?:status|set status|channel|subject|to|for|in)\b[^\n]{0,80}", re.I
    )
    for line in reversed(lead_in):
        if _is_cue(line):
            return line.rstrip(" *_").endswith(":") or line.lstrip().startswith(
                "**Draft"
            )
        if not detail.fullmatch(line):
            return False
    return False


def find_drafts(message: str) -> list[Draft]:
    """Return the code and quote blocks introduced as text for other people."""
    lines = message.splitlines()
    drafts: list[Draft] = []
    lead_in: list[str] = []
    i = 0
    while i < len(lines):
        fence = FENCE.match(lines[i])
        quote = lines[i].lstrip().startswith(">")
        if not fence and not quote:
            if lines[i].strip():
                lead_in = [*lead_in, lines[i][:500]][-LEAD_IN_LINES:]
            i += 1
            continue
        start = i + 1 if fence else i
        end = i + 1
        while end < len(lines) and (
            not re.fullmatch(rf"\s*{fence.group(1)}{fence.group(1)[0]}*\s*", lines[end])
            if fence
            else lines[end].lstrip().startswith(">")
        ):
            end += 1
        prose = quote or (fence is not None and fence.group(2).lower() in PROSE_FENCES)
        if prose and _introduces_draft(lead_in):
            email = re.search(r"\be-?mail\b", " ".join(lead_in), re.I)
            body = "\n".join(lines[start:end])[:MAX_DRAFT_CHARS]
            drafts.append(Draft(body, renders_links=quote and not email))
        lead_in = []
        i = end + 1 if fence else end
    return drafts


def unlinked_items(draft: str) -> list[str]:
    """Return the GitHub, Linear and Notion items a draft names without a URL."""
    urls = "\n".join(URL.findall(draft))
    linked = re.findall(r"/([\w.-]+)/(?:pull|issues|discussions)/(\d+)", urls)
    linked_ids = {
        m.upper() for m in re.findall(r"\b[A-Z][A-Z0-9]{1,6}-\d+\b", urls, re.I)
    }
    prose = CLOSING_KEYWORD.sub(" ", URL.sub(" ", draft))
    missing: list[str] = []
    for match in GITHUB_ITEM.finditer(prose):
        number = match.group(1) or match.group(2)
        repo = re.search(r"/([\w.-]+)#", match.group(0))
        if not any(n == number and (not repo or r == repo.group(1)) for r, n in linked):
            missing.append(match.group(0).strip())
    for match in LINEAR_ITEM.finditer(prose):
        if match.group(1) not in NOT_LINEAR and match.group(0) not in linked_ids:
            missing.append(match.group(0))
    if not NOTION_URL.search(urls):
        for match in NOTION_ITEM.finditer(prose):
            words = (match.group(2) or match.group(1)).split()
            title = " ".join(words[1:] if words and words[0] in ARTICLES else words)
            if title:
                missing.append(f'Notion page "{title}"')
    return list(dict.fromkeys(missing))


def _excuses(message: str) -> str:
    """Return the text that says a link was not found, with any list under it."""
    found: list[str] = []
    in_list = False
    for line in message.splitlines():
        if in_list and (not line.strip() or re.match(r"\s*[-*\u2022] ", line)):
            found.append(line)
            continue
        hits = [s for s in re.split(r"(?<=[.!?])\s", line) if NO_URL_FOUND.search(s)]
        found += hits
        in_list = bool(hits) and line.rstrip(" *_").endswith(":")
    return "\n".join(found)


def _is_excused(item: str, excuses: str) -> bool:
    if item.startswith("Notion page "):
        name = re.escape(item.removeprefix("Notion page ").strip('"'))
    elif LINEAR_ITEM.fullmatch(item):
        name = re.escape(item)
    else:
        name = r"#?" + re.findall(r"\d+", item)[-1]
    return re.search(rf"(?<![\w-]){name}(?!\w)", excuses) is not None


def check(message: str) -> str | None:
    """Return the re-prompt reason, or None when every draft is fine."""
    excuses = _excuses(message)
    missing: list[str] = []
    bare: list[str] = []
    for draft in find_drafts(message):
        missing += [
            i for i in unlinked_items(draft.text) if not _is_excused(i, excuses)
        ]
        if draft.renders_links:
            found = BARE_ITEM_URL.findall(re.sub(r"`[^`\n]*`", " ", draft.text))
            bare += [linear or f"{repo} {number}" for repo, number, linear in found]
    if missing:
        listed = ", ".join(list(dict.fromkeys(missing))[:MAX_LISTED])
        return (
            f"In the drafted message, add links for: {listed}. Get GitHub URLs with "
            "gh pr view N --json url or gh issue view N --json url, Linear URLs from the Linear "
            "tools, and Notion URLs from Notion search or fetch. If a link cannot be found, say "
            "'could not find a link for ITEM' outside the draft."
        )
    if bare:
        listed = ", ".join(list(dict.fromkeys(bare))[:MAX_LISTED])
        return (
            "In the drafted message, put these links behind their labels as markdown links, e.g. "
            f"[repo 123](url), and drop the bare URLs: {listed}."
        )
    return None


def main() -> int:
    try:
        message = json.load(sys.stdin)["last_assistant_message"]
    except (ValueError, KeyError, TypeError) as err:
        print(
            f"stop-check-draft-links.py: unreadable Stop hook input: {err!r}",
            file=sys.stderr,
        )
        return 0
    reason = check(message) if isinstance(message, str) else None
    if reason is None:
        return 0
    print(reason, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
