#!/bin/sh
# tests/e2e-framework.sh — the end-to-end proof for P1-1 (needs the Ingot
# workspace: ../framework, ../starter, ../docs, and the toolchain).
#
# For starter and docs: build the app the old way (framework.mk) and the new
# way (a scratch copy with an ingot.toml requiring ingot/framework, every
# package a [paths] override into ../framework/<Folder>, `ingot install`,
# vendor/ingot.mk) for linux-x86_64, linux-arm64 and darwin-arm64; the
# binaries' loadable sections must be byte-identical; then run the new
# binaries' smoke tests (x86-64 native, arm64 under qemu).
#
#   tests/e2e-framework.sh [out-dir]
# Environment: TC (toolchain, default ~/.cache/laravel-assembly-tc),
# QEMU (default: qemu-aarch64-static or qemu-aarch64 on PATH / in TC).
set -u
cd "$(dirname "$0")/.."
CLI=$(pwd -P)
WS=$(cd .. && pwd -P)
OUT=${1:-${TMPDIR:-/tmp}/ingot-e2e}
TC=${TC:-$HOME/.cache/laravel-assembly-tc}
export PATH="$TC/usr/bin:$PATH" LD_LIBRARY_PATH="$TC/usr/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
QEMU=${QEMU:-$(command -v qemu-aarch64-static || command -v qemu-aarch64 || true)}
OBJDUMP=$(command -v llvm-objdump) || { echo "e2e: llvm-objdump needed"; exit 2; }
rm -rf "$OUT"; mkdir -p "$OUT/tools"

# darwin-arm64 without Xcode: llvm-mc + ld64.lld behind clang's flags
cat > "$OUT/tools/darwin-as" <<'EOF'
#!/bin/sh
out=; set -- "$@" END; while [ "$1" != END ]; do case $1 in -arch) shift ;; -c) ;; *) out="$out '$1'" ;; esac; shift; done
eval exec llvm-mc -triple arm64-apple-macos13 -filetype=obj $out
EOF
cat > "$OUT/tools/darwin-ld" <<'EOF'
#!/bin/sh
out=; set -- "$@" END; while [ "$1" != END ]; do case $1 in -arch) shift ;; *) out="$out '$1'" ;; esac; shift; done
eval exec ld64.lld -arch arm64 -platform_version macos 13.0 13.0 -undefined dynamic_lookup $out
EOF
chmod +x "$OUT/tools/darwin-as" "$OUT/tools/darwin-ld"
DARWIN="AS=$OUT/tools/darwin-as LD=$OUT/tools/darwin-ld"

# the metapackage, as ingot-asm/framework will hold it after the split
META=$OUT/framework-meta; mkdir -p "$META"
{
    echo 'name        = "ingot/framework"'
    echo 'version     = "0.1.0"'
    echo 'description = "The Ingot framework: every package (a metapackage, no code)."'
    echo 'license     = "MIT"'
    echo 'abi         = 1'
    echo 'targets     = ["linux-x86_64", "linux-arm64", "darwin-arm64"]'
    echo
    echo '[require]'
    for m in "$WS"/framework/*/ingot.toml; do
        n=$(sed -n 's/^name *= *"\(.*\)".*/\1/p' "$m"); echo "\"$n\" = \"^0.1\""
    done
} > "$META/ingot.toml"

status=0
for app in starter docs; do
    echo "== $app"
    ref=$OUT/$app-ref new=$OUT/$app-new
    for d in "$ref" "$new"; do
        mkdir -p "$d"
        (cd "$WS/$app" && tar cf - --exclude=./bin --exclude=./build --exclude=./vendor --exclude=./.git --exclude=./static --exclude=./framework .) | (cd "$d" && tar xf -)
    done
    # new: ingot.toml + vendor/ingot.mk
    {
        echo 'targets = ["linux-x86_64", "linux-arm64", "darwin-arm64"]'
        echo; echo '[require]'; echo '"ingot/framework" = "^0.1"'
        echo; echo '[paths]'; echo "\"ingot/framework\" = \"$META\""
        for m in "$WS"/framework/*/ingot.toml; do
            n=$(sed -n 's/^name *= *"\(.*\)".*/\1/p' "$m"); echo "\"$n\" = \"$(dirname "$m")\""
        done
    } > "$new/ingot.toml"
    sed -e 's|^FRAMEWORK ?=.*||' -e '/^ifeq (\$(wildcard \$(FRAMEWORK)/,/^endif/d' -e 's|^include \$(FRAMEWORK)/framework.mk|include vendor/ingot.mk|' \
        "$WS/$app/Makefile" > "$new/Makefile"
    INGOT_CACHE=$OUT/cache sh "$CLI/bin/ingot" -q -d "$new" install || { echo "  install failed"; status=1; continue; }
    for t in linux-x86_64 linux-arm64 darwin-arm64; do
        os=${t%-*} arch=${t#*-}; extra=; [ "$os" = darwin ] && extra=$DARWIN
        (cd "$ref" && make -s FRAMEWORK="$WS/framework" OS=$os ARCH=$arch $extra >/dev/null 2>"$OUT/$app-ref-$t.err") || { echo "  $t: reference build failed"; cat "$OUT/$app-ref-$t.err"; status=1; continue; }
        (cd "$new" && make -s OS=$os ARCH=$arch $extra >/dev/null 2>"$OUT/$app-new-$t.err") || { echo "  $t: ingot.mk build failed"; cat "$OUT/$app-new-$t.err"; status=1; continue; }
        a=$ref/bin/ingot-$t b=$new/bin/ingot-$t
        "$OBJDUMP" -s "$a" | tail -n +3 > "$OUT/a.dump"; "$OBJDUMP" -s "$b" | tail -n +3 > "$OUT/b.dump"
        secs=$(grep -c '^Contents of section' "$OUT/b.dump")
        if cmp -s "$OUT/a.dump" "$OUT/b.dump"; then
            echo "  $t: identical — $secs loadable sections ($(wc -c < "$b" | tr -d ' ') bytes)"
        else
            echo "  $t: DIFFERENT"; diff "$OUT/a.dump" "$OUT/b.dump" | head -5; status=1
        fi
    done
    (cd "$new" && tests/smoke.sh bin/ingot-linux-x86_64 2>&1 | tail -1 | sed 's/^/  smoke x86-64: /')
    if [ -n "$QEMU" ]; then
        (cd "$new" && env RUNNER="$QEMU" OS=linux ARCH=arm64 tests/smoke.sh bin/ingot-linux-arm64 2>&1 | tail -1 | sed 's/^/  smoke arm64: /')
    fi
done
exit $status
