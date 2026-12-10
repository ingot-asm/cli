# lib/ingot.sh — the package manager client (sourced by bin/ingot). POSIX sh
# + git + awk; see README.md and the framework's PACKAGES.md.
#
# Layout of a project:
#   ingot.toml          what the project needs (PACKAGES.md, "The manifest")
#   ingot.lock          exactly what was installed (written here)
#   vendor/<v>/<n>/     one package: a sparse, blobless git checkout at the
#                       locked commit, or a symlink for a [paths] override
#   vendor/autoload.mk  the build plan for vendor/ingot.mk (written here)
#   vendor/.ingot/      the client's state (merged tvars.inc, parsed manifests)

INGOT_VERSION=0.1.0
KNOWN_TARGETS="linux-x86_64 linux-arm64 linux-riscv64 darwin-arm64 darwin-x86_64 windows-x86_64 windows-arm64 freebsd-x86_64 freebsd-arm64"
KNOWN_VIRTUALS="ingot/platform"
TAB=$(printf '\t')
NL='
'
AWK=${AWK:-awk}
export GIT_TERMINAL_PROMPT=0     # a missing repository fails, never asks for a password
export LC_ALL=C

# --- output -----------------------------------------------------------------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    c_ok=$(printf '\033[32m'); c_warn=$(printf '\033[33m'); c_err=$(printf '\033[31m'); c_dim=$(printf '\033[90m'); c_off=$(printf '\033[0m')
else
    c_ok= c_warn= c_err= c_dim= c_off=
fi
die()  { printf '%singot:%s %s\n' "$c_err" "$c_off" "$*" >&2; exit 1; }
warn() { printf '  %swarning:%s %s\n' "$c_warn" "$c_off" "$*" >&2; }
info() { [ -n "${QUIET:-}" ] || printf '  %s\n' "$*"; }
step() { [ -n "${QUIET:-}" ] || printf '  %s-%s %s\n' "$c_ok" "$c_off" "$*"; }

# --- small helpers ----------------------------------------------------------
san() { printf '%s' "$1" | tr '/' '~'; }                 # a package name as a file name
valid_name() { printf '%s\n' "$1" | grep -Eq '^[a-z0-9][a-z0-9_.-]*/[a-z0-9][a-z0-9_.-]*$'; }
contains() { case " $1 " in *" $2 "*) return 0 ;; esac; return 1; }   # contains "<list>" <word>

if command -v sha256sum >/dev/null 2>&1; then SHA256="sha256sum"
elif command -v shasum >/dev/null 2>&1; then SHA256="shasum -a 256"
elif command -v openssl >/dev/null 2>&1; then SHA256="openssl dgst -sha256 -r"
else SHA256=; fi
sha256_stdin() { [ -n "$SHA256" ] || die "no sha256sum, shasum or openssl"; $SHA256 | awk '{ print $1 }'; }

# sv <ok|cvalid|valid> <version> <constraint>: semver checks (lib/svtest.awk)
sv() { $AWK -f "$LIB/semver.awk" -f "$LIB/svtest.awk" -v op="$1" -v v="$2" -v c="$3"; }

# an absolute, symlink-free directory
absdir() { (cd "$1" 2>/dev/null && pwd -P); }

# --- TOML access (lib/toml.awk rows: table \t key \t kind \t value) ----------
toml() { $AWK -f "$LIB/toml.awk" "$1"; }
# tget <rows> <table> <key>: a scalar
tget() { $AWK -F'\t' -v t="$2" -v k="$3" '$1 == t && $2 == k && $3 == "=" { print $4; exit }' "$1"; }
# tarr <rows> <table> <key>: an array's elements, one per line
tarr() { $AWK -F'\t' -v t="$2" -v k="$3" '$1 == t && $2 == k && $3 == "[]" { print $4 }' "$1"; }
# tany <rows> <table> <key>: 0 when the key exists
tany() { $AWK -F'\t' -v t="$2" -v k="$3" '$1 == t && $2 == k { f = 1 } END { exit !f }' "$1"; }
# tdeps <rows> <table>: "name \t constraint" for "name" = "c" and "name" = { version = "c" }
tdeps() {
    $AWK -F'\t' -v t="$2" '
        $1 != t { next }
        $3 == "=" { print $2 "\t" $4; next }
        $3 == ".version" { print $2 "\t" $4; next }
        $3 ~ /^\./ { next }
        { printf "ingot: [%s] %s: expected \"constraint\" or { version = \"constraint\" }\n", t, $2 > "/dev/stderr"; bad = 1 }
        END { exit bad }' "$1"
}
# tmap <rows> <table> [field]: "key \t value" for key = "v" (or key = { field = "v" })
tmap() { $AWK -F'\t' -v t="$2" -v f="${3:-}" '$1 == t && ($3 == "=" || (f != "" && $3 == "." f)) { print $2 "\t" $4 }' "$1"; }

# --- the project ------------------------------------------------------------
# load_root: parse ingot.toml into $ROOTROWS and read what the client needs
load_root() {
    [ -f "$ROOT/ingot.toml" ] || die "no ingot.toml in $ROOT (create one — see \`ingot help\`)"
    ROOTROWS=$TMP/root.rows
    toml "$ROOT/ingot.toml" > "$ROOTROWS" || die "ingot.toml: see above"
    ROOTNAME=$(tget "$ROOTROWS" "" name)
    TARGETS=$(tarr "$ROOTROWS" "" targets | tr '\n' ' ' | sed 's/ $//')
    [ -n "$TARGETS" ] || die "ingot.toml: add the targets you build for, e.g. targets = [\"linux-x86_64\"]"
    for t in $TARGETS; do contains "$KNOWN_TARGETS" "$t" || die "ingot.toml: unknown target $t (known: $KNOWN_TARGETS)"; done
    tdeps "$ROOTROWS" require > "$TMP/root.require" || exit 1
    : > "$TMP/root.require-dev"
    [ -n "${NO_DEV:-}" ] || tdeps "$ROOTROWS" require-dev > "$TMP/root.require-dev" || exit 1
    tmap "$ROOTROWS" paths > "$TMP/root.paths"
    tmap "$ROOTROWS" repositories url > "$TMP/root.repos"
    while IFS="$TAB" read -r n c; do
        valid_name "$n" || die "ingot.toml: '$n' is not a package name (vendor/name, lower case)"
    done < "$TMP/root.require"
}

# the manifest-hash in ingot.lock: what in ingot.toml decides the lock
manifest_hash() {
    $AWK -F'\t' '($1 == "" && $2 == "targets") || $1 == "require" || $1 == "require-dev" || $1 == "paths" || $1 == "repositories"' "$ROOTROWS" \
        | sort | sha256_stdin
}

path_of() { $AWK -F'\t' -v n="$1" '$1 == n { print $2; exit }' "$TMP/root.paths"; }

