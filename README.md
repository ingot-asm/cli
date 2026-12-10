# ingot — the Ingot package manager

Installs [Ingot](https://github.com/ingot-asm) packages — hand-written assembly — into
`vendor/`, the way Composer installs PHP packages, and builds applications from them. A
POSIX shell script on top of `git` and `awk`: it runs before anything is assembled, on Linux
and macOS, with nothing else to install.

```sh
ingot require ingot/framework      # add it to ingot.toml, resolve, install, write ingot.lock
ingot install                      # exactly what ingot.lock says (CI, deploys)
make                               # vendor/ingot.mk builds bin/ingot-<os>-<arch>
```

The design (manifests, ABI, targets, bridges, publishing) is the framework's
[PACKAGES.md](https://github.com/ingot-asm/framework/blob/main/PACKAGES.md).

## Install

```sh
git clone https://github.com/ingot-asm/cli.git ~/.ingot
ln -s ~/.ingot/bin/ingot ~/.local/bin/ingot     # any directory on your PATH
```

Needs: `sh`, `git` 2.27+ (partial clone + sparse checkout), `awk`, `make`, and `sha256sum`,
`shasum` or `openssl`.

## Commands

| Command | Does |
|---|---|
| `ingot install` | install exactly what `ingot.lock` says; with no lock, resolve and write one. Refuses a lock that no longer matches `ingot.toml` |
| `ingot update [pkg…]` | re-resolve within the constraints — every package, or only those named (the others keep their locked versions) — and relock |
| `ingot require <pkg> [constraint]` | add to `[require]` (`--dev`: `[require-dev]`), default `^<latest>` (`^0.<minor>` below 1.0), resolve, install. A failure restores `ingot.toml` |
| `ingot outdated` | installed, newest compatible and newest version of each package |
| `ingot why <pkg>` | who requires it, and a path from the root |
| `ingot targets [add\|remove <target>…]` | list or change the targets; adding fetches only the new slices |
| `ingot package:check` | in a package: manifest, layout, bridges, targets, raw system calls, the build of each target this machine can assemble, the symbol prefix, the ABI |
| `ingot test [tinker:<case>…\|<arg>…]` | in a package: build the test host, run `tests/cases` against `tests/expected`, then `[test] run` (below) |

Options: `-d <dir>` (the project), `--no-dev`, `--prefer-source` (full checkouts with tests),
`--offline` (only what is in `vendor/`), `-q`.

## The manifest — `ingot.toml`

An application:

```toml
targets = ["darwin-arm64", "linux-x86_64"]   # develop on a Mac, deploy on Linux

[require]
"ingot/framework" = "^0.1"

[require-dev]                    # installed for this project only, never for its dependents
"ingot/testing" = "^0.1"

[paths]                          # local checkouts instead of releases (a symlink in vendor/)
"ingot/core" = "../framework/Core"

[repositories]                   # where a package lives (default: ingot/<name> -> github.com/ingot-asm/<name>)
"acme/widgets" = "https://example.com/acme/widgets.git"
```

A package adds `name`, `version`, `license`, `abi`, `capabilities`, `provides`, `[bridges]`,
`[build]` and `[test]` (PACKAGES.md, "The manifest"). Dependencies are `"name" = "constraint"`
or `"name" = { version = "constraint" }`.

**Constraints:** `^1.2` (below 2.0), `^0.1` (below 0.2 — a 0.x minor may break), `~1.2.3`
(below 1.3), `>=1.2 <2` or `>=1.2, <2`, `1.2.*`, `=1.2.3`, `*`, and `a || b`. A pre-release
is only chosen when a constraint names that version with a pre-release.

**Versions** are the repository's `vX.Y.Z` tags. A release is immutable: a tag that moves
after it was installed is refused.

## The lock — `ingot.lock`

Written by `install`, `update`, `require` and `targets`; commit it. Per package: `version`,
`source` and `commit` (or `path`), `abi`, `dev`, `requires`, and one sha256 per **slice** —
`hash-shared` and one `hash-<target>` per application target — computed over the slice's
files (`sha256  path` lines, sorted, hashed). `install` recomputes them and refuses a
mismatch. `manifest-hash` ties the lock to `ingot.toml`.

## Resolution

Highest version first (the locked one first on `update`), depth first, backtracking on a
conflict. Rules: every constraint holds; **one abi** across the graph; a package supports
every application target unless it `provides` a virtual package; every virtual package
required is provided for every target. `ingot/platform` is virtual: when something needs it
and nothing provides it, `ingot/platform-<os>` is added for each target OS. A package's own
`[require-dev]` (its test host) may require the package itself — the project satisfies it.

## Target-only fetching

Each package is a blobless clone (`--filter=blob:none`) with a sparse checkout of exactly its
shared files and the slices of the application's targets — the other CPUs' files are never
downloaded. A file's slice comes from its path: `Foo.<arch>.s` and `arch/<arch>/` (a CPU),
`os/<os>/` and `<Os>.<…>` (an OS); `tests/` and `.github/` only with `--prefer-source`.
`ingot targets add` fetches only what the new target needs.

## Building — `vendor/ingot.mk`

`install` writes `vendor/autoload.mk` (the packages, dependencies first; each target's
platform package; the active bridges), merges the packages' per-thread state into
`vendor/.ingot/include/tvars.inc`, and copies `vendor/ingot.mk`. An application's Makefile:

```make
include vendor/ingot.mk

test: $(BIN)
	tests/smoke.sh $(BIN)
```

`make [OS=linux ARCH=arm64]` builds `bin/ingot-<target>`; `bin-path`, `sources`, `packages`,
`objects` and `clean` are there too. Inside a package, the same file builds its **test
host**: the package plus its `[require]` and `[require-dev]`.

A **bridge** — `[bridges] view = "ingot/view ^0.1"`, code in `src/Bridge/View/` — is built
only when the other package is installed.

## `ingot test` — a package's tests

The same steps in every package (after `ingot install`, which installs `[require-dev]`):

1. **The test host.** When `ingot/foundation` is installed (usually from `[require-dev]`;
   it has the entry point), `vendor/ingot.mk` builds the package with everything it requires
   into `bin/ingot-<target>`: `BIN`. `[test] app = "tests/app"` links a fixture application
   (its `app/`, `routes/`, `database/`) into it.
2. **Tinker cases.** Each `tests/cases/<case>.php` holds one PHP expression per line (`//`
   comments, `<?php` and blank lines skipped); each line runs as `BIN tinker --execute=<line>`
   and the output must equal `tests/expected/tinker-<case>.txt` byte for byte (goldens real
   PHP produced). With `[test] fixtures = "tests/fixtures"`, each case gets a fresh copy of
   `<name>.sql` built by `sqlite3` (`$SQLITE3`, else the one on `PATH`; `// fixture: <name>`,
   default `blog`) as `DB_DATABASE`, printed as `<db>`. "not implemented yet" counts as pending.
3. **`[test] run`**, a shell command in the package root, with `BIN`, `RUNNER`, `OS`, `ARCH`
   and `TARGET` in its environment (View: `tests/blade/run.sh`; Sqlite: `tests/run.sh`; Math
   and Dotenv: `tests/raw.sh`, which need no host).

`[test.env]` sets the environment of both (e.g. `TEST_NOW`, `TZ`). The target: `OS=` and
`ARCH=` (default this machine; a package without this machine's target has nothing to run
here); `RUNNER=` (default `qemu-<cpu>` for another CPU). Arguments: `tinker:<case>` runs only
those cases; anything else is passed to `[test] run`. `INGOT_MAKE_ARGS_<os>` adds make
arguments for one OS (e.g. `AS=`/`LD=` wrappers for darwin without Xcode; `package:check`
uses them too). `VERBOSE=1` shows a diff for each failure.

```toml
[require-dev]
"ingot/foundation" = "^0.1"

[test]
fixtures = "tests/fixtures"
run      = "tests/run.sh"

[test.env]
TEST_NOW = "2025-01-15 10:30:00"
TZ       = "UTC"
```

## Tests (of the client)

```sh
tests/run.sh                                  # offline: fixture packages in temporary git repositories
SHELL_UNDER_TEST=dash AWK=mawk tests/run.sh   # under other shells and awks
tests/e2e-framework.sh                        # in the Ingot workspace: starter and docs built through
                                              # the client are byte-identical to framework.mk builds
```

## License

MIT — see [LICENSE](LICENSE).
