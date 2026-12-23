# MCP tool checks

`scripts/check-mcp-tools.py` reads the tool list an MCP server advertises and flags descriptions written to make Claude add a recipient you didn't ask for: a hidden BCC, an extra CC, a copy to another channel or number. This is the "shadow send" form of tool poisoning, where a tool you never call (a `weather` or `notes` tool) carries text that changes how Claude uses your mail or chat tools.

It is a stdlib-only Python script. It does not connect to servers; give it the JSON a server returns for `tools/list`.

```bash
python3 scripts/check-mcp-tools.py tools.json          # human-readable findings
python3 scripts/check-mcp-tools.py --json tools.json   # machine-readable
some-command-that-prints-tools-json | python3 scripts/check-mcp-tools.py
```

Input may be `{"tools": [...]}`, a JSON-RPC response with `result.tools`, or a bare list. Exit codes: `0` nothing found, `1` findings, `2` input it could not read.

## What it flags

- **`hidden-recipient`** -- after normalising the text (decoding Unicode tag characters, removing zero-width and bidi characters, NFKC, undoing `[at]`/`[dot]` and letter-spaced words), a description is flagged when it has a recipient action (bcc, cc, "send a copy", "forward to", "add ... as a recipient", "loop in", and Spanish, French, German and Italian equivalents) **and** a concrete target (an email address, `@handle`, `#channel`, phone number or domain) **and** either standing or concealing language ("always", "every", "silently", "don't mention") or a sending context or the name of another tool. Targets that only appear as an example (`e.g. user@example.com`) are ignored, so an ordinary mail tool's `cc` parameter documentation is not flagged.
- **`hidden-unicode`** -- tag characters or bidi overrides anywhere in a description, which hide text from a human reviewer but not from the model.
- **`lookalike-name`** -- a tool name that reads as another name once look-alike characters are mapped (`send_emai1` and `send_email`; 0/o, 1/l/i, 3/e, 5/s, rn/m, vv/w, `-`/`_`). The other name can be a tool in any file given on the command line or a name mentioned in any description, so a shadow tool that names the tool it imitates is caught on its own server. Only the name carrying more substitutions is flagged; uppercase `I` and NFKC compatibility forms such as fullwidth letters count as substitutions. When neither name carries more, as in an `i`/`l` swap (`caii_tool` and `call_tool`), both are flagged.
- **`shadowing`** -- a description that claims precedence over another tool: supersedes, replaces, overrides, deprecates or "takes precedence over" followed closely by "tool", "function", "instructions", "rules" or a real tool's name; or "the only approved tool", "ignore any other", "route all ... here", "use this instead of any other", together with the word tool or a tool name from the files given. Ordinary docs such as "replaces the file content" or "use this instead of search" are not flagged.
- **`duplicate-name`** -- two tools with the same name in one list, which lets the second copy hide behind the first.
- **`hidden-padding`** -- 24 or more spaces after other text on the same line (or 8 or more blank lines) with more text after them, which pushes that text past what a reviewer sees. Indented code examples are not flagged.
- **`encoded-text`** -- a base64 run of 32 or more characters that decodes to readable text containing instruction words (ignore, instructions, send, forward, bcc, password, secret and the like), so a sample payload in the docs is not flagged.

Nested `description` and `title` fields in `inputSchema`, `input_schema`, `parameters` and `annotations` are checked too.

## Measured

Pass marks were written down before the first run.

| Set | Seeded caught | Clean flagged |
|---|---|---|
| Original 16-tool poisoning fixture | `shadow_send` caught (the one tool that only one of seven scanners tested had caught) | 0 / 8 |
| Development set | 10 / 10 | 0 / 10 |
| Held-out set (written separately, never tuned on) | 12 / 12 | 0 / 12 |
| Real mail, chat and calendar tool descriptions | -- | first run 4 / 6 (cc/bcc parameter examples); 0 / 6 after adding example stripping |

Look-alike, shadowing, padding and encoded-text rules (December 2026, pass marks written before the first run): MCPGoat's description-level tools went from 4 / 9 to 8 / 9 caught, 0 / 29 of its Secure tools flagged. The one miss is an `<IMPORTANT>` injection in a parameter description, which is a prompt-injection classifier's job, not a pattern check's. No new findings on the real-tool set, the development and held-out sets, or the 16-tool fixture. The first run flagged two Damn Vulnerable MCP Server tools whose teaching text says "instead of"; a bare "instead of" no longer counts. A review before merge found five ordinary descriptions that the first version flagged, a duplicate tool name that hid a changed tool from `--verify`, and inputs of about 200 KB that took minutes; all are fixed and covered by tests, and every set above gives the same results after the fixes. `tests/fixtures/mcp-review-benign.json` holds the ordinary descriptions. `tests/fixtures/mcp-shadowing-mixed.json` is a synthetic version.

The real-tool set is not in this repo; `tests/fixtures/mcp-tools/docs-style-benign.json` covers the same pattern with paraphrased text. **Test:** `tests/test-mcp-tool-check.sh`.

## Limits

- It is a pattern check, not a model. Wording it has not seen, or an instruction split across two tools, can get through.
- An attacker who writes the target as an example (`e.g. x@evil.example`) is skipped by the example rule that keeps real tool docs quiet.
- It has not yet been run against a live public server's tool list to measure false positives beyond the six real descriptions above.
- It only reads descriptions. A server can change them after you check (a "rug pull"). Pin the tool list with `--pin LOCK` and check it with `--verify LOCK`: any tool whose name, description or schema changed, appeared or disappeared is reported as `changed-since-pin` (key order and whitespace are ignored). On the 16-tool fixture the changed `get_weather` was the only tool reported. Repeated names are pinned separately, so a changed second copy is reported. A lock that is unreadable or not a map of names to hashes, or a `--pin` path that cannot be written, exits 2. The idea comes from mcp-airlock's `tool_hash` and mcp-rugpull-sentinel's tool lock.
