# lib/latest.awk — the newest version among the input lines (with lib/semver.awk):
# the newest stable one, or the newest pre-release when there is no stable one.
{ if (!sv_valid($1)) next
  if ($1 ~ /-/) { if (pre == "" || sv_cmp($1, pre) > 0) pre = $1 }
  else if (best == "" || sv_cmp($1, best) > 0) best = $1 }
END { print (best != "" ? best : pre) }
