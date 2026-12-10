# lib/outdated.awk — for `ingot outdated` (with lib/semver.awk). Input: versions,
# one per line; -v cons=<constraints separated by \001>. Prints
# "<newest satisfying every constraint> <newest stable>".
BEGIN { n = split(cons, c, "\001") }
{
    if (!sv_valid($1)) next
    if ($1 !~ /-/ && (latest == "" || sv_cmp($1, latest) > 0)) latest = $1
    ok = 1
    for (i = 1; i <= n; i++) if (c[i] != "" && !sv_ok($1, c[i])) ok = 0
    if (ok && (compat == "" || sv_cmp($1, compat) > 0)) compat = $1
}
END { print (compat == "" ? "-" : compat), (latest == "" ? "-" : latest) }