repo_url() {
    u=$($AWK -F'\t' -v n="$1" '$1 == n { print $2; exit }' "$TMP/root.repos")
    if [ -z "$u" ]; then
        vendor=${1%%/*} name=${1#*/}
        if [ -n "${INGOT_REPO_TEMPLATE:-}" ]; then
            u=$(printf '%s' "$INGOT_REPO_TEMPLATE" | sed -e "s|{vendor}|$vendor|g" -e "s|{name}|$name|g")
        elif [ "$vendor" = ingot ]; then
            u="https://github.com/ingot-asm/$name.git"
        else
            die "no repository for $1: add it to [repositories] in ingot.toml"
        fi
    fi
    case $u in /*) u="file://$u" ;; esac       # a local path: file:// so --filter works
    printf '%s\n' "$u"
}

# --- package sources --------------------------------------------------------
# ensure_repo <pkg>: vendor/<pkg> is a blobless clone with current tags
ensure_repo() {
    pkg=$1 dir=$VENDOR/$1 url=$(repo_url "$1")
    [ -f "$TMP/fetched.$(san "$pkg")" ] && return 0
    if [ -L "$dir" ]; then rm -f "$dir"; fi
    if [ -d "$dir/.git" ]; then
        have=$(git -C "$dir" config --get remote.origin.url || true)
        if [ "$have" != "$url" ]; then
            git -C "$dir" remote set-url origin "$url"
        fi
        if [ -z "${OFFLINE:-}" ]; then
            if ! out=$(git -C "$dir" fetch --tags origin 2>&1); then
                case $out in
                    *"would clobber existing tag"*)
                        die "$pkg: a release tag was moved in $url — releases are immutable, refusing ($out)" ;;
                    *) die "$pkg: cannot fetch $url: $out" ;;
                esac
            fi
        fi
    else
        [ -z "${OFFLINE:-}" ] || die "$pkg is not in vendor/ and --offline is set"
        mkdir -p "$(dirname "$dir")"
        rm -rf "$dir"
        if ! out=$(git clone --quiet --filter=blob:none --no-checkout "$url" "$dir" 2>&1); then
            rm -rf "$dir"
            die "$pkg: cannot clone $url${NL}  $out"
        fi
        echo "$pkg" >> "$TMP/created"
    fi
    git -C "$dir" for-each-ref --format='%(refname:short)%09%(*objectname)%09%(objectname)' refs/tags \
        | $AWK -F'\t' '
            { tag = $1; c = ($2 != "") ? $2 : $3; v = tag; sub(/^v/, "", v)
              if (v !~ /^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?$/) next
              if ((v in seen) && tag !~ /^v/) next
              seen[v] = 1; tg[v] = tag; cm[v] = c }
            END { for (v in seen) print v "\t" tg[v] "\t" cm[v] }' > "$TMP/tags.$(san "$pkg")"
    : > "$TMP/fetched.$(san "$pkg")"
}

# tag_info <pkg> <version> -> "tag \t commit"
tag_info() { $AWK -F'\t' -v v="$2" '$1 == v { print $2 "\t" $3; exit }' "$TMP/tags.$(san "$1")"; }

# manifest_rows <pkg> <version>: the parsed ingot.toml of that version (cached)
manifest_rows() {
    out=$TMP/m.$(san "$1")@$2
    [ -f "$out" ] && { printf '%s\n' "$out"; return; }
    p=$(path_of "$1")
    if [ -n "$p" ]; then
        toml "$(path_abs "$p")/ingot.toml" > "$out" || die "$1: its ingot.toml (in $p) does not parse"
    else
        commit=$(tag_info "$1" "$2" | cut -f2)
        cache=$CACHE/manifests/$commit.rows
        if [ ! -f "$cache" ]; then
            mkdir -p "$CACHE/manifests"
            git -C "$VENDOR/$1" show "$commit:ingot.toml" > "$TMP/mf" 2>/dev/null \
                || die "$1 $2 ($commit) has no ingot.toml at its root"
            toml "$TMP/mf" > "$cache.tmp" || die "$1 $2: its ingot.toml does not parse"
            mv "$cache.tmp" "$cache"
        fi
        cp "$cache" "$out"
    fi
    n=$(tget "$out" "" name)
    [ "$n" = "$1" ] || die "$1 $2: its ingot.toml says name = \"$n\""
    printf '%s\n' "$out"
}

path_abs() { case $1 in /*) absdir "$1" ;; *) absdir "$ROOT/$1" ;; esac; }

# facts <pkg> <version> <rows>: resolver rows for one manifest
facts() {
    pkg=$1 ver=$2 rows=$3
    abi=$(tget "$rows" "" abi)
    [ -n "$abi" ] || die "$pkg $ver: ingot.toml has no abi"
    tany "$rows" "" targets || die "$pkg $ver: ingot.toml has no targets"
    printf 'V\t%s\t%s\nA\t%s\t%s\t%s\n' "$pkg" "$ver" "$pkg" "$ver" "$abi"
    tarr "$rows" "" targets | sed "s|^|T$TAB$pkg$TAB$ver$TAB|"
    pr=$(tget "$rows" "" provides); [ -z "$pr" ] || printf 'P\t%s\t%s\t%s\n' "$pkg" "$ver" "$pr"
    tdeps "$rows" require | sed "s|^|D$TAB$pkg$TAB$ver$TAB|" || exit 1
}

# collect: read every manifest the resolution may need into $TMP/facts
#   (the versions of each package that match a constraint seen so far, until
#   nothing new appears)
collect() {
    : > "$TMP/facts"; : > "$TMP/loaded"; : > "$TMP/need"
    for t in $TARGETS; do printf 'G\t%s\n' "$t" >> "$TMP/facts"; done
    for v in $KNOWN_VIRTUALS; do printf 'X\t%s\n' "$v" >> "$TMP/facts"; done
    rp=$(tget "$ROOTROWS" "" provides)     # a package developing itself provides for its own targets
    if [ -n "$rp" ]; then for t in $TARGETS; do printf 'O\t%s\t%s\n' "$rp" "$t" >> "$TMP/facts"; done; fi
    sed "s|\$|${TAB}root|" "$TMP/root.require" | sed 's/^/R\t/' >> "$TMP/facts"
    sed "s|\$|${TAB}root (dev)|" "$TMP/root.require-dev" | sed 's/^/R\t/' >> "$TMP/facts"
    cat "$TMP/root.require" "$TMP/root.require-dev" > "$TMP/need"
    [ -f "$TMP/prefer" ] && sed 's/^/K\t/' "$TMP/prefer" >> "$TMP/facts"
    while :; do
        changed=0
        for pkg in $(cut -f1 "$TMP/need" | sort -u); do
            contains "$KNOWN_VIRTUALS" "$pkg" && continue
            if [ -n "$ROOTNAME" ] && [ "$pkg" = "$ROOTNAME" ]; then
                # a package's test host requires the package itself: the root is it
                grep -qx "$pkg" "$TMP/loaded" && continue
                printf '%s\n' "$pkg" >> "$TMP/loaded"
                ver=$(tget "$ROOTROWS" "" version)
                [ -n "$ver" ] || die "ingot.toml: a package (name = \"$pkg\") needs a version"
                cp "$ROOTROWS" "$TMP/m.$(san "$pkg")@$ver"
                facts "$pkg" "$ver" "$ROOTROWS" >> "$TMP/facts" || exit 1
                printf '%s\tself\n' "$pkg" > "$TMP/src.$(san "$pkg")"
                changed=1
                continue
            fi
            p=$(path_of "$pkg")
            if [ -n "$p" ]; then
                [ -f "$(path_abs "$p" 2>/dev/null)/ingot.toml" ] || die "[paths] $pkg = \"$p\": no ingot.toml there"
                grep -qx "$pkg" "$TMP/loaded" && continue
                printf '%s\n' "$pkg" >> "$TMP/loaded"
                rows=$(manifest_rows "$pkg" path)
                ver=$(tget "$rows" "" version)
                $AWK -v v="$ver" 'BEGIN { exit !(v != "") }' || die "$pkg (path $p): its ingot.toml has no version"
                mv "$rows" "$TMP/m.$(san "$pkg")@$ver"
                facts "$pkg" "$ver" "$TMP/m.$(san "$pkg")@$ver" >> "$TMP/facts" || exit 1
                tdeps "$TMP/m.$(san "$pkg")@$ver" require >> "$TMP/need"
                printf '%s\tpath\n' "$pkg" > "$TMP/src.$(san "$pkg")"
                changed=1
                continue
            fi
            ensure_repo "$pkg"
            printf '%s\tgit\n' "$pkg" > "$TMP/src.$(san "$pkg")"
            # versions that match any constraint on pkg (or the preferred one), not loaded yet
            pv=$( [ -f "$TMP/prefer" ] && $AWK -F'\t' -v p="$pkg" '$1 == p { print $2 }' "$TMP/prefer" )
            for ver in $( { $AWK -F'\t' -v p="$pkg" '$1 == p { print "C\t" $2 }' "$TMP/need"; sed 's/^/T\t/' "$TMP/tags.$(san "$pkg")"; } \
                    | $AWK -F'\t' -v pv="$pv" -f "$LIB/semver.awk" -f "$LIB/pick.awk"); do
                grep -qx "$pkg@$ver" "$TMP/loaded" && continue
                printf '%s@%s\n' "$pkg" "$ver" >> "$TMP/loaded"
                rows=$(manifest_rows "$pkg" "$ver")
                facts "$pkg" "$ver" "$rows" >> "$TMP/facts" || exit 1
                tdeps "$rows" require >> "$TMP/need"
                changed=1
            done
            # the other tags: known to exist (named in "no version fits" errors)
            for ver in $(cut -f1 "$TMP/tags.$(san "$pkg")"); do
                grep -qx "$pkg@$ver" "$TMP/loaded" || printf 'N\t%s\t%s\n' "$pkg" "$ver"
            done | sort -u > "$TMP/n.$(san "$pkg")"
        done
        if [ $changed = 0 ]; then
            # ingot/platform needed but nobody chose its providers: add
            # ingot/platform-<os> for every target OS (once), as Ingot ships them
            if [ ! -f "$TMP/implicit" ] && cut -f1 "$TMP/need" | grep -qx ingot/platform; then
                : > "$TMP/implicit"
                for os in $(printf '%s\n' $TARGETS | sed 's/-.*//' | sort -u); do
                    cut -f1 "$TMP/need" | grep -qx "ingot/platform-$os" && continue
                    [ "$(tget "$ROOTROWS" "" provides)" = ingot/platform ] && continue
                    printf 'ingot/platform-%s\t*\n' "$os" >> "$TMP/need"
                    printf 'R\tingot/platform-%s\t*\tthe targets (ingot/platform)\n' "$os" >> "$TMP/facts"
                    changed=1
                done
            fi
            [ $changed = 0 ] && break
        fi
    done
    cat "$TMP"/n.* >> "$TMP/facts" 2>/dev/null || true
}

