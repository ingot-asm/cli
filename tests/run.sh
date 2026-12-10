#!/bin/sh
# tests/run.sh — the client's tests. Offline: every package is a throwaway git
# repository with tags under a temp directory, reached through
# INGOT_REPO_TEMPLATE=file://…; nothing touches the network or ~/.cache.
#
#   tests/run.sh                  run with /bin/sh
#   SHELL_UNDER_TEST=dash tests/run.sh
#   AWK=mawk tests/run.sh         another awk
set -u
cd "$(dirname "$0")/.."
CLI=$(pwd -P)
SH=${SHELL_UNDER_TEST:-sh}
export AWK=${AWK:-awk}
W=$(mktemp -d "${TMPDIR:-/tmp}/ingot-tests.XXXXXX")
[ -n "${KEEP:-}" ] || trap 'rm -rf "$W"' EXIT
export INGOT_CACHE=$W/cache
export INGOT_REPO_TEMPLATE="file://$W/repos/{vendor}-{name}.git"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export GIT_CONFIG_GLOBAL=$W/gitconfig GIT_CONFIG_NOSYSTEM=1
printf '[init]\n\tdefaultBranch = main\n[uploadpack]\n\tallowFilter = true\n\tallowAnySHA1InWant = true\n' > "$W/gitconfig"
NO_COLOR=1; export NO_COLOR

