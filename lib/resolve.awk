# lib/resolve.awk — choose one version of every package an application needs
# (needs lib/semver.awk). Input: tab-separated facts, any order:
#
#   G <target>                          a target the application builds for
#   R <pkg> <constraint> <origin>       a root requirement ("root", "root (dev)")
#   V <pkg> <version>                   a version that exists (a vX.Y.Z tag, or a path's manifest)
#   D <pkg> <version> <dep> <constraint>  that version's [require]
#   A <pkg> <version> <abi>             its abi
#   T <pkg> <version> <target>          a target it supports
#   P <pkg> <version> <virtual>         a virtual package it provides
#   K <pkg> <version>                   try this version first (ingot.lock)
#   X <virtual>                         a name known to be virtual (ingot/platform)
#   O <virtual> <target>                the root package itself provides it for that target
#
# Output: "S <pkg> <version>" per chosen package, in the order chosen; or
# "E <message>" lines and exit 1. Rules (PACKAGES.md): every constraint holds;
# one abi across the graph; a package that provides nothing supports every
# application target; every virtual package required is provided, for every
# target, by a chosen package that supports that target. Search: depth first,
# highest version first (the locked one before that), backtracking on conflict.

BEGIN { FS = "\t"; nroot = 0; steps = 0; LIMIT = 200000 }

$1 == "G" { ntg++; tg[ntg] = $2; next }
$1 == "R" { nroot++; rp[nroot] = $2; rc[nroot] = $3; ro[nroot] = $4; next }
$1 == "V" { if (!(($2, $3) in hasv)) { hasv[$2, $3] = 1; nv[$2]++; vv[$2, nv[$2]] = $3 }; known[$2] = 1; next }
$1 == "D" { nd[$2, $3]++; dn[$2, $3, nd[$2, $3]] = $4; dc[$2, $3, nd[$2, $3]] = $5; next }
$1 == "A" { abi[$2, $3] = $4; next }
$1 == "T" { sup[$2, $3, $4] = 1; next }
$1 == "P" { prov[$2, $3, $4] = 1; nprov[$2, $3]++; provname[$2, $3, nprov[$2, $3]] = $4; isvirt[$4] = 1; next }
$1 == "K" { pref[$2] = $3; next }
$1 == "X" { isvirt[$2] = 1; next }
$1 == "O" { rootprov[$2, $3] = 1; isvirt[$2] = 1; next }

function virtual(p) { return (p in isvirt) && !(p in known) }

# versions of p, best first: the preferred one, then highest to lowest
function candidates(p,    i, j, n, t, a, out) {
    n = nv[p]
    for (i = 1; i <= n; i++) a[i] = vv[p, i]
    for (i = 2; i <= n; i++) { t = a[i]; j = i - 1; while (j >= 1 && sv_cmp(a[j], t) < 0) { a[j + 1] = a[j]; j-- } a[j + 1] = t }
    out = ""
    if ((p in pref) && ((p, pref[p]) in hasv)) out = pref[p]
    for (i = 1; i <= n; i++) if (a[i] != pref[p] || !(p in pref)) out = out (out == "" ? "" : " ") a[i]
    return out
}

# the constraints on p from the root and the chosen packages: "constraint\001origin" lines in cons[]
function constraints(p,    i, j, q, n) {
    n = 0
    for (i = 1; i <= nroot; i++) if (rp[i] == p) { n++; cons[n] = rc[i]; corg[n] = ro[i] }
    for (i = 1; i <= nch; i++) {
        q = order[i]
        for (j = 1; j <= nd[q, chosen[q]]; j++) if (dn[q, chosen[q], j] == p) { n++; cons[n] = dc[q, chosen[q], j]; corg[n] = q " " chosen[q] }
    }
    return n
}

function graph_abi(    i) {
    for (i = 1; i <= nch; i++) if ((order[i], chosen[order[i]]) in abi) { abiwho = order[i] " " chosen[order[i]]; return abi[order[i], chosen[order[i]]] }
    return ""
}

# "" when p@v fits the chosen packages, else why not
function fits(p, v,    n, i, j, d, g, t) {
    n = constraints(p)
    for (i = 1; i <= n; i++) if (!sv_ok(v, cons[i])) return "needs " cons[i] " (" corg[i] ")"
    for (j = 1; j <= nd[p, v]; j++) {
        d = dn[p, v, j]
        if ((d in chosen) && !sv_ok(chosen[d], dc[p, v, j])) return "requires " d " " dc[p, v, j] ", but " d " " chosen[d] " is chosen"
    }
    g = graph_abi()
    if (g != "" && ((p, v) in abi) && abi[p, v] != g) return "is built for abi " abi[p, v] ", the others for abi " g " (" abiwho ")"
    if (nprov[p, v] == 0)
        for (t = 1; t <= ntg; t++) if (!((p, v, tg[t]) in sup)) return "does not support the target " tg[t]
    return ""
}