# resolve: collect, then choose versions -> $TMP/chosen ("pkg \t version")
resolve() {
    step "Resolving dependencies"
    collect
    if ! $AWK -f "$LIB/semver.awk" -f "$LIB/resolve.awk" "$TMP/facts" > "$TMP/solution"; then
        printf '%singot:%s the requirements cannot be met:\n' "$c_err" "$c_off" >&2
        sed -n 's/^E /  /p' "$TMP/solution" >&2
        exit 1
    fi
    $AWK -F'\t' '$1 == "S" { print $2 "\t" $3 }' "$TMP/solution" > "$TMP/chosen"
}

# --- the lock file ----------------------------------------------------------
LOCK_ROWS=
read_lock() {
    LOCK_ROWS=
    [ -f "$ROOT/ingot.lock" ] || return 1
    LOCK_ROWS=$TMP/lock.rows
    toml "$ROOT/ingot.lock" > "$LOCK_ROWS" || die "ingot.lock does not parse (delete it and run ingot update)"
    [ "$(tget "$LOCK_ROWS" "" lock-version)" = 1 ] || die "ingot.lock: unknown lock-version (written by a newer client?)"
    return 0
}
# the packages in the lock, in its order
lock_packages() { $AWK -F'\t' '$1 != "" && $1 !~ /\./ && !s[$1]++ { print $1 }' "$LOCK_ROWS"; }
lget() { tget "$LOCK_ROWS" "$1" "$2"; }

