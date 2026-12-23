# Rewrites a shell command the way bash reads it, for gate-public-review.sh to
# match against. Run with LC_ALL=C so substr is byte-indexed and fast.
#
# - Backslash-newline continuations are joined; backslash escapes are resolved.
# - A quoted word with no whitespace is unwrapped: "pr", 'pr', $'pr', $"pr" all
#   read as pr. $'...' escapes (\x67, \147, \u0067, \n) are decoded first.
# - Any other quoted string is dropped, so a gh command inside a quoted literal
#   is not read as one. A quoted word over 1024 bytes is dropped, not buffered.
# - Quoted text that bash runs as code is kept: the argument after -c or eval,
#   and a double-quoted string from its first $( or backtick on.
#
# With -v perline=1, quote state resets at each line end and an unclosed quote
# keeps the rest of its line. That reading does not track heredoc bodies or
# comments across lines, so the gate checks both readings and blocks on either.

function hexval(h, k, v) {
  v = 0
  h = tolower(h)
  for (k = 1; k <= length(h); k++) v = v * 16 + index("0123456789abcdef", substr(h, k, 1)) - 1
  return v
}

function octval(o, k, v) {
  v = 0
  for (k = 1; k <= length(o); k++) v = v * 8 + substr(o, k, 1)
  return v
}

function chr(v) {
  if (v <= 0 || v > 127) return "?"
  return sprintf("%c", v)
}

# Emits plain text, keeping the last few bytes to spot a preceding -c or eval.
function out(s) {
  printf "%s", s
  tail = substr(tail s, length(tail s) - 7)
}

function put(c) {
  if (code) {
    printf "%s", c
    return
  }
  if (ws) return
  if (c ~ /[[:space:]]/) {
    ws = 1
    return
  }
  seg = seg c
  if (length(seg) > 1024) ws = 1
}

function open_quote(kind) {
  q = kind
  qpos = i
  seg = ""
  ws = 0
  code = (tail ~ /(^|[[:space:];&|(])(-c|eval)[[:space:]]+$/)
  if (code) printf "\n"
}

function close_quote() {
  if (code) printf "\n"
  else if (!ws) out(seg)
  q = 0
  code = 0
  seg = ""
  ws = 0
}

# Reads the escape at position i inside $'...', leaving i on its last byte.
function ansi_escape(n, e, j, digits) {
  i++
  e = ch[i]
  if (e == "x" || e == "u" || e == "U") {
    digits = ""
    j = i + 1
    while (j <= n && length(digits) < (e == "x" ? 2 : e == "u" ? 4 : 8) && ch[j] ~ /[0-9A-Fa-f]/) {
      digits = digits ch[j]
      j++
    }
    i = j - 1
    return digits == "" ? "?" : chr(hexval(digits))
  }
  if (e ~ /[0-7]/) {
    digits = e
    while (i < n && length(digits) < 3 && ch[i + 1] ~ /[0-7]/) {
      i++
      digits = digits ch[i]
    }
    return chr(octval(digits))
  }
  if (e ~ /[ntrvf]/) return " "
  if (e == "c") {
    i++
    return "?"
  }
  if (e ~ /[abeE]/) return "?"
  return e
}

# Splitting the line into bytes once keeps the scan linear; substr on a long
# line is not constant-time in every awk.
function scan(line, n, c) {
  n = split(line, ch, "")
  cont = 0
  for (i = 1; i <= n; i++) {
    c = ch[i]
    if (q == 1) {
      if (c == "\047") close_quote()
      else put(c)
    } else if (q == 3) {
      if (c == "\047") close_quote()
      else if (c == "\\" && i < n) put(ansi_escape(n))
      else put(c)
    } else if (q == 2) {
      if (c == "\"") close_quote()
      else if (c == "\\" && i == n) cont = 1
      else if (c == "\\") {
        i++
        put(ch[i])
      } else if (c == "`" || (c == "$" && ch[i + 1] == "(")) {
        if (!code) printf "\n"
        code = 1
        printf "%s", c
      } else put(c)
    } else if (c == "\\" && i == n) cont = 1
    else if (c == "\\") {
      i++
      out(ch[i])
    } else if (c == "$" && ch[i + 1] == "\047") {
      i++
      open_quote(3)
    } else if (c == "$" && ch[i + 1] == "\"") {
      i++
      open_quote(2)
    } else if (c == "\047") open_quote(1)
    else if (c == "\"") open_quote(2)
    else out(c)
  }
}

{
  scan($0)
  if (cont) next
  if (q && perline) {
    printf "%s", substr($0, qpos)
    q = 0
    code = 0
    seg = ""
    ws = 0
  } else if (q) {
    put("\n")
    next
  }
  out("\n")
}
