# lib/pick.awk — which tagged versions of a package to read the manifest of
# (with lib/semver.awk). Input: "C \t constraint" and "T \t version \t tag \t commit"
# rows; -v pv=<preferred version>. Prints the versions that satisfy at least
# one constraint, and pv when it exists.
BEGIN { FS = "\t" }
$1 == "C" { nc++; c[nc] = $2; next }
$1 == "T" { nt++; v[nt] = $2; next }
END {
    for (i = 1; i <= nt; i++) {
        if (v[i] == pv) { print v[i]; continue }
        for (j = 1; j <= nc; j++) if (sv_ok(v[i], c[j])) { print v[i]; break }
    }
}