# --- target slices ------------------------------------------------------------
# slice_files <dir> <commit|""> -> "path \t class" (lib/slices.awk); from the
# commit's tree (git) or the files on disk (a path package)
slice_files() {
    if [ -n "$2" ]; then git -C "$1" ls-tree -r --name-only "$2"
    else (cd "$1" && find . \( -name .git -o -name vendor -o -name build -o -name bin \) -prune -o \( -type f -o -type l \) -print | sed 's|^\./||')
    fi | sort | $AWK -f "$LIB/slices.awk"
}
# select_files <slices> <targets> <all?>: the paths to check out
select_files() {
    $AWK -F'\t' -v tg=" $2 " -v all="$3" '
        $2 == "dev" { if (all) print $1; next }
        $2 == "shared" { print $1; next }
        $2 == "none" { if (all) print $1; next }
        { n = split($2, ts, " "); for (i = 1; i <= n; i++) if (index(tg, " " ts[i] " ")) { print $1; next } if (all) print $1 }' "$1"
}
# slice_hash <dir> <slices> <slice>: sha256 over "sha256  path" of the slice's files
slice_hash() {
    files=$($AWK -F'\t' -v s="$3" '
        $2 == "dev" || $2 == "none" { next }
        s == "shared" { if ($2 == "shared") print $1; next }
        { if (index(" " $2 " ", " " s " ")) print $1 }' "$2")
    [ -n "$files" ] || { printf 'empty\n'; return; }
    (cd "$1" && printf '%s\n' "$files" | while IFS= read -r f; do
        [ -f "$f" ] || { echo "MISSING $f"; continue; }
        printf '%s  %s\n' "$($SHA256 < "$f" | awk '{ print $1 }')" "$f"
    done) | sha256_stdin
}

# checkout <pkg> <commit>: sparse checkout of the shared files and the targets' slices
checkout() {
    pkg=$1 commit=$2 dir=$VENDOR/$1
    if ! git -C "$dir" cat-file -e "$commit^{commit}" 2>/dev/null; then
        [ -z "${OFFLINE:-}" ] || die "$pkg: commit $commit is not in vendor/ and --offline is set"
        git -C "$dir" fetch --quiet origin "$commit" 2>/dev/null || git -C "$dir" fetch --quiet --tags origin \
            || die "$pkg: cannot fetch commit $commit"
        git -C "$dir" cat-file -e "$commit^{commit}" 2>/dev/null || die "$pkg: commit $commit no longer exists in $(repo_url "$pkg")"
    fi
    slice_files "$dir" "$commit" > "$TMP/slices.$(san "$pkg")"
    if $AWK -F'\t' '$1 ~ /[*?[\\!# ]/ { exit 1 }' "$TMP/slices.$(san "$pkg")"; then :; else
        die "$pkg: a file name with * ? [ \\ ! # or a space — not allowed in packages"
    fi
    select_files "$TMP/slices.$(san "$pkg")" "$TARGETS" "${PREFER_SOURCE:-}" | sed 's|^|/|' > "$TMP/sparse"
    if [ -f "$dir/.git/index" ] && [ -n "$(git -C "$dir" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
        die "$pkg: vendor/$pkg has local changes — commit them elsewhere or delete vendor/$pkg"
    fi
    git -C "$dir" sparse-checkout set --no-cone --stdin < "$TMP/sparse" 2>"$TMP/err" || die "$pkg: sparse checkout failed: $(cat "$TMP/err")"
    git -C "$dir" -c advice.detachedHead=false checkout --quiet --force --detach "$commit" 2>"$TMP/err" \
        || die "$pkg: checkout of $commit failed: $(cat "$TMP/err")"
    # a file moved out of the selection must not stay behind
    git -C "$dir" sparse-checkout reapply 2>/dev/null || true
}

# --- install ------------------------------------------------------------------
# install_chosen: put $TMP/chosen into vendor/, verify against the lock when
# installing from it ($FROM_LOCK), write autoload.mk, tvars, the lock
install_chosen() {
    mkdir -p "$VENDOR/.ingot/include"
    : > "$TMP/locked"
    while IFS="$TAB" read -r pkg ver; do
        src=$(cut -f2 "$TMP/src.$(san "$pkg")" 2>/dev/null || echo git)
        if [ "$src" = self ]; then continue; fi      # the package being developed: it is the project
        if [ "$src" = path ]; then
            p=$(path_of "$pkg"); abs=$(path_abs "$p")
            mkdir -p "$(dirname "$VENDOR/$pkg")"
            if [ ! -L "$VENDOR/$pkg" ] || [ "$(readlink "$VENDOR/$pkg")" != "$abs" ]; then
                rm -rf "$VENDOR/$pkg"; ln -s "$abs" "$VENDOR/$pkg"
            fi
            rows=$TMP/m.$(san "$pkg")@$ver
            slice_files "$abs" "" > "$TMP/slices.$(san "$pkg")"
            printf '%s\t%s\tpath\t%s\t-\t%s\n' "$pkg" "$ver" "$p" "$rows" >> "$TMP/locked"
            step "$pkg $ver ${c_dim}(path $p)${c_off}"
            continue
        fi
        if [ -n "${FROM_LOCK:-}" ]; then
            commit=$(lget "$pkg" commit)
            tc=$(tag_info "$pkg" "$ver" | cut -f2)
            if [ -n "$tc" ] && [ "$tc" != "$commit" ]; then
                die "$pkg $ver: the tag now points to $tc, the lock to $commit — releases are immutable, refusing"
            fi
        else
            commit=$(tag_info "$pkg" "$ver" | cut -f2)
        fi
        [ -n "$commit" ] || die "$pkg $ver: no such tag in $(repo_url "$pkg")"
        checkout "$pkg" "$commit"
        rows=$(manifest_rows "$pkg" "$ver")
        printf '%s\t%s\tgit\t%s\t%s\t%s\n' "$pkg" "$ver" "$(repo_url "$pkg")" "$commit" "$rows" >> "$TMP/locked"
        step "$pkg $ver ${c_dim}($(printf '%s' "$commit" | cut -c1-10))${c_off}"
    done < "$TMP/chosen"

    # hashes: shared + one per target, for git packages
    : > "$TMP/hashes"
    while IFS="$TAB" read -r pkg ver kind src commit rows; do
        [ "$kind" = git ] || continue
        for s in shared $TARGETS; do
            h=$(slice_hash "$VENDOR/$pkg" "$TMP/slices.$(san "$pkg")" "$s")
            printf '%s\t%s\t%s\n' "$pkg" "$s" "$h" >> "$TMP/hashes"
            if [ -n "${FROM_LOCK:-}" ]; then
                want=$(lget "$pkg" "hash-$s")
                [ -n "$want" ] || die "ingot.lock has no hash-$s for $pkg — run \`ingot update\` (or \`ingot targets add\`)"
                [ "$want" = "$h" ] || die "$pkg $ver: the $s slice does not match ingot.lock (expected $want, got $h) — refusing to install"
            fi
        done
    done < "$TMP/locked"

    remove_stale
    write_plan
    write_lock
}

# remove vendor/ entries this client manages that are no longer chosen
remove_stale() {
    { [ -n "$LOCK_ROWS" ] && lock_packages; cat "$TMP/created" 2>/dev/null; } | sort -u | while IFS= read -r pkg; do
        [ -n "$pkg" ] || continue
        cut -f1 "$TMP/chosen" | grep -qx "$pkg" && continue
        if [ -L "$VENDOR/$pkg" ] || [ -d "$VENDOR/$pkg/.git" ]; then
            rm -rf "$VENDOR/$pkg"; step "removed $pkg"
            rmdir "$(dirname "$VENDOR/$pkg")" 2>/dev/null || true
        fi
    done
}

# bridge directory for a [bridges] key: sqlite -> Sqlite, platform-linux -> PlatformLinux
bridge_dir() { printf '%s\n' "$1" | $AWK -F'-' '{ s = ""; for (i = 1; i <= NF; i++) s = s toupper(substr($i, 1, 1)) substr($i, 2); print s }'; }

# write_plan: vendor/autoload.mk, vendor/.ingot/include/tvars.inc, vendor/ingot.mk
write_plan() {
    # code packages: [build] sources; the platform role: provides ingot/platform
    : > "$TMP/code"; : > "$TMP/plat"
    addself=
    if [ -n "$ROOTNAME" ] && tany "$ROOTROWS" build sources; then addself=1; fi
    {
        while IFS="$TAB" read -r pkg ver kind src commit rows; do printf '%s\t%s\n' "$pkg" "$rows"; done < "$TMP/locked"
        [ -n "$addself" ] && printf '%s\t%s\n' "$ROOTNAME" "$ROOTROWS"
    } > "$TMP/all"
    while IFS="$TAB" read -r pkg rows; do
        if [ "$pkg" = "$ROOTNAME" ]; then dir=.; else dir=$VENDOR_REL/$pkg; fi
        tany "$rows" build sources || continue
        if [ "$(tget "$rows" "" provides)" = ingot/platform ]; then
            tarr "$rows" "" targets | while IFS= read -r t; do printf '%s\t%s\n' "$t" "$dir"; done >> "$TMP/plat"
            continue
        fi
        deps=$(tdeps "$rows" require | cut -f1 | tr '\n' ',' | sed 's/,$//')
        printf '%s\t%s\t%s\t%s\n' "$pkg" "$dir" "${deps:--}" "$rows" >> "$TMP/code"
    done < "$TMP/all"
    # dependencies first; among the ready ones, by name (as tools/modules.sh did)
    sort "$TMP/code" | $AWK -F'\t' '
        { n++; line[n] = $0; name[n] = $1; dep[n] = $3; have[$1] = 1 }
        END {
            left = n
            while (left > 0) {
                progress = 0
                for (i = 1; i <= n; i++) {
                    if (done[name[i]]) continue
                    ok = 1
                    if (dep[i] != "-") { k = split(dep[i], d, ","); for (j = 1; j <= k; j++) if (have[d[j]] && !done[d[j]]) ok = 0 }
                    if (ok) { print line[i]; done[name[i]] = 1; left--; progress = 1; break }
                }
                if (!progress) { print "ingot: a dependency cycle among the packages" > "/dev/stderr"; exit 1 }
            }
        }' > "$TMP/order" || exit 1

    installed=" $(cut -f1 "$TMP/all" | tr '\n' ' ')"
    {
        echo "# vendor/autoload.mk — GENERATED by \`ingot install\` from ingot.lock; do not edit."
        echo "# The build plan vendor/ingot.mk reads: packages dependencies first, each"
        echo "# target's platform package, the active bridges."
        echo "INGOT_TARGETS := $TARGETS"
        printf 'INGOT_PACKAGES :='; cut -f2 "$TMP/order" | while IFS= read -r d; do printf ' %s' "$d"; done; echo
        for t in $TARGETS; do
            d=$($AWK -F'\t' -v t="$t" '$1 == t { print $2; exit }' "$TMP/plat")
            [ -n "$d" ] && printf 'INGOT_PLATFORM_%s := %s\n' "$t" "$d"
        done
        printf 'INGOT_BRIDGES :='
        while IFS="$TAB" read -r pkg dir deps rows; do
            tmap "$rows" bridges | while IFS="$TAB" read -r key spec; do
                other=${spec%% *}
                if contains "$installed" "$other"; then printf ' %s/src/Bridge/%s' "$dir" "$(bridge_dir "$key")"; fi
            done
        done < "$TMP/order"
        echo
    } > "$VENDOR/autoload.mk.tmp"
    mv "$VENDOR/autoload.mk.tmp" "$VENDOR/autoload.mk"

    # bridge constraints: an installed other side must match
    while IFS="$TAB" read -r pkg dir deps rows; do
        tmap "$rows" bridges | while IFS="$TAB" read -r key spec; do
            other=${spec%% *} c=${spec#* }
            [ "$other" != "$spec" ] || c='*'
            contains "$installed" "$other" || continue
            ov=$($AWK -F'\t' -v p="$other" '$1 == p { print $2 }' "$TMP/locked")
            [ -z "$ov" ] && continue
            sv ok "$ov" "$c" \
                || die "$pkg's bridge to $other needs $c, but $other $ov is installed"
            [ -d "$dir/src/Bridge/$(bridge_dir "$key")" ] || [ -d "$ROOT/$dir/src/Bridge/$(bridge_dir "$key")" ] \
                || warn "$pkg declares a bridge to $other, but has no src/Bridge/$(bridge_dir "$key")/"
        done
    done < "$TMP/order"

    # the per-thread state: every package's [build] tvars, merged (scalars,
    # then small arrays, then large; packages dependencies first)
    while IFS="$TAB" read -r pkg dir deps rows; do
        t=$(tget "$rows" build tvars)
        [ -n "$t" ] || continue
        case $dir in /*) f=$dir/$t ;; *) f=$ROOT/$dir/$t ;; esac
        [ -f "$f" ] && printf '%s %s\n' "${pkg#*/}" "$f"
    done < "$TMP/order" | $AWK '
        function num(s,    v, i, c) {
            if (s !~ /^0[xX]/) return s + 0
            v = 0
            for (i = 3; i <= length(s); i++) { c = index("0123456789abcdef", tolower(substr(s, i, 1))) - 1; v = v * 16 + c }
            return v
        }
        {
            m = $1
            while ((getline line < $2) > 0) {
                if (line !~ /^TVAR[ \t]/) continue
                spec = line; sub(/\/\*.*$/, "", spec); sub(/^TVAR[ \t]+/, "", spec); gsub(/[ \t]/, "", spec)
                k = split(spec, a, ",")
                cls = (k < 3) ? 1 : (num(a[2]) < 4096 ? 2 : 3)
                if (!((cls, m) in seen)) { seen[cls, m] = 1; body[cls] = body[cls] "// " m "\n" }
                body[cls] = body[cls] line "\n"
            }
            close($2)
        }
        END {
            print "// GENERATED by `ingot install` from the packages'"'"' tvars files ([build] tvars) — do not edit."
            print "// Scalars, then small arrays, then large ones; packages dependencies first."
            printf "%s", body[1] body[2] body[3]
        }' > "$VENDOR/.ingot/include/tvars.inc.tmp"
    if cmp -s "$VENDOR/.ingot/include/tvars.inc.tmp" "$VENDOR/.ingot/include/tvars.inc" 2>/dev/null; then
        rm -f "$VENDOR/.ingot/include/tvars.inc.tmp"
    else
        mv "$VENDOR/.ingot/include/tvars.inc.tmp" "$VENDOR/.ingot/include/tvars.inc"
    fi
    if ! cmp -s "$SHARE/ingot.mk" "$VENDOR/ingot.mk" 2>/dev/null; then cp "$SHARE/ingot.mk" "$VENDOR/ingot.mk"; fi
}

write_lock() {
    {
        echo "# ingot.lock — written by \`ingot install\` / \`ingot update\`; do not edit."
        echo "# Exactly what is installed: per package the version, the commit, the abi"
        echo "# and a sha256 of each target slice. Commit it."
        echo "lock-version  = 1"
        echo "manifest-hash = \"$(manifest_hash)\""
        printf 'targets       = ['; first=1; for t in $TARGETS; do [ $first = 1 ] || printf ', '; printf '"%s"' "$t"; first=0; done; echo "]"
        while IFS="$TAB" read -r pkg ver kind src commit rows; do
            echo
            echo "[\"$pkg\"]"
            echo "version  = \"$ver\""
            if [ "$kind" = path ]; then
                echo "path     = \"$src\""
            else
                echo "source   = \"$src\""
                echo "commit   = \"$commit\""
            fi
            echo "abi      = $(tget "$rows" "" abi)"
            dev=false
            if ! is_needed_without_dev "$pkg"; then dev=true; fi
            echo "dev      = $dev"
            printf 'requires = ['; first=1
            for d in $(tdeps "$rows" require | cut -f1); do [ $first = 1 ] || printf ', '; printf '"%s"' "$d"; first=0; done; echo "]"
            if [ "$kind" = git ]; then
                $AWK -F'\t' -v p="$pkg" '$1 == p { printf "hash-%s = \"%s\"\n", $2, $3 }' "$TMP/hashes"
            fi
        done < "$TMP/locked"
    } > "$ROOT/ingot.lock.tmp"
    mv "$ROOT/ingot.lock.tmp" "$ROOT/ingot.lock"
}

# is_needed_without_dev <pkg>: reachable from [require] alone
is_needed_without_dev() {
    if [ ! -f "$TMP/nodev" ]; then
        {
            cut -f1 "$TMP/root.require"
            while IFS="$TAB" read -r p v k s c rows; do tdeps "$rows" require | cut -f1 | sed "s|^|$p$TAB|"; done < "$TMP/locked"
        } | $AWK -F'\t' '
            NF == 1 { q[++n] = $1; seen[$1] = 1; next }
            { e[$1] = e[$1] " " $2 }
            END {
                for (i = 1; i <= n; i++) { m = split(e[q[i]], d, " "); for (j = 1; j <= m; j++) if (!seen[d[j]]) { seen[d[j]] = 1; q[++n] = d[j] } }
                for (p in seen) print p
            }' > "$TMP/nodev"
    fi
    grep -qx "$1" "$TMP/nodev"
}

# --- commands -----------------------------------------------------------------
cmd_install() {
    load_root
    if read_lock; then
        if [ "$(tget "$LOCK_ROWS" "" manifest-hash)" != "$(manifest_hash)" ]; then
            die "ingot.lock is out of date with ingot.toml — run \`ingot update\` (or \`ingot targets add\` after adding a target)"
        fi
        step "Installing from ingot.lock"
        FROM_LOCK=1
        : > "$TMP/chosen"
        for pkg in $(lock_packages); do
            ver=$(lget "$pkg" version)
            if [ -n "${NO_DEV:-}" ] && [ "$(lget "$pkg" dev)" = true ]; then continue; fi
            [ "$pkg" = "$ROOTNAME" ] && continue
            p=$(lget "$pkg" path)
            if [ -n "$p" ]; then
                [ "$(path_of "$pkg")" = "$p" ] || die "ingot.lock: $pkg is locked to path $p, ingot.toml says otherwise — run ingot update"
                rows=$(manifest_rows "$pkg" path); mv "$rows" "$TMP/m.$(san "$pkg")@$ver"
                printf '%s\tpath\n' "$pkg" > "$TMP/src.$(san "$pkg")"
            else
                ensure_repo "$pkg"
                printf '%s\tgit\n' "$pkg" > "$TMP/src.$(san "$pkg")"
            fi
            printf '%s\t%s\n' "$pkg" "$ver" >> "$TMP/chosen"
        done
    else
        resolve
    fi
    install_chosen
    summary
}

cmd_update() {
    load_root
    if read_lock; then
        # keep every locked version that still fits, except the packages named
        for pkg in $(lock_packages); do
            [ $# -gt 0 ] || break
            contains " $* " "$pkg" && continue
            printf '%s\t%s\n' "$pkg" "$(lget "$pkg" version)"
        done > "$TMP/prefer"
    fi
    for p in "$@"; do valid_name "$p" || die "'$p' is not a package name"; done
    LOCK_ROWS_OLD=$LOCK_ROWS
    resolve
    if [ -n "$LOCK_ROWS_OLD" ]; then
        while IFS="$TAB" read -r pkg ver; do
            old=$(tget "$LOCK_ROWS_OLD" "$pkg" version)
            if [ -z "$old" ]; then info "+ $pkg $ver"
            elif [ "$old" != "$ver" ]; then info "~ $pkg $old -> $ver"; fi
        done < "$TMP/chosen"
        for pkg in $(lock_packages); do cut -f1 "$TMP/chosen" | grep -qx "$pkg" || info "- $pkg"; done
    fi
    install_chosen
    summary
}

summary() {
    n=$(wc -l < "$TMP/chosen" | tr -d ' ')
    step "$n package(s) installed for $TARGETS; ingot.lock written"
}

# edit_toml_set <table> <key> <value-text>: set key = value in [table] of ingot.toml
edit_toml_set() {
    $AWK -v t="$1" -v k="$2" -v val="$3" '
        function keyof(s) { sub(/^[ \t]*/, "", s); if (s ~ /^"/) { s = substr(s, 2); sub(/".*/, "", s) } else sub(/[ \t=].*/, "", s); return s }
        /^[ \t]*\[/ { h = $0; sub(/^[ \t]*\[[ \t]*/, "", h); sub(/[ \t]*\].*/, "", h); gsub(/"/, "", h)
                      if (cur == t && !done) { print line; done = 1 }
                      cur = h; print; next }
        cur == t && !done && $0 ~ /=/ && keyof($0) == k { print line; done = 1; next }
        { print }
        END { if (!done) { if (cur != t) { if (t != "") print "\n[" t "]" } print line } }
    ' line="$(printf '%s = %s' "$(case $2 in */*) printf '"%s"' "$2" ;; *) printf '%s' "$2" ;; esac)" "$3")" "$ROOT/ingot.toml" > "$ROOT/ingot.toml.tmp"
    mv "$ROOT/ingot.toml.tmp" "$ROOT/ingot.toml"
}

cmd_require() {
    table=require
    args=
    for a in "$@"; do case $a in --dev) table=require-dev ;; *) args="$args $a" ;; esac; done
    set -- $args
    [ $# -ge 1 ] || die "usage: ingot require <vendor/name> [constraint] [--dev]"
    pkg=$1 c=${2:-}
    valid_name "$pkg" || die "'$pkg' is not a package name (vendor/name)"
    [ -f "$ROOT/ingot.toml" ] || die "no ingot.toml in $ROOT"
    load_root
    if [ -z "$c" ]; then
        if [ -n "$(path_of "$pkg")" ]; then
            v=$(tget "$(manifest_rows "$pkg" path)" "" version)
        else
            ensure_repo "$pkg"
            v=$(cut -f1 "$TMP/tags.$(san "$pkg")" | $AWK -f "$LIB/semver.awk" -f "$LIB/latest.awk")
        fi
        [ -n "$v" ] || die "$pkg has no vX.Y.Z release tags yet — give a constraint"
        c=$(printf '%s\n' "$v" | $AWK -F. '{ print ($1 == 0) ? "^0." $2 : "^" $1 "." $2 }')
    fi
    sv cvalid "" "$c" || die "'$c' is not a version constraint"
    cp "$ROOT/ingot.toml" "$TMP/toml.bak"
    edit_toml_set "$table" "$pkg" "\"$c\""
    step "ingot.toml: [$table] \"$pkg\" = \"$c\""
    if ! ( cmd_update "$pkg" ); then
        cp "$TMP/toml.bak" "$ROOT/ingot.toml"
        die "ingot.toml restored"
    fi
}

cmd_targets() {
    sub=${1:-list}; [ $# -gt 0 ] && shift
    load_root
    case $sub in
        list) for t in $TARGETS; do info "$t"; done; return ;;
        add|remove) ;;
        *) die "usage: ingot targets [list | add <target>… | remove <target>…]" ;;
    esac
    [ $# -gt 0 ] || die "usage: ingot targets $sub <target>…"
    new=$TARGETS
    for t in "$@"; do
        contains "$KNOWN_TARGETS" "$t" || die "unknown target $t (known: $KNOWN_TARGETS)"
        if [ "$sub" = add ]; then contains "$new" "$t" || new="$new $t"
        else contains "$new" "$t" || die "$t is not a target of this project"; new=$(printf '%s\n' $new | grep -vx "$t" | tr '\n' ' '); fi
    done
    [ -n "$(printf '%s' "$new" | tr -d ' ')" ] || die "a project needs at least one target"
    list=$(printf '%s\n' $new | sed 's/.*/"&"/' | tr '\n' ',' | sed 's/,$//; s/,/, /g')
    cp "$ROOT/ingot.toml" "$TMP/toml.bak"
    edit_toml_set "" targets "[$list]"
    step "ingot.toml: targets = [$list]"
    # every locked version is preferred: only the slices change
    if ! ( cmd_update ); then cp "$TMP/toml.bak" "$ROOT/ingot.toml"; die "ingot.toml restored"; fi
}

cmd_why() {
    [ $# -eq 1 ] || die "usage: ingot why <vendor/name>"
    load_root
    read_lock || die "no ingot.lock — run ingot install first"
    lock_packages | grep -qx "$1" || die "$1 is not installed"
    {
        while IFS="$TAB" read -r n c; do printf 'root\t%s\t%s\n' "$n" "$c"; done < "$TMP/root.require"
        while IFS="$TAB" read -r n c; do printf 'root (dev)\t%s\t%s\n' "$n" "$c"; done < "$TMP/root.require-dev"
        for p in $(lock_packages); do
            for d in $(tarr "$LOCK_ROWS" "$p" requires); do printf '%s %s\t%s\t\n' "$p" "$(lget "$p" version)" "$d"; done
        done
    } | $AWK -F'\t' -v want="$1" '
        { f = $1; sub(/ [^ ]*$/, "", f); if ($1 == "root" || $1 == "root (dev)") f = $1
          from[++n] = $1; name[n] = f; to[n] = $2; cons[n] = $3 }
        END {
            for (i = 1; i <= n; i++) if (to[i] == want) printf "  %s requires %s%s\n", from[i], want, (cons[i] != "" ? " (" cons[i] ")" : "")
            # breadth first, backwards from want, to the root: the shortest chain
            q[1] = want; seen[want] = 1; h = 1; t = 1; hit = ""
            while (h <= t && hit == "") {
                x = q[h++]
                for (i = 1; i <= n; i++) if (to[i] == x) {
                    if (name[i] == "root" || name[i] == "root (dev)") { hit = x; top = name[i]; break }
                    if (!seen[name[i]]) { seen[name[i]] = 1; nxt[name[i]] = x; q[++t] = name[i] }
                }
            }
            if (hit != "") { s = top; y = hit; while (y != "") { s = s " -> " y; y = nxt[y] } print "  path: " s }
        }'
}

cmd_outdated() {
    load_root
    read_lock || die "no ingot.lock — run ingot install first"
    printf '  %-28s %-10s %-12s %s\n' package installed compatible latest
    for pkg in $(lock_packages); do
        cur=$(lget "$pkg" version)
        if [ -n "$(lget "$pkg" path)" ]; then printf '  %-28s %-10s %-12s %s\n' "$pkg" "$cur" "(path)" ""; continue; fi
        ensure_repo "$pkg"
        cons=$( { $AWK -F'\t' -v p="$pkg" '$1 == p { print $2 }' "$TMP/root.require" "$TMP/root.require-dev"
                  for q in $(lock_packages); do
                      rows=$TMP/lm.$(san "$q")
                      if [ ! -f "$rows" ]; then
                          c=$(lget "$q" commit)
                          if [ -n "$c" ] && [ -f "$CACHE/manifests/$c.rows" ]; then cp "$CACHE/manifests/$c.rows" "$rows"
                          elif [ -n "$c" ]; then git -C "$VENDOR/$q" show "$c:ingot.toml" > "$TMP/mf" 2>/dev/null && toml "$TMP/mf" > "$rows"
                          else toml "$VENDOR/$q/ingot.toml" > "$rows"; fi
                      fi
                      tdeps "$rows" require | $AWK -F'\t' -v p="$pkg" '$1 == p { print $2 }'
                  done; } | tr '\n' '\001')
        set -- $(cut -f1 "$TMP/tags.$(san "$pkg")" | $AWK -v cons="$cons" -f "$LIB/semver.awk" -f "$LIB/outdated.awk")
        mark=; [ "${1:-}" != "$cur" ] || [ "${2:-}" != "$cur" ] && mark=" ${c_warn}*${c_off}"
        printf '  %-28s %-10s %-12s %s%s\n' "$pkg" "$cur" "${1:--}" "${2:--}" "$mark"
    done
}

# --- package:check ------------------------------------------------------------
cmd_check() {
    load_root
    rows=$ROOTROWS
    name=$ROOTNAME
    [ -n "$name" ] || die "package:check runs in a package: ingot.toml needs a name"
    fails=0
    bad() { printf '  %s✗%s %s\n' "$c_err" "$c_off" "$*"; fails=$((fails + 1)); }
    ok()  { printf '  %s✓%s %s\n' "$c_ok" "$c_off" "$*"; }

    # 1. the manifest
    m_ok=1
    valid_name "$name" || { bad "name \"$name\" is not vendor/name"; m_ok=; }
    ver=$(tget "$rows" "" version)
    sv valid "$ver" "" || { bad "version \"$ver\" is not X.Y.Z"; m_ok=; }
    [ -n "$(tget "$rows" "" license)" ] || { bad "no license"; m_ok=; }
    abi=$(tget "$rows" "" abi)
    printf '%s' "$abi" | grep -Eq '^[0-9]+$' || { bad "abi must be an integer"; m_ok=; }
    while IFS="$TAB" read -r d c; do
        valid_name "$d" || { bad "[require] '$d' is not a package name"; m_ok=; }
        sv cvalid "" "$c" || { bad "[require] $d: bad constraint '$c'"; m_ok=; }
    done < "$TMP/root.require"
    tmap "$rows" bridges > "$TMP/bridges"
    while IFS="$TAB" read -r key spec; do
        other=${spec%% *}; c=${spec#* }; [ "$other" = "$spec" ] && c='*'
        valid_name "$other" || { bad "[bridges] $key: '$spec' should be \"vendor/name constraint\""; m_ok=; continue; }
        sv cvalid "" "$c" || { bad "[bridges] $key: bad constraint '$c'"; m_ok=; }
    done < "$TMP/bridges"
    [ -n "$m_ok" ] && ok "manifest: $name $ver, abi $abi, targets $TARGETS"

    # 2. layout: what a package repository may hold
    files=$(cd "$ROOT" && if git rev-parse --git-dir >/dev/null 2>&1 && [ "$(git rev-parse --show-toplevel)" = "$(pwd -P)" ]; then
                git ls-files --cached --others --exclude-standard
            else
                find . \( -name .git -o -name vendor -o -name build -o -name bin \) -prune -o -type f -print | sed 's|^\./||'
            fi | grep -v '^vendor/' | grep -v '^ingot\.lock$' | sort)
    stray=$(printf '%s\n' "$files" | grep -Ev '^(ingot\.toml|LICENSE|[^/]*\.md|\.gitignore|prefix-exceptions\.txt|Makefile|src/.*|include/.*|tests/.*|\.github/.*)$' || true)
    if [ -n "$stray" ]; then bad "layout: files outside ingot.toml, *.md, LICENSE, src/, include/, tests/:"; printf '%s\n' "$stray" | sed 's/^/      /'
    else ok "layout: $(printf '%s\n' "$files" | grep -c .) files in src/, include/, tests/ and the top level"; fi
    printf '%s\n' "$files" | grep -qx LICENSE || bad "no LICENSE file"
    printf '%s\n' "$files" | grep -q '^src/' || { tany "$rows" build sources && bad "[build] sources, but no src/"; }

    # 3. bridges: declared <-> src/Bridge/<Name>/
    br_ok=1
    while IFS="$TAB" read -r key spec; do
        [ -d "$ROOT/src/Bridge/$(bridge_dir "$key")" ] || { bad "[bridges] $key: no src/Bridge/$(bridge_dir "$key")/"; br_ok=; }
    done < "$TMP/bridges"
    for d in "$ROOT"/src/Bridge/*/; do
        [ -d "$d" ] || continue
        b=$(basename "$d")
        cut -f1 "$TMP/bridges" | while IFS= read -r k; do [ "$(bridge_dir "$k")" = "$b" ] && echo y; done | grep -q y \
            || { bad "src/Bridge/$b/ is not declared in [bridges]"; br_ok=; }
    done
    bl=$(cut -f1 "$TMP/bridges" | tr '\n' ' '); bl=${bl% }
    [ -n "$br_ok" ] && ok "bridges: ${bl:-none}"

    # 4. targets: every file's slice is a declared target; each per-CPU source exists for every declared CPU
    printf '%s\n' "$files" | $AWK -f "$LIB/slices.awk" > "$TMP/myslices"
    t_ok=1
    while IFS="$TAB" read -r f cls; do
        case $cls in dev|shared) continue ;; none) bad "$f: its CPU/OS markers match no known target"; t_ok=; continue ;; esac
        hit=; for t in $cls; do contains "$TARGETS" "$t" && hit=1; done
        [ -n "$hit" ] || { bad "$f belongs to $cls, none of them declared in targets"; t_ok=; }
    done < "$TMP/myslices"
    archs=$(printf '%s\n' $TARGETS | sed 's/^[^-]*-//' | sort -u)
    for base in $(printf '%s\n' "$files" | grep -E '^src/.*\.(arm64|x86_64|riscv64)\.s$' | sed -E 's/\.(arm64|x86_64|riscv64)\.s$//' | sort -u); do
        osok=; case $(basename "$base") in Linux|Darwin|Windows|Freebsd) osok=1 ;; esac
        for a in $archs; do
            if [ -n "$osok" ]; then
                o=$(basename "$base" | tr '[:upper:]' '[:lower:]'); contains "$TARGETS" "$o-$a" || continue
            fi
            printf '%s\n' "$files" | grep -qx "$base.$a.s" || { bad "$base.$a.s is missing (targets include $a; every CPU is hand-written)"; t_ok=; }
        done
    done
    [ -n "$t_ok" ] && ok "targets: every file belongs to a declared target; every CPU has its sources"

    # 5. capabilities: raw system calls only with "platform"
    if ! tarr "$rows" "" capabilities | grep -qx platform; then
        sc=$(printf '%s\n' "$files" | grep -E '^src/.*\.s$' | while IFS= read -r f; do
                 grep -nE '^[[:space:]]*([A-Za-z0-9_.]+:[[:space:]]*)?(syscall|svc)([[:space:]]|$)' "$ROOT/$f" | sed "s|^|$f:|"; done)
        if [ -n "$sc" ]; then bad "raw system calls without capabilities = [\"platform\"]:"; printf '%s\n' "$sc" | head -5 | sed 's/^/      /'
        else ok "capabilities: no raw system calls"; fi
    else ok "capabilities: platform (raw system calls allowed)"; fi

    # 6. the build: assemble for each declared target this machine can, read the symbols
    if [ ! -f "$VENDOR/autoload.mk" ]; then
        bad "build: vendor/ is empty — run \`ingot install\` (it installs [require] and [require-dev])"
    else
        cabi=
        if read_lock && lock_packages | grep -qx ingot/core; then cabi=$(lget ingot/core abi); fi
        if [ -n "$cabi" ] && [ "$cabi" != "$abi" ]; then bad "abi: $abi, but the installed ingot/core is abi $cabi"
        elif [ -n "$cabi" ]; then ok "abi: $abi, as ingot/core"; fi
        prefix=$(symbol_prefix "$name" "$(tget "$rows" "" provides)")
        for t in $TARGETS; do
            os=${t%-*} arch=${t#*-}
            margs=$(test_make_args "$os")
            if [ -z "$margs" ]; then
                # the assembler ingot.mk would use: clang (darwin), as, or the cross as
                host="$(uname -s | tr '[:upper:]' '[:lower:]')-$(uname -m | sed -e 's/^aarch64$/arm64/' -e 's/^amd64$/x86_64/')"
                if [ "$os" = darwin ]; then tool=clang
                elif [ "$t" = "$host" ]; then tool=as
                elif [ "$arch" = arm64 ]; then tool=aarch64-linux-gnu-as
                else tool=x86_64-linux-gnu-as; fi
                if [ "$os" = darwin ] && [ "$(uname -s)" != Darwin ]; then
                    warn "build $t: needs macOS (clang) — skipped"; continue
                fi
                command -v "$tool" >/dev/null 2>&1 || { warn "build $t: no $tool here — skipped"; continue; }
            fi
            # only this package's own objects (src/, its active bridges)
            objs=$(cd "$ROOT" && make -s -f "$VENDOR_REL/ingot.mk" OS="$os" ARCH="$arch" APP_DIRS= objects-list $margs 2>/dev/null \
                   | tr ' ' '\n' | grep "^build/$t/\./src/" || true)
            if ! out=$(cd "$ROOT" && make -s -f "$VENDOR_REL/ingot.mk" OS="$os" ARCH="$arch" APP_DIRS= $margs $objs 2>&1); then
                bad "build $t:"; printf '%s\n' "$out" | grep -v '^make' | head -8 | sed 's/^/      /'; continue
            fi
            NM=nm; case $os in darwin) command -v llvm-nm >/dev/null 2>&1 && NM=llvm-nm ;; esac
            exc=; [ -f "$ROOT/prefix-exceptions.txt" ] && exc=$(sed -e 's/#.*//' "$ROOT/prefix-exceptions.txt" | awk 'NF { print $1 }')
            badsyms=$(find "$ROOT/build/$t/src" -name '*.o' 2>/dev/null | while IFS= read -r o; do
                          $NM -g --defined-only "$o" 2>/dev/null | $AWK 'NF == 3 { print $3 }'; done | sort -u \
                      | $AWK -v p="$prefix" -v exc=" $(printf '%s' "$exc" | tr '\n' ' ') " 'index($0, p) != 1 && !index(exc, " " $0 " ")')
            nobj=$(find "$ROOT/build/$t/src" -name '*.o' 2>/dev/null | wc -l | tr -d ' ')
            if [ -n "$badsyms" ]; then bad "symbols ($t): globals without the prefix $prefix:"; printf '%s\n' "$badsyms" | head -10 | sed 's/^/      /'
            else ok "build $t: $nobj objects; every global symbol starts with $prefix"; fi
        done
    fi
    [ $fails = 0 ] || die "package:check: $fails problem(s)"
    step "package:check passed"
}

# --- ingot test -------------------------------------------------------------
# A package's tests, the same way in every package (PACKAGES.md, "The
# manifest", [test]):
#   1. the test host: when ingot/foundation is installed (it has the entry
#      point; usually from [require-dev]), vendor/ingot.mk builds the package
#      plus its dependencies into bin/ingot-<target> — BIN
#   2. tinker cases: every tests/cases/<case>.php, one PHP expression per line,
#      through `BIN tinker --execute=<line>`, compared byte for byte with
#      tests/expected/tinker-<case>.txt (case files: `//` comments, `<?php`,
#      blank lines skipped). With [test] fixtures = "<dir>", each case runs on
#      a fresh copy of <dir>/<name>.sql built by sqlite3 ($SQLITE3, else the one
#      on PATH), <name> from a `// fixture: <name>` line (default blog); its
#      path prints as <db>
#      ([test] app = "<dir>": a fixture application — app/, routes/,
#      database/ — linked into the host, e.g. Blade's component classes)
#   3. [test] run: the package's own suite (a shell command, run in the
#      package root) with BIN, RUNNER, OS, ARCH and TARGET in its environment
# [test.env] sets the environment of both (the oracle's: TEST_NOW, TZ …).
# The target: OS= / ARCH= (default this machine); RUNNER= (default qemu for a
# foreign CPU). Arguments: tinker:<case> selects tinker cases, anything else
# goes to the [test] run command (and skips the cases).
test_case_lines() {
    sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
        -e '/^$/d' -e '/^<?php/d' -e '/^\/\//d' -e '/^#/d' -e '/^--/d' "$1"
}

test_cases() {    # test_cases <selected case names or empty> → returns 1 on a failure
    want_cases=$1
    fixdir=$(tget "$ROOTROWS" test fixtures)
    pass=0 fail=0 pending=0 failed=
    if [ -n "$fixdir" ]; then
        sq=${SQLITE3:-$(command -v sqlite3 2>/dev/null)}
        [ -n "$sq" ] || die "[test] fixtures needs a sqlite3 CLI (set SQLITE3= or put one on PATH)"
        mkdir -p "$TMP/fixtures"
    fi
    for f in "$ROOT"/tests/cases/*.php; do
        [ -f "$f" ] || continue
        c=$(basename "$f" .php)
        [ -z "$want_cases" ] || contains "$want_cases" "$c" || continue
        db=$TMP/case.sqlite
        rm -f "$db"
        if [ -n "$fixdir" ]; then
            fx=$(sed -n 's#^[[:space:]]*//[[:space:]]*fixture:[[:space:]]*\([A-Za-z0-9_-]*\).*#\1#p' "$f" | head -1)
            fx=${fx:-blog}
            if [ ! -f "$TMP/fixtures/$fx.sqlite" ]; then
                [ -f "$ROOT/$fixdir/$fx.sql" ] || die "tinker:$c: no fixture $fixdir/$fx.sql"
                "$sq" "$TMP/fixtures/$fx.sqlite" < "$ROOT/$fixdir/$fx.sql" > /dev/null || die "tinker:$c: sqlite3 could not build $fx"
            fi
            cp "$TMP/fixtures/$fx.sqlite" "$db"
        fi
        out=$TMP/case.out err=$TMP/case.err
        : > "$out.raw"; : > "$err"
        test_case_lines "$f" > "$TMP/case.lines"
        while IFS= read -r line; do
            if [ -n "$fixdir" ]; then
                DB_DATABASE=$db $RUNNER "$BIN" tinker --execute="$line" >> "$out.raw" 2>>"$err" < /dev/null || printf '\n' >> "$out.raw"
            else
                $RUNNER "$BIN" tinker --execute="$line" >> "$out.raw" 2>>"$err" < /dev/null || printf '\n' >> "$out.raw"
            fi
        done < "$TMP/case.lines"
        A=$db B=$(printf '%s' "$db" | sed 's#/#\\/#g') $AWK '{
            n = split(ENVIRON["A"] "\n" ENVIRON["B"], pat, "\n")
            for (k = 1; k <= n; k++)
                while ((i = index($0, pat[k])) > 0)
                    $0 = substr($0, 1, i - 1) "<db>" substr($0, i + length(pat[k]))
            print }' "$out.raw" > "$out"
        if grep -q 'not implemented yet' "$err"; then
            pending=$((pending + 1)); printf '  %s…%s tinker:%s (pending)\n' "$c_warn" "$c_off" "$c"; continue
        fi
        want=$ROOT/tests/expected/tinker-$c.txt
        if [ ! -f "$want" ]; then
            fail=$((fail + 1)); failed="$failed tinker:$c"; printf '  %s?%s tinker:%s (no golden tests/expected/tinker-%s.txt)\n' "$c_warn" "$c_off" "$c" "$c"
        elif cmp -s "$want" "$out"; then
            pass=$((pass + 1)); printf '  %s✓%s tinker:%s\n' "$c_ok" "$c_off" "$c"
        else
            fail=$((fail + 1)); failed="$failed tinker:$c"; printf '  %s✗%s tinker:%s\n' "$c_err" "$c_off" "$c"
            if [ -n "${VERBOSE:-}" ]; then diff "$want" "$out" | head -20 | sed 's/^/      /'; head -5 "$err" | sed 's/^/      stderr: /'; fi
        fi
    done
    echo
    echo "  $pass passed, $pending pending, $fail failed  (tinker cases, $TARGET)"
    [ -n "$failed" ] && echo "  failed:$failed"
    [ "$fail" -eq 0 ]
}

cmd_test() {
    load_root
    [ -f "$VENDOR/autoload.mk" ] || die "vendor/ is empty — run \`ingot install\` first (it installs [require-dev] too)"
    host_os=$(uname -s | tr '[:upper:]' '[:lower:]')
    host_arch=$(uname -m | sed -e 's/^aarch64$/arm64/' -e 's/^amd64$/x86_64/')
    explicit=${OS:-}${ARCH:-}
    OS=${OS:-$host_os} ARCH=${ARCH:-$host_arch}
    TARGET=$OS-$ARCH
    if ! contains "$TARGETS" "$TARGET"; then
        [ -n "$explicit" ] && die "test: $TARGET is not one of this package's targets ($TARGETS)"
        info "no tests on this machine: the package's targets are $TARGETS, this is $TARGET (ingot package:check still builds them)"
        return 0
    fi
    if [ -z "${RUNNER+x}" ]; then
        RUNNER=
        if [ "$ARCH" != "$host_arch" ]; then
            q=$(printf '%s' "$ARCH" | sed 's/^arm64$/aarch64/')
            RUNNER=$(command -v "qemu-$q-static" 2>/dev/null || command -v "qemu-$q" 2>/dev/null) \
                || die "test: $TARGET on a $host_arch machine needs RUNNER= (e.g. qemu-$q)"
        fi
    fi
    export OS ARCH TARGET RUNNER
    want_cases= run_args= sel=
    for a in "$@"; do
        sel=1
        case $a in tinker:*) want_cases="$want_cases ${a#tinker:}" ;; *) run_args="$run_args $a" ;; esac
    done
    # [test.env]
    tmap "$ROOTROWS" test.env > "$TMP/test.env"
    while IFS="$TAB" read -r k v; do
        printf '%s' "$k" | grep -Eq '^[A-Za-z_][A-Za-z0-9_]*$' || die "[test.env] $k is not a variable name"
        export "$k=$v"
    done < "$TMP/test.env"
    ulimit -c 0 2>/dev/null || true
    # 1. the test host
    BIN=
    has_host=
    if [ "$ROOTNAME" = ingot/foundation ]; then has_host=1
    elif read_lock && lock_packages | grep -qx ingot/foundation; then has_host=1; fi
    if [ -n "$has_host" ]; then
        # [test] app = "<dir>": a fixture application linked into the host
        # (its app/, routes/, database/), else none
        tapp=$(tget "$ROOTROWS" test app)
        if [ -n "$tapp" ]; then
            [ -d "$ROOT/$tapp" ] || die "[test] app: no directory $tapp"
            appargs="APP_ROOT=$tapp"
        else
            appargs="APP_DIRS="
        fi
        step "Building the test host for $TARGET"
        (cd "$ROOT" && make -s -f "$VENDOR_REL/ingot.mk" OS="$OS" ARCH="$ARCH" "$appargs" $(test_make_args "$OS") > "$TMP/host.log" 2>&1) \
            || { sed 's/^/      /' "$TMP/host.log" | tail -15; die "test: the test host does not build"; }
        BIN=$ROOT/$(cd "$ROOT" && make -s -f "$VENDOR_REL/ingot.mk" OS="$OS" ARCH="$ARCH" bin-path)
    fi
    export BIN
    fails=0 ran=
    # 2. tinker cases
    if [ -d "$ROOT/tests/cases" ] && { [ -z "$sel" ] || [ -n "$want_cases" ]; }; then
        [ -n "$BIN" ] || die "tests/cases needs a test host: add \"ingot/foundation\" to [require-dev]"
        step "tinker cases"
        test_cases "$want_cases" || fails=$((fails + 1))
        ran=1
    fi
    # 3. [test] run
    run=$(tget "$ROOTROWS" test run)
    if [ -n "$run" ] && { [ -z "$sel" ] || [ -n "$run_args" ]; }; then
        step "$run$run_args"
        (cd "$ROOT" && eval "$run$run_args") || fails=$((fails + 1))
        ran=1
    fi
    [ -n "$ran" ] || { info "no tests (no tests/cases/, no [test] run)"; return 0; }
    [ $fails = 0 ] || die "test: failures (above)"
    step "tests passed ($TARGET)"
}

# extra make arguments for a target OS: INGOT_MAKE_ARGS_<os> (e.g. darwin
# without Xcode: AS=… LD=… wrappers), else CHECK_MAKE_ARGS
test_make_args() {
    eval "v=\${INGOT_MAKE_ARGS_$1:-}"
    if [ -n "$v" ]; then printf '%s' "$v"; else printf '%s' "${CHECK_MAKE_ARGS:-}"; fi
}

# the global-symbol prefix of a package: _<name>_ (first-party), _<vendor>_<name>_ (others),
# _platform_ for platform packages; - becomes _
symbol_prefix() {
    if [ "$2" = ingot/platform ]; then echo _platform_; return; fi
    v=${1%%/*} n=${1#*/}
    if [ "$v" = ingot ]; then printf '_%s_\n' "$n" | tr '-' '_'; else printf '_%s_%s_\n' "$v" "$n" | tr '-' '_'; fi
}

usage() {
    cat <<EOF
Ingot package manager $INGOT_VERSION

Usage: ingot [options] <command> [arguments]

Commands:
  install                 install exactly what ingot.lock says (resolve and write it when there is none)
  update [<pkg>…]         re-resolve within the constraints (all packages, or only those named) and relock
  require <pkg> [<c>]     add a requirement to ingot.toml (default ^<latest>), resolve, install  (--dev: [require-dev])
  outdated                installed, newest compatible and newest version of every package
  why <pkg>               which packages require <pkg>
  targets [add|remove] <target>…   list or change the targets; only the needed slices are fetched
  package:check           in a package: manifest, layout, bridges, targets, capabilities, symbol prefix, abi
  test [tinker:<case>|<arg>…]  in a package: build the test host, run tests/cases and [test] run (OS= ARCH= RUNNER=)

Options:
  -d, --working-dir <dir> the project (default: the current directory)
  --no-dev                skip [require-dev]
  --prefer-source         full checkouts (tests included), not only the target slices
  --offline               use what is in vendor/, never the network
  -q, --quiet             less output
  -V, --version           the client's version
EOF
}

main() {
    ROOT=$(pwd)
    while [ $# -gt 0 ]; do
        case $1 in
            -d|--working-dir) [ $# -ge 2 ] || die "$1 needs a directory"; ROOT=$2; shift 2 ;;
            --working-dir=*) ROOT=${1#*=}; shift ;;
            --no-dev) NO_DEV=1; shift ;;
            --prefer-source) PREFER_SOURCE=1; shift ;;
            --offline) OFFLINE=1; shift ;;
            -q|--quiet) QUIET=1; shift ;;
            -V|--version) echo "ingot $INGOT_VERSION"; exit 0 ;;
            -h|--help|help) usage; exit 0 ;;
            -*) die "unknown option $1 (ingot help)" ;;
            *) break ;;
        esac
    done
    [ $# -gt 0 ] || { usage; exit 2; }
    ROOT=$(absdir "$ROOT") || die "no such directory"
    VENDOR_REL=vendor
    VENDOR=$ROOT/$VENDOR_REL
    CACHE=${INGOT_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ingot}
    TMP=$(mktemp -d "${TMPDIR:-/tmp}/ingot.XXXXXX") || die "mktemp failed"
    trap 'rm -rf "$TMP"' EXIT INT TERM
    : > "$TMP/created"
    cmd=$1; shift
    case $cmd in
        install) cmd_install "$@" ;;
        update) cmd_update "$@" ;;
        require) cmd_require "$@" ;;
        outdated) cmd_outdated "$@" ;;
        why) cmd_why "$@" ;;
        targets) cmd_targets "$@" ;;
        package:check) cmd_check "$@" ;;
        test) cmd_test "$@" ;;
        *) die "unknown command '$cmd' (ingot help)" ;;
    esac
}
