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

NOUN = (
    r"(?:slack|e-?mail|dm|reply|message|comment|post|announcement|"
    r"(?:linear|ticket|issue|status|standup|weekly|team) (?:update|note)s?|update for|"
    r"release notes?|(?:pr|pull request|issue|ticket) (?:body|description))"
)
# "Slack reply:", "Linear update for ENG-1, set status In Review:"
LABEL = re.compile(
    rf"[\s*_#\d.)-]{{0,20}}(?:(?!the |this |that |his |her |their )[\w#/-]{{1,30}} ){{0,3}}?"
    rf"(?:drafts?|{NOUN})\b",
    re.I,
)
DRAFTING = re.compile(
    rf"\bdraft(?:s|ed)?\b|\bhere(?:['\u2019]s| is| are)\b[^.\n]{{0,60}}\b{NOUN}s?\b"
    rf"|\b(?:paste|post|send|reply (?:with|in))\b|\b(?:with )?this {NOUN}\b"
    rf"|\b{NOUN} (?:to|for) \[?[A-Z]",
    re.I,
)
# Text the response reports, such as output or a received message, and text to
# paste into a tool instead of sending to a person.
REPORTED = re.compile(
    r"\b(?:says?|said|wrote|writes|asked|replied|received|prints?|printed|"
    r"returns?|returned|shows?|showed|fails?|failed|output|logs?|errors?|commit message|"
    r"(?:checked|tested|ran) with|sessions?|terminal|shell|prompt|claude)\b"
    r"|\w['\u2019]s (?:slack |e-?mail )?(?:message|reply|comment|post)\b",
    re.I,
)
LEAD_IN_LINES = 3
PROSE_FENCES = {"", "text", "txt", "md", "markdown", "slack", "mrkdwn"}

URL = re.compile(r"https?://[^\s<>|)\]\"'`]+")
GITHUB_ITEM = re.compile(
    r"\b(?:PRs?|pull requests?|issues?|discussions?)[ \t]{1,5}#?(\d{1,9})\b"
    r"|(?<![\w&/.-])[\w.-]{0,100}(?:/[\w.-]{1,100})?#(\d{1,9})\b",
    re.I,
)
CLOSING_KEYWORD = re.compile(
    r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?) (?:[\w.-]{1,100}/[\w.-]{1,100})?#\d+",
    re.I,
)
LINEAR_ITEM = re.compile(r"\b([A-Z][A-Z0-9]{1,6})-\d{1,9}\b")
NOT_LINEAR = set(
    "AES CVE CWE EC GPT HTTP ISO MD PEP RFC RSA SEV SHA SOC TLS UTF WCAG".split()  # noqa: SIM905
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
    r"(?<!\]\()https?://(?:github\.com/[\w.-]{1,100}/([\w.-]{1,100})/"
    r"(?:pull|issues|discussions)/(\d+)"
    r"|linear\.app/[\w-]{1,100}/issue/([A-Z][A-Z0-9]{0,9}-\d+))(?![^\s<>]{0,200}\|)"
)
MAX_DRAFT_CHARS = 20_000
MAX_LISTED = 15


class Draft(NamedTuple):
    text: str
    renders_links: bool


def _introduces_draft(lead_in: list[str]) -> bool:
    """Whether the lines above a block, nearest last, introduce it as a draft."""
    if not lead_in or REPORTED.search(lead_in[-1]):
        return False
    if LABEL.match(lead_in[-1]) or DRAFTING.search(lead_in[-1]):
        return True
    return any(
        LABEL.match(line)
        and (line.rstrip(" *_").endswith(":") or line.lstrip().startswith(("#", "**")))
        and not REPORTED.search(line)
        for line in lead_in[:-1]
    )


def find_drafts(message: str) -> list[Draft]:
    """Return the code and quote blocks introduced as text for other people."""
    lines = message.splitlines()
    drafts: list[Draft] = []
    lead_in: list[str] = []
    i = 0
    while i < len(lines):
        fence = re.match(r"\s*(`{3,}|~{3,})\s*([\w-]*)", lines[i])
        quote = lines[i].lstrip().startswith(">")
        if not fence and not quote:
            if lines[i].strip():
                lead_in = [*lead_in, lines[i][:500]][-LEAD_IN_LINES:]
            i += 1
            continue
        start = i + 1 if fence else i
        end = i + 1
        while end < len(lines) and (
            not lines[end].strip().startswith(fence.group(1))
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
    linked_numbers = set(re.findall(r"/(?:pull|issues|discussions)/(\d+)", urls))
    linked_ids = {
        m.upper() for m in re.findall(r"\b[A-Z][A-Z0-9]{1,6}-\d+\b", urls, re.I)
    }
    prose = CLOSING_KEYWORD.sub(" ", URL.sub(" ", draft))
    missing: list[str] = []
    for match in GITHUB_ITEM.finditer(prose):
        if (match.group(1) or match.group(2)) not in linked_numbers:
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


def _is_excused(item: str, excuses: str) -> bool:
    name = (
        item.removeprefix("Notion page ").strip('"')
        if item.startswith("Notion")
        else item
    )
    return re.search(rf"(?<!\w){re.escape(name)}(?!\w)", excuses) is not None


def check(message: str) -> str | None:
    """Return the re-prompt reason, or None when every draft is fine."""
    sentences = re.split(r"\n|(?<=[.!?])\s", message)
    excuses = "\n".join(s for s in sentences if NO_URL_FOUND.search(s))
    missing: list[str] = []
    bare: list[str] = []
    for draft in find_drafts(message):
        missing += [
            i for i in unlinked_items(draft.text) if not _is_excused(i, excuses)
        ]
        if draft.renders_links:
            found = BARE_ITEM_URL.findall(draft.text)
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
