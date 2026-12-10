# lib/slices.awk — which target slice each file of a package belongs to
# (PACKAGES.md, "Target-only fetching"). Input: one path per line, relative to
# the package root. Output: "<path> \t <class>", class one of
#
#   dev       tests/ and .github/ — fetched only with --prefer-source, never hashed
#   shared    no CPU or OS marker: every target needs it
#   <t> …     the targets (space separated, from the known list) it belongs to
#   none      it has markers, but no known target matches them
#
# Markers: a CPU — Foo.<arch>.s, a path segment arch/<arch>/; an OS — a path
# segment os/<os>/, a file named <Os>.<…> (Linux.x86_64.s, Darwin.arm64.s).
# CPUs: arm64 x86_64 riscv64. OSes: linux darwin windows freebsd.

BEGIN {
    FS = "\t"
    ntargets = split("linux-x86_64 linux-arm64 linux-riscv64 darwin-arm64 darwin-x86_64 windows-x86_64 windows-arm64 freebsd-x86_64 freebsd-arm64", known, " ")
    archre = "^(arm64|x86_64|riscv64)$"
    osre = "^(linux|darwin|windows|freebsd)$"
}

{
    path = $1
    if (path ~ /^(tests|\.github)\//) { print path "\tdev"; next }
    arch = ""; os = ""
    n = split(path, seg, "/")
    base = seg[n]
    if (match(base, /\.(arm64|x86_64|riscv64)\.s$/)) { a = substr(base, RSTART + 1, RLENGTH - 3); arch = a }
    for (i = 1; i < n; i++) {
        if (seg[i] == "arch" && i + 1 < n + 1 && seg[i + 1] ~ archre && i + 1 < n) arch = seg[i + 1]
        if (seg[i] == "os" && seg[i + 1] ~ osre && i + 1 < n) os = seg[i + 1]
    }
    lb = tolower(base); sub(/\..*$/, "", lb)
    if (lb ~ osre && base ~ /^[A-Z]/) os = lb
    if (arch == "" && os == "") { print path "\tshared"; next }
    out = ""
    for (k = 1; k <= ntargets; k++) {
        split(known[k], to, "-")
        if (os != "" && to[1] != os) continue
        if (arch != "" && to[2] != arch) continue
        out = out (out == "" ? "" : " ") known[k]
    }
    print path "\t" (out == "" ? "none" : out)
}