pass=0 fail=0
ok()   { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
nok()  { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       /' | head -20; }
ingot() { $SH "$CLI/bin/ingot" "$@"; }
# expect <name> <expected exit 0|1> <grep pattern or ""> <command…>
expect() {
    name=$1 want=$2 pat=$3; shift 3
    out=$("$@" 2>&1); got=$?
    if [ "$want" = 0 ] && [ $got -ne 0 ]; then nok "$name (exit $got)" "$out"; return; fi
    if [ "$want" != 0 ] && [ $got -eq 0 ]; then nok "$name (expected a failure)" "$out"; return; fi
    if [ -n "$pat" ] && ! printf '%s\n' "$out" | grep -Eq "$pat"; then nok "$name (no /$pat/)" "$out"; return; fi
    ok "$name"
}

# --- unit tests: semver, toml ---------------------------------------------------
semver_case() { $AWK -f lib/semver.awk -f lib/svtest.awk -v op=ok -v v="$1" -v c="$2"; }
s_ok=1
while read -r v c want; do
    [ -n "$v" ] || continue
    if semver_case "$v" "$c"; then r=1; else r=0; fi
    [ "$r" = "$want" ] || { s_ok=; nok "semver: $v satisfies '$c' should be $want"; }
done <<'EOF'
0.1.0 ^0.1 1
0.1.9 ^0.1 1
0.2.0 ^0.1 0
0.0.3 ^0.0.3 1
0.0.4 ^0.0.3 0
1.9.9 ^1.2 1
2.0.0 ^1.2 0
1.2.5 ~1.2.3 1
1.3.0 ~1.2.3 0
2.0.0-rc.1 ^1.0 0
2.0.0-rc.1 >=2.0.0-rc.1 1
2.0.0-rc.1 * 0
1.5.0 >=1.2,<2 1
2.0.0 >=1.2,<2 0
1.4.0 1.x 1
3.0.0 ^1||^3 1
1.2.0 =1.2.0 1
1.2.1 =1.2.0 0
EOF
[ -n "$s_ok" ] && ok "semver: constraints (^ ~ >= < = * x ||, 0.x caret, pre-releases)"
cat > "$W/sort.awk" <<'AWK'
{ v[NR] = $1 } END { for (i = 2; i <= NR; i++) { t = v[i]; j = i - 1; while (j >= 1 && sv_cmp(v[j], t) > 0) { v[j + 1] = v[j]; j-- } v[j + 1] = t } for (i = 1; i <= NR; i++) printf "%s ", v[i] }
AWK
order=$(printf '1.0.0\n1.0.0-rc.1\n1.0.0-alpha\n1.0.0-alpha.1\n1.0.0-beta.11\n1.0.0-beta.2\n0.9.0\n' | $AWK -f lib/semver.awk -f "$W/sort.awk")
[ "$order" = "0.9.0 1.0.0-alpha 1.0.0-alpha.1 1.0.0-beta.2 1.0.0-beta.11 1.0.0-rc.1 1.0.0 " ] && ok "semver: precedence" || nok "semver: precedence" "$order"

cat > "$W/t.toml" <<'EOF'
# comment
name = "a/b"   # trailing
abi = 1
flag = true
targets = [
  "linux-x86_64", # one
  "darwin-arm64",
]
[require]
"ingot/core" = "^0.1"
"ingot/hash" = { version = "^0.2" }
["quoted.table".x]
s = 'lit\eral'
e = "tab\there"
EOF
got=$($AWK -f lib/toml.awk "$W/t.toml" 2>"$W/t.err")
want=$(printf '\tname\t=\ta/b\n\tabi\t=\t1\n\tflag\t=\ttrue\n\ttargets\t#\t2\n\ttargets\t[]\tlinux-x86_64\n\ttargets\t[]\tdarwin-arm64\nrequire\tingot/core\t=\t^0.1\nrequire\tingot/hash\t.version\t^0.2\nquoted.table.x\ts\t=\tlit\\eral')
if [ "$(printf '%s\n' "$got" | head -9)" = "$want" ] && grep -q 'tabs and newlines' "$W/t.err"; then
    ok "toml: tables, quoted keys, arrays over lines, inline tables, comments, literal strings; tabs refused"
else nok "toml: parse" "$got"; fi
for bad in 'a = """x"""' '[[x]]' 'a = 1.5' 'a = 1
a = 2' 'a = [1, [2]]' 'a = "x" junk' 'a = ['; do
    if printf '%s\n' "$bad" | $AWK -f lib/toml.awk >/dev/null 2>&1; then nok "toml: should refuse: $bad"; fi
done
ok "toml: refuses multi-line strings, [[tables]], floats, duplicates, nested arrays, junk, unclosed"
n=0; for m in ../framework/*/ingot.toml; do [ -f "$m" ] || continue; $AWK -f lib/toml.awk "$m" >/dev/null || nok "toml: $m"; n=$((n + 1)); done
[ $n -gt 0 ] && ok "toml: every framework manifest parses ($n)"

printf 'src/A.s\nsrc/A.x86_64.s\nsrc/A.arm64.s\nsrc/Linux.arm64.s\ninclude/arch/x86_64/a.inc\ninclude/os/darwin/o.inc\ntests/t.sh\nREADME.md\nsrc/X.mips.s\n' \
    | $AWK -f lib/slices.awk > "$W/sl"
cmpf=$(printf 'src/A.s\tshared\nsrc/A.x86_64.s\tlinux-x86_64 darwin-x86_64 windows-x86_64 freebsd-x86_64\nsrc/A.arm64.s\tlinux-arm64 darwin-arm64 windows-arm64 freebsd-arm64\nsrc/Linux.arm64.s\tlinux-arm64\ninclude/arch/x86_64/a.inc\tlinux-x86_64 darwin-x86_64 windows-x86_64 freebsd-x86_64\ninclude/os/darwin/o.inc\tdarwin-arm64 darwin-x86_64\ntests/t.sh\tdev\nREADME.md\tshared\nsrc/X.mips.s\tshared')
[ "$(cat "$W/sl")" = "$cmpf" ] && ok "slices: CPU and OS markers" || nok "slices" "$(cat "$W/sl")"

# --- fixture packages -------------------------------------------------------------
# pkg <name> <version> <abi> <targets> [requires…] — commit a version and tag it
# (requires: "ingot/x=^0.1"; files: a shared one, one per CPU, a test)
mkpkg() {
    name=$1 ver=$2 abi=$3 targets=$4; shift 4
    repo=$W/repos/ingot-$name.git; src=$W/src/$name
    [ -d "$repo" ] || { git init -q --bare "$repo"; git init -q "$src"; git -C "$src" remote add origin "$repo"; }
    {
        echo "name = \"ingot/$name\""
        echo "version = \"$ver\""
        echo "license = \"MIT\""
        echo "abi = $abi"
        printf 'targets = ['; first=1; for t in $targets; do [ $first = 1 ] || printf ', '; printf '"%s"' "$t"; first=0; done; echo "]"
        [ -n "${PROVIDES:-}" ] && echo "provides = \"$PROVIDES\""
        echo "[require]"
        for r in "$@"; do echo "\"${r%%=*}\" = \"${r#*=}\""; done
        [ -n "${BRIDGE:-}" ] && printf '[bridges]\n%s = "%s"\n' "${BRIDGE%%=*}" "${BRIDGE#*=}"
        echo "[build]"
        echo 'sources = ["src"]'
        echo 'headers = ["include"]'
        [ -n "${TVARS:-}" ] && echo "tvars = \"include/$name/tvars.inc\""
    } > "$src/ingot.toml"
    mkdir -p "$src/src" "$src/include/$name" "$src/tests"
    echo "// $name $ver shared" > "$src/src/${name}_data.s"
    for t in $targets; do a=${t#*-}; echo "// $name $ver $a" > "$src/src/${name}_code.$a.s"; done
    echo "// $name $ver" > "$src/include/$name/$name.inc"
    [ -n "${TVARS:-}" ] && printf 'TVAR _%s_state, 8\n' "$name" > "$src/include/$name/tvars.inc"
    [ -n "${BRIDGE:-}" ] && { b=$(printf '%s' "${BRIDGE%%=*}" | $AWK '{ print toupper(substr($0,1,1)) substr($0,2) }'); mkdir -p "$src/src/Bridge/$b"; echo "// bridge" > "$src/src/Bridge/$b/glue.s"; }
    echo "test" > "$src/tests/run.sh"
    git -C "$src" add -A && git -C "$src" commit -qm "$name $ver" && git -C "$src" tag "v$ver" && git -C "$src" push -q origin HEAD:main "v$ver" 2>/dev/null
}
ALL="linux-x86_64 linux-arm64 darwin-arm64"
PROVIDES=ingot/platform mkpkg platform-linux 0.1.0 1 "linux-x86_64 linux-arm64"
PROVIDES=ingot/platform mkpkg platform-darwin 0.1.0 1 "darwin-arm64"
TVARS=1 mkpkg core 0.1.0 1 "$ALL" "ingot/platform=*"
TVARS=1 mkpkg core 0.1.1 1 "$ALL" "ingot/platform=*"
TVARS=1 mkpkg core 0.2.0 2 "$ALL" "ingot/platform=*"
mkpkg lang 0.1.0 1 "$ALL" "ingot/core=^0.1"
mkpkg view 0.1.0 1 "$ALL" "ingot/core=^0.1" "ingot/lang=^0.1"
BRIDGE="view=ingot/view ^0.1" mkpkg auth 0.1.0 1 "$ALL" "ingot/core=^0.1"
mkpkg armonly 0.1.0 1 "linux-arm64" "ingot/core=^0.1"
mkpkg newabi 0.1.0 2 "$ALL" "ingot/core=^0.2"
mkpkg framework 0.1.0 1 "$ALL" "ingot/core=^0.1" "ingot/lang=^0.1" "ingot/view=^0.1" "ingot/auth=^0.1" "ingot/platform-linux=^0.1" "ingot/platform-darwin=^0.1"

app() {  # app <dir> <targets> <require lines…>
    d=$W/$1; rm -rf "$d"; mkdir -p "$d"
    { printf 'targets = ['; first=1; for t in $2; do [ $first = 1 ] || printf ', '; printf '"%s"' "$t"; first=0; done; echo "]"
      shift 2; echo "[require]"; for r in "$@"; do echo "$r"; done; } > "$d/ingot.toml"
    echo "$d"
}

# --- install / lock --------------------------------------------------------------
A=$(app a1 "linux-x86_64 darwin-arm64" '"ingot/framework" = "^0.1"')
expect "install: resolves the graph" 0 "installed" ingot -d "$A" install
[ -f "$A/ingot.lock" ] && grep -q '^\["ingot/core"\]' "$A/ingot.lock" && grep -q 'version  = "0.1.1"' "$A/ingot.lock" \
    && ok "install: highest compatible core (0.1.1, not 0.2.0: abi and ^0.1)" || nok "install: lock" "$(cat "$A/ingot.lock" 2>/dev/null)"
[ -f "$A/vendor/ingot/core/src/core_code.x86_64.s" ] && [ -f "$A/vendor/ingot/core/src/core_code.arm64.s" ] && [ -f "$A/vendor/ingot/core/src/core_data.s" ] \
    && [ ! -e "$A/vendor/ingot/core/tests/run.sh" ] && ok "install: slices of both targets, no tests/" || nok "install: files" "$(cd "$A/vendor/ingot/core" && find . -path ./.git -prune -o -type f -print)"
grep -q '^INGOT_PACKAGES := vendor/ingot/core vendor/ingot/auth vendor/ingot/lang vendor/ingot/view' "$A/vendor/autoload.mk" \
    && grep -q '^INGOT_PLATFORM_linux-x86_64 := vendor/ingot/platform-linux' "$A/vendor/autoload.mk" \
    && grep -q '^INGOT_PLATFORM_darwin-arm64 := vendor/ingot/platform-darwin' "$A/vendor/autoload.mk" \
    && grep -q 'INGOT_BRIDGES := vendor/ingot/auth/src/Bridge/View' "$A/vendor/autoload.mk" \
    && ok "autoload.mk: dependencies first, platform per target, active bridge" || nok "autoload.mk" "$(cat "$A/vendor/autoload.mk")"
grep -q 'TVAR _core_state' "$A/vendor/.ingot/include/tvars.inc" && [ -f "$A/vendor/ingot.mk" ] && ok "install: merged tvars.inc and vendor/ingot.mk" || nok "tvars"
grep -q 'hash-shared = "[0-9a-f]\{64\}"' "$A/ingot.lock" && grep -q 'hash-darwin-arm64 = ' "$A/ingot.lock" && ! grep -q 'hash-linux-arm64' "$A/ingot.lock" \
    && ok "lock: one sha256 per slice (shared + each app target)" || nok "lock: hashes" "$(cat "$A/ingot.lock")"

# a second install from the lock is exact and quiet about resolution
expect "install: from ingot.lock" 0 "Installing from ingot.lock" ingot -d "$A" install
# tamper with a hash: refused
cp "$A/ingot.lock" "$W/lock.bak"
sed 's/^hash-shared = "\(.\)/hash-shared = "0/' "$W/lock.bak" | awk 'f == 0 && /hash-shared/ { f = 1; sub(/"[0-9a-f]+"/, "\"0000000000000000000000000000000000000000000000000000000000000000\"") } { print }' > "$A/ingot.lock"
expect "lock: a tampered hash is refused" 1 "does not match ingot.lock" ingot -d "$A" install
cp "$W/lock.bak" "$A/ingot.lock"
# a moved tag is refused
src=$W/src/core; orig=$(git -C "$src" rev-parse v0.1.1); git -C "$src" commit -q --allow-empty -m moved; git -C "$src" tag -f v0.1.1 >/dev/null; git -C "$src" push -q -f origin v0.1.1 2>/dev/null
expect "immutability: a moved release tag is refused" 1 "immutable" ingot -d "$A" install
git -C "$src" tag -f v0.1.1 "$orig" >/dev/null; git -C "$src" push -q -f origin v0.1.1 2>/dev/null
rm -rf "$A/vendor/ingot/core"
expect "install: re-fetches a deleted package from the lock" 0 "" ingot -d "$A" install

# stale lock
printf '"ingot/armonly" = "^0.1"\n' >> "$A/ingot.toml"
expect "install: a stale lock is refused" 1 "out of date" ingot -d "$A" install
expect "resolution: a package missing a target is named" 1 "0.1.0 does not support the target linux-x86_64" ingot -d "$A" update
cp "$W/lock.bak" "$A/ingot.lock"; sed -i.bak '/armonly/d' "$A/ingot.toml" && rm -f "$A/ingot.toml.bak"

# --- target-only fetching ----------------------------------------------------------
B=$(app arm "linux-arm64" '"ingot/core" = "^0.1"' '"ingot/platform-linux" = "^0.1"')
expect "install: arm64-only app" 0 "" ingot -d "$B" install
if [ -f "$B/vendor/ingot/core/src/core_code.arm64.s" ] && [ -z "$(find "$B/vendor" -name '*.x86_64.s')" ]; then
    ok "fetching: an arm64-only app gets no *.x86_64.s"
else nok "fetching: arm64-only" "$(find "$B/vendor" -name '*.s')"; fi
# blobless: the x86_64 blobs are not even in the object store
blob=$(git -C "$B/vendor/ingot/core" rev-parse "HEAD:src/core_code.x86_64.s")
# (rev-list --missing=print lists what the partial clone never fetched; cat-file would fetch it)
if git -C "$B/vendor/ingot/core" rev-list --objects --missing=print HEAD | grep -q "^?$blob"; then
    ok "fetching: the other CPU's blobs are never downloaded (partial clone)"
else nok "fetching: x86_64 blob was downloaded"; fi
expect "targets add: fetches the missing slice" 0 "" ingot -d "$B" targets add linux-x86_64
[ -f "$B/vendor/ingot/core/src/core_code.x86_64.s" ] && grep -q 'hash-linux-x86_64' "$B/ingot.lock" && grep -q '"linux-arm64", "linux-x86_64"' "$B/ingot.toml" \
    && ok "targets add: slice present, lock and ingot.toml updated" || nok "targets add" "$(cat "$B/ingot.toml")"
expect "targets remove" 0 "" ingot -d "$B" targets remove linux-x86_64
[ ! -e "$B/vendor/ingot/core/src/core_code.x86_64.s" ] && ok "targets remove: the slice is gone" || nok "targets remove: file still there"
expect "targets add darwin: its platform package comes with it (ingot/platform)" 0 "ingot/platform-darwin" ingot -d "$B" targets add darwin-arm64
[ -f "$B/vendor/ingot/platform-darwin/src/platform-darwin_code.arm64.s" ] && ok "targets add darwin: platform-darwin installed" || nok "platform-darwin missing"
expect "targets remove darwin" 0 "removed ingot/platform-darwin" ingot -d "$B" targets remove darwin-arm64
expect "targets add windows: no platform package exists" 1 "platform-windows" ingot -d "$B" targets add windows-x86_64
grep -q '"windows-x86_64"' "$B/ingot.toml" && nok "targets: ingot.toml not restored" || ok "targets: ingot.toml restored after a failed change"
C=$(app noplat "linux-x86_64" '"ingot/core" = "^0.1"')
expect "virtual: a package needing ingot/platform gets the target's platform package" 0 "platform-linux" ingot -d "$C" install

# --- conflicts ----------------------------------------------------------------------
C=$(app abi "linux-x86_64" '"ingot/framework" = "^0.1"' '"ingot/newabi" = "^0.1"')
expect "resolution: ABI mismatch is reported" 1 "abi" ingot -d "$C" install
C=$(app conflict "linux-x86_64" '"ingot/core" = "^0.2"' '"ingot/lang" = "^0.1"' '"ingot/platform-linux" = "*"')
expect "resolution: conflicting constraints name both sides" 1 "(ingot/core.*0.2|lang).*" ingot -d "$C" install
C=$(app missing "linux-x86_64" '"ingot/nope" = "^1"')
expect "resolution: an unknown package" 1 "cannot clone|not found" ingot -d "$C" install
C=$(app badc "linux-x86_64" '"ingot/core" = "^banana"')
expect "resolution: a bad constraint" 1 "bad version constraint" ingot -d "$C" install
C=$(app tgt "linux-mips")
expect "manifest: an unknown target" 1 "unknown target" ingot -d "$C" install

# --- require / update / outdated / why ------------------------------------------------
D=$(app req "linux-x86_64" '"ingot/platform-linux" = "^0.1"')
expect "require: picks ^<latest> and installs" 0 "" ingot -d "$D" require ingot/lang
grep -q '"ingot/lang" = "\^0.1"' "$D/ingot.toml" && grep -q '^\["ingot/core"\]' "$D/ingot.lock" \
    && ok "require: ingot.toml and lock updated" || nok "require" "$(cat "$D/ingot.toml")"
expect "require: refuses what cannot resolve, restores ingot.toml" 1 "" ingot -d "$D" require ingot/newabi
grep -q newabi "$D/ingot.toml" && nok "require: ingot.toml not restored" || ok "require: ingot.toml restored"
printf '"ingot/core" = "0.1.0"\n' >> "$D/ingot.toml"
expect "update: pins a lower version" 0 "ingot/core 0.1.1 -> 0.1.0" ingot -d "$D" update
expect "outdated: lists compatible and latest" 0 "ingot/core +0.1.0 +0.1.0 +0.2.0" ingot -d "$D" outdated
expect "why: names the requirers" 0 "ingot/lang 0.1.0 requires ingot/core" ingot -d "$D" why ingot/core
expect "why: a path from the root" 0 "path: root -> ingot/framework -> ingot/core" ingot -d "$A" why ingot/core

# --- [paths] overrides and require-dev ----------------------------------------------------
E=$(app paths "linux-x86_64" '"ingot/lang" = "^0.1"' '"ingot/platform-linux" = "^0.1"')
cp -R "$W/src/core" "$W/localcore"; rm -rf "$W/localcore/.git"
sed -e 's/^version = .*/version = "0.1.5"/' -e 's/^abi = .*/abi = 1/' "$W/localcore/ingot.toml" > "$W/lc" && mv "$W/lc" "$W/localcore/ingot.toml"
printf '[paths]\n"ingot/core" = "../localcore"\n' >> "$E/ingot.toml"
expect "paths: a local override" 0 "path ../localcore" ingot -d "$E" install
[ -L "$E/vendor/ingot/core" ] && grep -q 'path     = "../localcore"' "$E/ingot.lock" && ok "paths: a symlink in vendor/, the path in the lock" || nok "paths" "$(cat "$E/ingot.lock")"
printf '[require-dev]\n"ingot/view" = "^0.1"\n' >> "$E/ingot.toml"
expect "require-dev: installed" 0 "" ingot -d "$E" update
grep -A6 '^\["ingot/view"\]' "$E/ingot.lock" | grep -q 'dev      = true' && ok "require-dev: locked as dev" || nok "require-dev" "$(cat "$E/ingot.lock")"
expect "install --no-dev: skips dev packages" 0 "" ingot -d "$E" --no-dev install
[ -d "$E/vendor/ingot/view" ] && grep -q 'vendor/ingot/view' "$E/vendor/autoload.mk" && nok "--no-dev still builds view" "$(cat "$E/vendor/autoload.mk")" || ok "install --no-dev: dev packages left out of the build"
F=$(app prefsrc "linux-x86_64" '"ingot/core" = "^0.1"' '"ingot/platform-linux" = "^0.1"')
expect "install --prefer-source" 0 "" ingot -d "$F" --prefer-source install
[ -f "$F/vendor/ingot/core/tests/run.sh" ] && [ -f "$F/vendor/ingot/core/src/core_code.arm64.s" ] && ok "--prefer-source: full checkout with tests" || nok "--prefer-source"

# --- package:check ------------------------------------------------------------------
P=$W/pkgcheck; rm -rf "$P"; cp -R "$W/src/lang" "$P"; rm -rf "$P/.git"; cp "$CLI/LICENSE" "$P/LICENSE" 2>/dev/null || echo MIT > "$P/LICENSE"
printf '\n[require-dev]\n"ingot/platform-linux" = "^0.1"\n"ingot/platform-darwin" = "^0.1"\n' >> "$P/ingot.toml"
expect "package:check: install the package's own deps" 0 "" ingot -d "$P" install
# no toolchain needed for this fake package: make AS=true LD=true would produce nothing; skip the build part
expect "package:check: manifest, layout, bridges, targets" 0 "targets: every file" env CHECK_MAKE_ARGS="AS=: LD=:" $SH "$CLI/bin/ingot" -d "$P" package:check
echo junk > "$P/stray.txt"; echo '	syscall' > "$P/src/lang_code.x86_64.s"; rm -f "$P/src/lang_code.arm64.s"
expect "package:check: catches stray files, raw syscalls, a missing CPU" 1 "stray.txt" env CHECK_MAKE_ARGS="AS=: LD=:" $SH "$CLI/bin/ingot" -d "$P" package:check
out=$(CHECK_MAKE_ARGS="AS=: LD=:" $SH "$CLI/bin/ingot" -d "$P" package:check 2>&1)
printf '%s' "$out" | grep -q 'raw system calls' && printf '%s' "$out" | grep -q 'lang_code.arm64.s is missing' \
    && ok "package:check: reports each problem" || nok "package:check: problems" "$out"

# --- ingot test -----------------------------------------------------------------------
# (no ingot/foundation here, so no test host: [test] run and [test.env] only)
T=$W/pkgtest; rm -rf "$T"; cp -R "$W/src/lang" "$T"; rm -rf "$T/.git"
mkdir -p "$T/tests"
cat > "$T/tests/check.sh" <<'EOF'
#!/bin/sh
echo "tz=$TZ now=$TEST_NOW target=$TARGET os=$OS arch=$ARCH bin=[$BIN] args=$*"
[ "${1:-}" != fail ]
EOF
printf '\n[test]\nrun = "sh tests/check.sh"\n\n[test.env]\nTZ = "UTC"\nTEST_NOW = "2025-01-15 10:30:00"\n' >> "$T/ingot.toml"
expect "test: install" 0 "" ingot -d "$T" install
expect "test: [test] run with [test.env], BIN, TARGET" 0 "tz=UTC now=2025-01-15 10:30:00 target=linux-x86_64 os=linux arch=x86_64 bin=\[\] args=$" \
    env OS=linux ARCH=x86_64 RUNNER= $SH "$CLI/bin/ingot" -d "$T" test
expect "test: arguments go to [test] run" 0 "args=one two$" env OS=linux ARCH=x86_64 RUNNER= $SH "$CLI/bin/ingot" -d "$T" test one two
expect "test: a failing suite fails" 1 "failures" env OS=linux ARCH=x86_64 RUNNER= $SH "$CLI/bin/ingot" -d "$T" test fail
expect "test: a target the package does not have" 1 "not one of this package's targets" env OS=windows ARCH=x86_64 RUNNER= $SH "$CLI/bin/ingot" -d "$T" test
mkdir -p "$T/tests/cases"; echo '1 + 1' > "$T/tests/cases/arith.php"
expect "test: tinker cases need a test host" 1 "needs a test host" env OS=linux ARCH=x86_64 RUNNER= $SH "$CLI/bin/ingot" -d "$T" test
rm -rf "$T/tests/cases"
sed '/^\[test\]/,$d' "$T/ingot.toml" > "$T/m" && mv "$T/m" "$T/ingot.toml"
expect "test: nothing to run" 0 "no tests" env OS=linux ARCH=x86_64 RUNNER= $SH "$CLI/bin/ingot" -d "$T" test

echo
echo "  $pass passed, $fail failed  (sh: $SH, awk: $AWK)"
[ $fail = 0 ]
