# Rewrites a shell command the way bash reads it, for gate-public-review.sh to
# match against. Run with LC_ALL=C so bytes are characters.
#
# - Backslash-newline continuations are joined; backslash escapes are resolved.
# - A quoted word with no whitespace is unwrapped: "pr", 'pr', $'pr', $"pr" all
#   read as pr. $'...' escapes (\x67, \147, \u0067, \n) are decoded first.
# - Any other quoted string is dropped, so a gh command inside a quoted literal
#   is not read as one. A quoted word over 1024 bytes is dropped, not buffered.
# - Quoted text that bash runs as code is kept: the argument of a shell's -c or
#   of eval, and $(...) or `...` inside double quotes.
# - Comments are dropped. A heredoc body is dropped when its delimiter is quoted
#   and kept as plain text when it is not, since bash expands it.
#
# The default reading tracks all of that across lines and exits 3 if the input
# ends inside a quote or substitution, which bash would not run as read here.
# With -v perline=1 the reading is deliberately simpler: quote state resets at
# each line end, an unclosed quote keeps the rest of its line, and comments and
# heredocs are not recognised. The gate checks both readings, so a case one gets
# wrong is still seen by the other.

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

# Emits plain text, keeping the last bytes to spot a preceding `bash -c`/`eval`.
function out(s) {
  printf "%s", s
  tail = substr(tail s, length(tail s) - 47)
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
  code = (tail ~ /(^|[[:space:];&|(\/])(eval|((ba|z|da|k)?sh|script)([[:space:]]+-[[:alnum:]-]+)*[[:space:]]+-[[:alpha:]]*c([[:space:]]+--)?)[[:space:]]+$/)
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

# Enters $( or ` inside double quotes: its body is code, read unquoted.
function push_subst(kind) {
  sp++
  skind[sp] = kind
  sdepth[sp] = 0
  scode[sp] = code
  code = 0
  q = 0
  ws = 1
  out("\n")
}

function pop_subst() {
  code = scode[sp]
  sp--
  q = 2
  ws = 1
  out("\n")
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

# Records the heredoc whose << starts at i, leaving i on the delimiter's end.
function read_heredoc(n, j, quote, word) {
  j = i + 2
  hd_n++
  hd_strip[hd_n] = 0
  if (ch[j] == "-") {
    hd_strip[hd_n] = 1
    j++
  }
  while (j <= n && ch[j] ~ /[ \t]/) j++
  quote = 0
  word = ""
  while (j <= n && ch[j] !~ /[[:space:];&|<>()]/) {
    if (ch[j] == "\"" || ch[j] == "\047" || ch[j] == "\\") quote = 1
    else word = word ch[j]
    j++
  }
  hd_delim[hd_n] = word
  hd_quoted[hd_n] = quote
  i = j - 1
  out(" ")
}

# Consumes one heredoc body line; returns 1 if the line was part of a body.
function heredoc_line(line, body) {
  if (hd_cur == 0 || hd_cur > hd_n) return 0
  body = line
  if (hd_strip[hd_cur]) sub(/^\t+/, "", body)
  if (body == hd_delim[hd_cur]) {
    hd_cur++
    if (hd_cur > hd_n) {
      hd_cur = 0
      hd_n = 0
    }
    out("\n")
    return 1
  }
  if (!hd_quoted[hd_cur]) out(line "\n")
  return 1
}

function word_start(c) {
  return c == "" || c ~ /[[:space:];&|(]/
}

function scan_unquoted(n, c) {
  if (sp > 0 && c == "(" && skind[sp] == "p") {
    sdepth[sp]++
    out(c)
  } else if (sp > 0 && c == ")" && skind[sp] == "p" && sdepth[sp] == 0) pop_subst()
  else if (sp > 0 && c == ")" && skind[sp] == "p") {
    sdepth[sp]--
    out(c)
  } else if (sp > 0 && c == "`" && skind[sp] == "b") pop_subst()
  else if (c == "\\" && i == n) cont = 1
  else if (c == "\\") {
    i++
    out(ch[i])
  } else if (!perline && c == "#" && word_start(prev)) i = n
  else if (!perline && c == "<" && ch[i + 1] == "<" && ch[i + 2] != "<") read_heredoc(n)
  else if (c == "$" && ch[i + 1] == "\047") {
    i++
    open_quote(3)
  } else if (c == "$" && ch[i + 1] == "\"") {
    i++
    open_quote(2)
  } else if (c == "\047") open_quote(1)
  else if (c == "\"") open_quote(2)
  else out(c)
}

function scan(line, n, c) {
  n = split(line, ch, "")
  cont = 0
  prev = ""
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
      } else if (!perline && !code && c == "$" && ch[i + 1] == "(") {
        i++
        push_subst("p")
      } else if (!perline && !code && c == "`") push_subst("b")
      else if (perline && (c == "`" || (c == "$" && ch[i + 1] == "("))) {
        if (!code) printf "\n"
        code = 1
        printf "%s", c
      } else put(c)
    } else scan_unquoted(n, c)
    prev = c
  }
}

{
  if (!perline && heredoc_line($0)) next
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
  if (hd_n > 0 && hd_cur == 0) hd_cur = 1
}

END {
  if (!perline && (q || sp)) exit 3
}
