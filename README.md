# Percona Valkey on Wolfi

Builds Percona's Valkey 9.1.3 offering from source as Wolfi apk packages (melange) and assembles container images
from them (apko), the way `percona-server-wolfi` and `percona-server-mongodb-wolfi` do for MySQL and MongoDB. The
recipes follow Percona's packaging (`percona/valkey-packaging`, branch `9.1.3`, pinned by commit): the rpm specs'
flags, patches and file layout, and the `docker/` entrypoints. Not an official Percona image. Proof of concept, amd64
only.

**Status: prepared, not built yet.** The recipes compile (`melange compile`), the image configs resolve
(`apko show-config`), the tooling tests and the linters pass; no package or image has been built and no image test
has run. `deviations.md` marks what the first build has to confirm.

| Image | What it is |
|---|---|
| `percona-valkey:9.1` / `:9.1.3` | Drop-in replacement for the official `percona/valkey:9.1.x` (UBI 9): `valkey-server`, `valkey-sentinel`, the tools, the same `/usr/local/bin/docker-entrypoint.sh` (`VALKEY_PASSWORD`, `VALKEY_MAXMEMORY`, `VALKEY_BIND`, the drop from root), user `valkey` 998:998, `/data`, the `/etc/valkey` layout of the rpm. |
| `percona-valkey-bundle:9.1` / `:9.1.3` | Drop-in replacement for the official `percona/valkey-bundle:9.1.x`: the above plus the json, bloom, search, ldap and audit modules and `bundle-docker-entrypoint.sh`, which loads them all. |
| `percona-valkey:9.1-distroless` / `:9.1.3-distroless` | An addition: the server and tools without a shell, a package manager or an entrypoint script (ENTRYPOINT `valkey-server`). |

## Layout

One directory per Valkey series holds everything that is specific to it; the tooling is shared:

| Path | What |
|---|---|
| `series/<series>/versions.yaml` | every pin of the series (tags, commits, commit times, the official image digests) |
| `series/<series>/packages/` | the melange recipes |
| `series/<series>/images/` | the apko image templates and their committed lock files |
| `series/<series>/vex/` | the OpenVEX statements of the CVE gate |
| `series/<series>/deviations.md` | the differences from the official images |
| `scripts/`, `mk/`, `tests/`, `jenkins/`, `versions/tools.yaml` | shared tooling |
| `out/<series>/` | build output (apk repo, images, results, logs); `out/cache` and `out/tools` are shared |

`SERIES` (default `9.1`) chooses the series for every `make` target and script.

Packages (`series/<series>/packages/`, built in this order): `percona-valkey` (server; subpackages `-sentinel`, `-tools`, `-devel`,
`-compat-redis`, `-compat-redis-devel`), `percona-valkey-docker-scripts` (and `-bundle`), `percona-valkey-json`,
`-bloom`, `-ldap`, `-audit`, `-search`, and the `percona-valkey-bundle` meta package.

## Usage

    KEY_DIR=$HOME/.config/valkey-wolfi-dev make keys       # once, dev keys (release keys: make keys)
    make tools-pull
    make SERIES=9.1 packages registry-up images          # local registry on 127.0.0.1:5003, shared by the series
    make SERIES=9.1 test-valkey test-bundle scan sign verify-sign
    SERIES=9.1 scripts/build.sh -n                       # incremental plan
    make SERIES=9.1 all                                  # everything, as the release job
    make test-unit lint lint-recipes                     # tooling tests, shellcheck, melange compile + apko show-config

The tooling (melange/apko wrappers, reproducibility checks, CVE gate, signing, the Jenkins jobs in `jenkins/`) is
copied from `percona-server-mongodb-wolfi`, which took it from `percona-server-wolfi`; that repository's
`docs/BUILD-HOST.md` describes it. Differences from the official images: `series/<series>/deviations.md`.
