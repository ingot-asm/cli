# lib/toml.awk — the TOML subset ingot.toml and ingot.lock use, flattened to
# one row per value (tab separated):
#
#   <table> \t <key> \t <kind> \t <value>
#
#   table   the [header], dotted parts unquoted and joined with "." ("" at the top)
#   key     the key, unquoted (dotted keys joined with ".")
#   kind    "=" a scalar · "#" an array's length (then one "[]" row per element)
#           · ".<field>" a field of an inline table { field = "…" }
#   value   strings unescaped; integers and booleans as written
#
# Supported: comments, basic "…" and literal '…' strings (\" \\ \n \t \r \/
# \uXXXX for ASCII), integers, true/false, arrays of scalars (several lines
# allowed, trailing comma allowed), inline tables of scalars, [table] and
# [a."b c"] headers. Anything else — multi-line strings, [[arrays of tables]],
# dates, floats, nested arrays — stops with "file:line: …" and exit 2, as do
# duplicate keys and tables.
#
#   awk -f lib/toml.awk ingot.toml

function die(msg) { printf "%s:%d: %s\n", FILENAME, startline, msg > "/dev/stderr"; failed = 1; exit 2 }

# --- a tiny scanner over `buf` (the current logical line), position `pos` ---
function ws() { while (pos <= length(buf) && substr(buf, pos, 1) ~ /[ \t]/) pos++ }
function peek() { return substr(buf, pos, 1) }
function at_end() { ws(); return pos > length(buf) || peek() == "#" }

function hexval(h,    i, c, v) {
    v = 0
    for (i = 1; i <= length(h); i++) {
        c = index("0123456789abcdef", tolower(substr(h, i, 1))) - 1
        if (c < 0) die("bad \\u escape")
        v = v * 16 + c
    }
    return v
}

# a quoted string starting at pos (on the quote); returns the value
function str(    q, out, c, e, h) {
    q = peek(); pos++
    if (substr(buf, pos, 2) == q q) die("multi-line strings are not supported")
    out = ""
    while (1) {
        if (pos > length(buf)) die("unterminated string")
        c = substr(buf, pos, 1)
        if (c == q) { pos++; return out }
        if (c == "\\" && q == "\"") {
            e = substr(buf, pos + 1, 1); pos += 2
            if (e == "\"" || e == "\\" || e == "/") out = out e
            else if (e == "n") out = out "\n"
            else if (e == "t") out = out "\t"
            else if (e == "r") out = out "\r"
            else if (e == "u") {
                h = hexval(substr(buf, pos, 4)); pos += 4
                if (h < 32 || h > 126) die("\\u escapes outside printable ASCII are not supported")
                out = out sprintf("%c", h)
            } else die("unknown escape \\" e)
            continue
        }
        out = out c; pos++
    }
}

# a bare or quoted key part
function keypart(    s) {
    ws()
    if (peek() == "\"" || peek() == "'") return str()
    s = substr(buf, pos)
    if (!match(s, /^[A-Za-z0-9_-]+/)) die("expected a key")
    pos += RLENGTH
    return substr(s, 1, RLENGTH)
}
# a dotted key: a.b."c"
function key(    k) {
    k = keypart()
    while (1) { ws(); if (peek() != ".") break; pos++; k = k "." keypart() }
    return k
}

# a scalar value: string, integer, boolean. Sets vkind ("s"/"i"/"b")
function scalar(    s) {
    ws()
    if (peek() == "\"" || peek() == "'") { vkind = "s"; return str() }
    s = substr(buf, pos)
    if (match(s, /^(true|false)/)) { pos += RLENGTH; vkind = "b"; return substr(s, 1, RLENGTH) }
    if (match(s, /^[+-]?[0-9]+/)) {
        if (substr(s, RLENGTH + 1, 1) ~ /[0-9.eE:_-]/) die("only plain integers are supported (no floats, dates or digit separators)")
        pos += RLENGTH; vkind = "i"; return substr(s, 1, RLENGTH)
    }
    die("expected a value (a string, an integer, true/false, [an array] or { an inline table })")
}

function emit(t, k, kind, v) {
    if (v ~ /\t/ || v ~ /\n/) die("tabs and newlines in values are not supported")
    print t "\t" k "\t" kind "\t" v
}

# a physical line without its comment (a # outside strings)
function nocomment(s,    i, c, q) {
    q = ""
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (q != "") { if (c == "\\" && q == "\"") i++; else if (c == q) q = ""; continue }
        if (c == "\"" || c == "'") q = c
        else if (c == "#") return substr(s, 1, i - 1)
    }
    return s
}
# brackets still open in `s` (comments already removed; outside strings)
function depth(s,    i, c, d, q) {
    d = 0; q = ""
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (q != "") { if (c == "\\" && q == "\"") i++; else if (c == q) q = ""; continue }
        if (c == "\"" || c == "'") q = c
        else if (c == "[" || c == "{") d++
        else if (c == "]" || c == "}") d--
    }
    return d
}

BEGIN { table = ""; pending = "" }

{
    sub(/\r$/, "")
    line = nocomment($0)
    if (pending != "") { buf = pending " " line } else { buf = line; startline = FNR }
    # an array may continue over several lines: join until the brackets close
    if (buf !~ /^[ \t]*\[/ && depth(buf) > 0) { pending = buf; next }
    pending = ""
    pos = 1
    if (at_end()) next

    if (peek() == "[") {
        if (substr(buf, pos, 2) == "[[") die("arrays of tables ([[…]]) are not supported")
        pos++
        t = key(); ws()
        if (peek() != "]") die("expected ] after the table name")
        pos++
        if (!at_end()) die("unexpected text after the table header")
        if (t in tables) die("table [" t "] defined twice")
        tables[t] = 1; table = t
        next
    }

    k = key(); ws()
    if (peek() != "=") die("expected = after the key " k)
    pos++; ws()
    if ((table SUBSEP k) in seen) die("key " k " defined twice in [" table "]")
    seen[table, k] = 1

    if (peek() == "[") {
        pos++; n = 0; out = ""
        while (1) {
            ws()
            if (peek() == "]") { pos++; break }
            if (peek() == "[" || peek() == "{") die("arrays may only hold strings, integers and booleans")
            v = scalar(); n++; out = out table "\t" k "\t[]\t" v "\n"
            if (v ~ /\t/) die("tabs in values are not supported")
            ws()
            if (peek() == ",") { pos++; continue }
            if (peek() == "]") { pos++; break }
            die("expected , or ] in the array " k)
        }
        emit(table, k, "#", n); printf "%s", out
    } else if (peek() == "{") {
        pos++; ws()
        if (peek() == "}") { pos++ }
        else while (1) {
            f = key(); ws()
            if (peek() != "=") die("expected = after " f " in the inline table " k)
            pos++; ws()
            if (peek() == "[" || peek() == "{") die("inline tables may only hold strings, integers and booleans")
            if ((table SUBSEP k SUBSEP f) in seen) die("field " f " defined twice in " k)
            seen[table, k, f] = 1
            emit(table, k, "." f, scalar()); ws()
            if (peek() == ",") { pos++; continue }
            if (peek() == "}") { pos++; break }
            die("expected , or } in the inline table " k)
        }
    } else {
        emit(table, k, "=", scalar())
    }
    if (!at_end()) die("unexpected text after the value of " k)
}

END {
    if (failed) exit 2
    if (pending != "") { startline = startline; die("unclosed [ or { (an array or inline table that never ends)") }
}
