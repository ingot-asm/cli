# lib/semver.awk — semantic versions (semver.org 2.0) and constraints, as
# functions for other awk programs (awk -f lib/semver.awk -f prog.awk).
#
#   sv_valid(v)            1 when v is X.Y.Z[-pre][+build] (a leading v is allowed)
#   sv_cmp(a, b)           -1 / 0 / 1 by semver precedence (build metadata ignored)
#   sv_ok(v, constraint)   1 when v satisfies the constraint
#   sv_cvalid(constraint)  1 when the constraint parses
#
# Constraints: comparators joined by spaces or commas (all must hold), groups
# joined by || (any group). A comparator is
#   *  ·  X.Y.Z (exact)  ·  =X.Y.Z  ·  >  >=  <  <=  X[.Y[.Z]]
#   ^X[.Y[.Z]]   compatible: >=X.Y.Z, below the next major — or, for 0.x, the
#                next minor (^0.1 = >=0.1.0 <0.2.0; ^0.0.3 = >=0.0.3 <0.0.4)
#   ~X[.Y[.Z]]   >=X.Y.Z below the next minor (~1 = below the next major)
#   X.*  X.Y.*  (x and X work too) — any version with that prefix
# A pre-release (1.2.0-rc.1) satisfies a group only when one of the group's
# comparators names the same X.Y.Z with a pre-release (npm's rule), so
# ^1.0 never picks 2.0.0-rc.1.

function sv_split(v, a,    core, n, p) {
    sub(/^[vV]/, "", v)
    sub(/\+.*$/, "", v)
    a["pre"] = ""
    p = index(v, "-")
    if (p) { a["pre"] = substr(v, p + 1); v = substr(v, 1, p - 1) }
    n = split(v, core, ".")
    a[1] = core[1]; a[2] = core[2]; a[3] = core[3]; a["n"] = n
    return n
}

function sv_valid(v) {
    sub(/^[vV]/, "", v)
    return v ~ /^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$/
}

function sv_cmpid(x, y,    xn, yn) {
    xn = (x ~ /^[0-9]+$/); yn = (y ~ /^[0-9]+$/)
    if (xn && yn) return (x + 0 < y + 0) ? -1 : (x + 0 > y + 0)
    if (xn) return -1
    if (yn) return 1
    return (x < y) ? -1 : (x > y)
}

function sv_cmp(a, b,    x, y, i, xp, yp, nx, ny, r) {
    sv_split(a, x); sv_split(b, y)
    for (i = 1; i <= 3; i++) {
        if (x[i] + 0 < y[i] + 0) return -1
        if (x[i] + 0 > y[i] + 0) return 1
    }
    if (x["pre"] == y["pre"]) return 0
    if (x["pre"] == "") return 1
    if (y["pre"] == "") return -1
    nx = split(x["pre"], xp, "."); ny = split(y["pre"], yp, ".")
    for (i = 1; i <= nx && i <= ny; i++) { r = sv_cmpid(xp[i], yp[i]); if (r != 0) return r }
    return (nx < ny) ? -1 : (nx > ny)
}

