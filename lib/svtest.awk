# lib/svtest.awk — semver checks for the shell (with lib/semver.awk):
#   awk -f semver.awk -f svtest.awk -v op=ok -v v=1.2.3 -v c='^1.0'   exit 0 when v satisfies c
#   op=cvalid -v c=…  ·  op=valid -v v=…
BEGIN {
    if (op == "ok") exit !sv_ok(v, c)
    if (op == "cvalid") exit !sv_cvalid(c)
    if (op == "valid") exit !sv_valid(v)
    print "svtest.awk: unknown op " op > "/dev/stderr"; exit 2
}