# the next package to decide: required (by the root, then by the chosen, in order) and not chosen
function next_open(    i, j, q, d) {
    for (i = 1; i <= nroot; i++) { d = rp[i]; if (!(d in chosen) && !virtual(d)) return d }
    for (i = 1; i <= nch; i++) {
        q = order[i]
        for (j = 1; j <= nd[q, chosen[q]]; j++) { d = dn[q, chosen[q], j]; if (!(d in chosen) && !virtual(d)) return d }
    }
    return ""
}

# every virtual package required, provided for every target
function virtuals_ok(    i, j, q, d, t, k, found, need) {
    for (i = 1; i <= nroot; i++) if (virtual(rp[i])) need[rp[i]] = "the root"
    for (i = 1; i <= nch; i++) {
        q = order[i]
        for (j = 1; j <= nd[q, chosen[q]]; j++) { d = dn[q, chosen[q], j]; if (virtual(d) && !(d in need)) need[d] = q }
    }
    for (d in need)
        for (t = 1; t <= ntg; t++) {
            found = ((d, tg[t]) in rootprov)
            for (k = 1; k <= nch; k++) { q = order[k]; if (((q, chosen[q], d) in prov) && ((q, chosen[q], tg[t]) in sup)) found = 1 }
            if (!found) { vfail = "nothing provides " d " (required by " need[d] ") for the target " tg[t] " — require a package that provides it" (d == "ingot/platform" ? hint(tg[t]) : ""); return 0 }
        }
    return 1
}
function hint(t,    os) { os = t; sub(/-.*/, "", os); return ", e.g. ingot/platform-" os }

function solve(depth,    p, list, n, i, v, why, tried, k) {
    if (++steps > LIMIT) { fail_msg = "gave up after " LIMIT " steps: the constraints are too tangled"; return 0 }
    p = next_open()
    if (p == "") { if (virtuals_ok()) return 1; if (depth >= faildepth) { faildepth = depth; fail_msg = vfail } return 0 }
    if (!(p in known)) {
        if (depth >= faildepth) { faildepth = depth; fail_msg = "the package " p " was not found (required by " requirer(p) ")" }
        return 0
    }
    n = split(candidates(p), list, " ")
    tried = ""
    for (i = 1; i <= n; i++) {
        v = list[i]
        why = fits(p, v)
        if (why != "") { tried = tried "\n    " v " " why; continue }
        chosen[p] = v; nch++; order[nch] = p
        if (solve(depth + 1)) return 1
        delete chosen[p]; nch--
        tried = tried "\n    " v " fits, but the packages after it do not"
    }
    if (depth >= faildepth) {
        faildepth = depth
        fail_msg = "no version of " p " fits" (n ? ":" tried : " (it has no vX.Y.Z tags)")
        k = constraints(p)
        for (i = 1; i <= k; i++) fail_msg = fail_msg "\n  " p " " cons[i] " is required by " corg[i]
    }
    return 0
}

function requirer(p,    i, j, q) {
    for (i = 1; i <= nroot; i++) if (rp[i] == p) return ro[i]
    for (i = 1; i <= nch; i++) { q = order[i]; for (j = 1; j <= nd[q, chosen[q]]; j++) if (dn[q, chosen[q], j] == p) return q " " chosen[q] }
    return "?"
}

END {
    for (i = 1; i <= nroot; i++) if (!sv_cvalid(rc[i])) { print "E bad version constraint \"" rc[i] "\" for " rp[i] " (" ro[i] ")"; exit 1 }
    for (k in dc) { split(k, kk, SUBSEP); if (!sv_cvalid(dc[k])) { print "E bad version constraint \"" dc[k] "\" for " dn[k] " in " kk[1] " " kk[2] "'s ingot.toml"; exit 1 } }
    faildepth = -1
    if (!solve(0)) {
        n = split(fail_msg, lines, "\n")
        for (i = 1; i <= n; i++) print "E " lines[i]
        exit 1
    }
    for (i = 1; i <= nch; i++) print "S\t" order[i] "\t" chosen[order[i]]
}