# one comparator -> "op version" pairs in sv_lo/sv_hi (global out-params)
function sv_comp(c,    op, a, n, maj, min, pat, wild, pre) {
    sv_lo = ""; sv_hi = ""; sv_cpre = ""
    if (c == "*" || c == "x" || c == "X") { sv_lo = ">=0.0.0-0"; return 1 }
    if (match(c, /^(>=|<=|>|<|=|\^|~)/)) { op = substr(c, 1, RLENGTH); c = substr(c, RLENGTH + 1) }
    else op = ""
    if (c !~ /^[vV]?[0-9]+(\.([0-9]+|[xX*]))?(\.([0-9]+|[xX*]))?(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$/) return 0
    n = sv_split(c, a)
    wild = 0
    if (a[2] ~ /^[xX*]$/) { n = 1; wild = 1 } else if (a[3] ~ /^[xX*]$/) { n = 2; wild = 1 }
    if (wild && op != "" && op != "=") return 0
    maj = a[1] + 0; min = (n >= 2) ? a[2] + 0 : 0; pat = (n >= 3) ? a[3] + 0 : 0
    if (a["pre"] != "" && n < 3) return 0
    pre = (a["pre"] != "") ? "-" a["pre"] : ""
    if (pre != "") sv_cpre = maj "." min "." pat
    if (op == "^") {
        sv_lo = ">=" maj "." min "." pat pre
        if (maj > 0 || n == 1) sv_hi = "<" (maj + 1) ".0.0-0"
        else if (min > 0 || n == 2) sv_hi = "<0." (min + 1) ".0-0"
        else sv_hi = "<0.0." (pat + 1) "-0"
        return 1
    }
    if (op == "~") {
        sv_lo = ">=" maj "." min "." pat pre
        sv_hi = (n == 1) ? "<" (maj + 1) ".0.0-0" : "<" maj "." (min + 1) ".0-0"
        return 1
    }
    if (op == "" || op == "=") {
        if (n == 3) { sv_lo = "=" maj "." min "." pat pre; return 1 }
        sv_lo = ">=" maj "." min ".0-0"
        sv_hi = (n == 1) ? "<" (maj + 1) ".0.0-0" : "<" maj "." (min + 1) ".0-0"
        return 1
    }
    # > >= < <= with a partial version: fill with zeros (>=1.2 = >=1.2.0; <2 = <2.0.0-0)
    if (op == "<" && n < 3) { sv_lo = "<" maj "." min "." pat "-0"; return 1 }
    if (op == ">" && n < 3) { sv_lo = (n == 1) ? ">=" (maj + 1) ".0.0" : ">=" maj "." (min + 1) ".0"; return 1 }
    if (op == "<=" && n < 3) { sv_lo = (n == 1) ? "<" (maj + 1) ".0.0-0" : "<" maj "." (min + 1) ".0-0"; return 1 }
    sv_lo = op maj "." min "." pat pre
    return 1
}

function sv_test(v, t,    op, w, r) {
    match(t, /^(>=|<=|>|<|=)/); op = substr(t, 1, RLENGTH); w = substr(t, RLENGTH + 1)
    r = sv_cmp(v, w)
    if (op == "=") return r == 0
    if (op == ">=") return r >= 0
    if (op == ">") return r > 0
    if (op == "<") return r < 0
    return r <= 0
}

# a group with commas as spaces and no space between an operator and its version
function sv_norm(g,    out, i, c, skip) {
    out = ""; skip = 0
    for (i = 1; i <= length(g); i++) {
        c = substr(g, i, 1)
        if (c == ",") c = " "
        if (c ~ /[ \t]/) { if (skip) continue; out = out " "; continue }
        skip = (c ~ /[<>=^~]/)
        out = out c
    }
    return sv_trim(out)
}

# 1 when v satisfies one group (comparators separated by spaces or commas)
function sv_group(v, g,    parts, n, i, x, prever, allow) {
    n = split(sv_norm(g), parts, /[ ]+/)
    sv_split(v, x); prever = (x["pre"] != "")
    allow = !prever
    for (i = 1; i <= n; i++) {
        if (parts[i] == "") continue
        if (!sv_comp(parts[i])) return -1
        if (sv_lo != "" && !sv_test(v, sv_lo)) return 0
        if (sv_hi != "" && !sv_test(v, sv_hi)) return 0
        if (prever && sv_cpre == (x[1] + 0) "." (x[2] + 0) "." (x[3] + 0)) allow = 1
    }
    return allow
}

function sv_ok(v, c,    groups, n, i, r) {
    if (!sv_valid(v)) return 0
    n = split(c, groups, /\|\|/)
    for (i = 1; i <= n; i++) {
        r = sv_group(v, sv_trim(groups[i]))
        if (r == 1) return 1
    }
    return 0
}

function sv_trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }

function sv_cvalid(c,    groups, n, i, parts, m, j, g) {
    if (sv_trim(c) == "") return 0
    n = split(c, groups, /\|\|/)
    for (i = 1; i <= n; i++) {
        g = sv_norm(groups[i])
        if (g == "") return 0
        m = split(g, parts, /[ ]+/)
        for (j = 1; j <= m; j++) if (parts[j] != "" && !sv_comp(parts[j])) return 0
    }
    return 1
}
