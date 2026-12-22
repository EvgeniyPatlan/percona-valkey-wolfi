# Jenkins jobs

Two pipeline jobs, laid out like [Percona-Lab/jenkins-pipelines](https://github.com/Percona-Lab/jenkins-pipelines)
(a Jenkins Job Builder definition `<job>.yml` next to its declarative pipeline `<job>.groovy`), so they can move there
unchanged except for the SCM URL. The jobs only drive the repo's own `make` targets and scripts: every gate
(reproducibility, image suites, CVE gate, cosign verify) is the same as on a build host.

| Job | Trigger | Runs | Publishes |
|---|---|---|---|
| `valkey-wolfi-release` | by hand, one `SERIES` per run | `RELEASE=1 make all`, then `jenkins/scripts/publish.sh` | only with `PUBLISH`: `docker.io/<DOCKER_ORG>/<repo>:<tag>-wolfi` |
| `valkey-wolfi-incremental` | GitHub push to `main` | `scripts/build.sh` for every series (`jenkins/scripts/series.sh`), then the suites, CVE gate and signing of the images it rebuilt | `docker.io/perconalab/<repo>:<tag>-wolfi-ci` (and `<full version>-<build number>-wolfi-ci`) |

The newest series (`image_latest: "true"` in its `versions.yaml`, now 9.2) also publishes `latest-wolfi` and
`latest-distroless-wolfi` (`latest-wolfi-ci` from the incremental job); 9.1 does not move them.

`<repo>` is one of the existing Docker Hub repositories (`hub_repo` in `jenkins/scripts/lib.sh`): `valkey` for the
server and the distroless image (told apart by its `-distroless` tags), `valkey-bundle` for the bundle; the same names
in `perconalab` and `percona`. The images are built and tested under their local names (`percona-valkey`,
`percona-valkey-bundle` in the build registry). The VEX documents name each image both ways, as grype (the CVE gate,
on the local image) and trivy (`scan-published.sh`, on the pushed one) each match the repository they scan.

Every published tag ends in `-wolfi` (`publish.sh` refuses any other suffix), so the official images' tags are never
written. Images keep their digest on the way to Docker Hub (`oras copy -r` copies the image with its cosign signature
and SBOM attestation bundles); `publish.sh` verifies the local image before the copy and the pushed one after it:

    cosign verify --key keys/cosign.pub --insecure-ignore-tlog docker.io/percona/valkey:9.1.3-wolfi
    cosign verify-attestation --type spdxjson --key keys/cosign.pub --insecure-ignore-tlog docker.io/percona/valkey:9.1.3-wolfi

(The `-wolfi-ci` images verify with the CI public key instead; nothing is uploaded to the public Rekor log.)

## Hetzner: `hetzner-valkey-wolfi`

The release job in use lives in [Percona-Lab/jenkins-pipelines](https://github.com/Percona-Lab/jenkins-pipelines),
branch `hetzner`, as `rel/jenkins/valkey-wolfi.{yml,groovy}`: the release job above in the Hetzner conventions (`CLOUD`
choice, `lib@hetzner`, `#releases-ci`), without the S3 caches, and with a promotion to `percona` behind an approval:

1. Build agent: `RELEASE=1 make all`, then `publish.sh perconalab -wolfi`, then `scan-published.sh` on the list
   `publish.sh` wrote (`out/<series>/results/published-perconalab.tsv`): trivy on the pushed digests with the
   series' VEX documents, at `TRIVY_SEVERITY` (default every severity). Any finding fails the build.
2. Approval, holding no agent: `input` limited to `APPROVERS` (empty: anyone who can build the job), aborted after
   `APPROVAL_HOURS`; the images then stay in `perconalab` only.
3. `promote.sh <list> percona`: the same digests under the same `-wolfi` tags from `perconalab` to `percona` with
   `oras copy -r` (signatures and SBOM attestations included), verified with cosign before and after. Nothing is
   rebuilt, so what was scanned is what is released.

It needs the release credentials of the table below (not the CI or AWS ones) and `hub.docker.com`.

### CVE watch: `hetzner-valkey-wolfi-cve-watch`

A daily job (`rel/jenkins/valkey-wolfi-cve-watch.{yml,groovy}`, same branch) that keeps the released images from
going stale behind their lock files:

1. `jenkins/scripts/cve-watch.sh percona` resolves the moving tags of every series (`<series>-wolfi`,
   `<series>-distroless-wolfi`, the bundle's `<series>-wolfi`) and scans those digests with grype and trivy, at every
   severity, with the series' VEX documents. The images are public, so it needs no registry login. A series not
   released yet is skipped; nothing scanned at all, or a registry error, fails the job. Each finding is sorted
   (`cve-classify.py`, then `relock-check.py` against the Wolfi index and the committed lock files):

   | Action | Meaning | What happens |
   |---|---|---|
   | relock | the fixed version of a Wolfi package is in the index | an automatic relock (below) |
   | pending | fixed upstream, not in the Wolfi index yet | nothing: a relock would change no lock file |
   | release | `main`'s lock files already have another version than the published image | Slack (red): release `main` |
   | source | the fix is in one of our own `percona-valkey*` packages or a module compiled into a binary | Slack: a version or source change |
   | nofix | no fixed version is known | Slack: wait, or a VEX statement |

   The reports and `watch-findings.tsv` are archived; a summary goes to `#releases-ci`.
2. For a series with a relock finding, unless `relock-pr.sh open` finds an automatic relock PR of that series open
   (from a branch of this repository; a fork's branch of the same name does not count), it starts
   `hetzner-valkey-wolfi` with `AUTO_RELOCK`.
3. That build re-resolves the lock files. When a package version moved, `relock-handoff.sh create` hands them over:
   Jenkins has no GitHub credentials, so the relock commit (only the changed lock files; fixed author, date and
   message, so it gets the same hash wherever it is made) goes as the OCI artifact
   `perconalab/valkey:relock-<series>-<stamp>-locks`: `relock.json` (series, stamp, base and relock commit, message,
   sha256 of each file), `relock.bundle` (its cosign signature with the release key) and the changed lock files. These
   tags live in `perconalab` only; nothing promotes them to `percona`. The build then queues a release build of the
   base commit with `RELOCK_ARTIFACT` set to the artifact by digest: `relock-handoff.sh apply` verifies the signature
   with `keys/cosign.pub` of the checkout, checks every field and file, and checks out the relock commit (the hash
   must be the recorded one); then build, gates, push to `perconalab`, trivy, then `verify-relock.sh perconalab
   <series>` (the watch on the new images: any finding whose fixed Wolfi package is in the index fails the build,
   named with its package and versions, so only a relock that removed its findings reaches the approval), then the
   approval before `percona` as usual. The check reads the Wolfi index of that moment: when Wolfi published another
   fix after the relock, it fails too; the next day's watch then starts the next relock. The rebuilt images keep
   their version tags (`9.2.2-wolfi` moves to the new digest). When no package version moved, nothing is pushed and
   Slack says so.
4. The GitHub Action `.github/workflows/relock-pr.yaml` (hourly, or by hand), with its own `GITHUB_TOKEN` like the
   other Percona-Lab repositories' automation: `relock-handoff.sh pr` takes every `relock-*-locks` tag whose git tag
   `relock-<series>-<stamp>` is not on GitHub yet, checks that its base is on `main`, applies it like the release
   build (so the PR's commit is the very one that was built), pushes branch `auto/relock-<series>-<stamp>` and tag
   `relock-<series>-<stamp>` (the tag marks the artifact done) and opens a PR into `main` listing the package
   versions that moved. Before anything is pulled, the artifact's OCI manifest must show the relock type and a few
   small, plainly named files; the pull is by that manifest's digest. The tag goes last, after the PR (if the PR
   cannot be opened, the branch is deleted again; a PR this repository's branch already has, of the same commit, is
   completed with the tag; a fork's PR from a branch of that name does not count). At most 5 artifacts a run
   (`RELOCK_MAX_PER_RUN`). An artifact that fails its checks for good (type,
   signature, files, a base not on `main`) gets the git tag `relock-<series>-<stamp>-rejected` and is not tried
   again, so the next watch can start a new relock; one that cannot be read now (registry, a tool container that
   cannot run) is retried the next hour. Either
   fails that run (red in the Actions tab) without holding back the others. The `-locks` tags stay in
   `perconalab/valkey`: delete old ones by hand from time to time (Docker Hub, Tags).

Merge (or close) the relock PR once its release build is through: while it is open the watch starts no other relock
of that series, and after 2 days its Slack message turns red. Lock changes reach `perconalab` without a review; the
approval before `percona` is the human check, so set `APPROVERS` on the release job.

Credentials: the watch needs none; `AUTO_RELOCK` and the release build of an artifact use the release ones
(`hub.docker.com`, the cosign key) and no GitHub token. The repository settings the Action needs: Actions may
create pull requests (Settings, Actions, General, "Allow GitHub Actions to create and approve pull requests"), and
`main` is protected (a PR required, admins included), so nothing but a merged PR changes it. A PR opened with
the Action's `GITHUB_TOKEN` starts no other workflow: a required status check on `main` would never pass on it.
GitHub pauses
scheduled workflows of a public repository after 60 days without activity: re-enable it in the Actions tab then.

## Setup

1. **Agent**: an EC2 cloud template (spot) with the label `valkey-wolfi-x64` (each job's `AGENT_LABEL` parameter):
   x86_64, Docker that can run `--privileged` containers (melange), 200 GB disk, 16+ vCPU and 32 GB RAM for the
   release build (valkey-search, which compiles gRPC, Protobuf, Abseil and ICU, is the largest package), `make`, `git`, `curl`, `python3`. Every other tool runs as a digest-pinned container
   (`versions/tools.yaml`, `jenkins/tools.yaml`). A spot interruption fails the run; re-run it (the caches make the
   second attempt faster).
2. **Release keys**, once: `make keys` on a trusted machine, commit `keys/valkey-wolfi.rsa.pub` and `keys/cosign.pub`, then
   store the private halves as credentials and keep an offline backup.
3. **CI keys**, once: `KEY_DIR=$HOME/valkey-wolfi-ci-keys make keys` (any dir outside the repo; the apk key is named
   `valkey-wolfi-dev`, nothing is committed), store them as credentials, then delete the dir.
4. **Credentials**:

   | ID | Kind | Content | Jobs |
   |---|---|---|---|
   | `valkey-wolfi-apk-key` | Secret file | `valkey-wolfi.rsa` (apk signing key) | release |
   | `valkey-wolfi-cosign-key` | Secret file | `cosign.key` | release |
   | `valkey-wolfi-cosign-password` | Secret text | its password | release |
   | `valkey-wolfi-ci-apk-key` | Secret file | the CI `valkey-wolfi-dev.rsa` | incremental |
   | `valkey-wolfi-ci-cosign-key` | Secret file | the CI `cosign.key` | incremental |
   | `valkey-wolfi-ci-cosign-password` | Secret text | its password | incremental |
   | `hub.docker.com` | Username with password | Docker Hub user and access token (Percona's existing one) | release, incremental |
   | `AWS_CREDENTIALS_ID` | AWS credentials | S3 access to `CACHE_URL` | all |

   `jenkins/scripts/install-keys.sh` writes the keys to a key dir outside the workspace (the release keys to the
   default `~/.config/valkey-wolfi`, so `make` treats them as release keys), refuses to overwrite an existing dir, checks
   that the release keys match the committed public keys before anything is built, and removes the dir in `post`.
5. **Jobs**: `jenkins-jobs update jenkins/valkey-wolfi-*.yml` (JJB), then a GitHub webhook to Jenkins for the
   incremental job's push trigger.
6. **First release**: `valkey-wolfi-release` with `RELOCK` checked. It builds the packages, re-resolves the image lock
   files and archives them; commit `series/<series>/images/*.lock.json`. Then run it with `PUBLISH` unchecked (a full dry run: build,
   every gate, signing), and with `PUBLISH` checked to push. The preflight stage stops a release in seconds when a
   lock file or a public key is missing, when the build inputs have uncommitted changes, or when the agent
   lacks disk or privileged Docker.

## Caches (S3)

`jenkins/scripts/cache.sh` keeps one `tar.zst` per directory under `CACHE_URL` (default `s3://ps-build-cache/valkey-wolfi`):

| Prefix | Entries | Saved by | Restored by |
|---|---|---|---|
| `shared/` | `sources`, `out/cache/git`, `out/cache/ccache`, `out/cache/cargo` | release, incremental | release, incremental |
| `incremental/` | per series `out/<series>/{repo,stamps,results,images,ci-locks}` (`ci-locks`: generated lock files), the local registry volume | incremental | incremental |

A release never restores packages or images: it builds everything. Uploads go to `<object>.partial` and are renamed
only after tar and upload succeeded; a failed restore removes what it extracted. A cache problem is a warning, never a
failed build: every restored file is checked again by the build (tarball sha256, pinned commits, Cargo.lock checksums, apk
signatures). Set an S3 lifecycle rule on the prefix (e.g. 30 days) so unused caches expire.

## Checking the job files

    make lint            # shellcheck, including jenkins/scripts
    make lint-jenkins    # jenkins-jobs test on the .yml files, Jenkins' declarative validator on the .groovy files
    make test-unit       # tests/unit/{jenkins,cve-watch,relock-handoff}.bats: the scripts with stubbed docker, curl, S3, GitHub, oras, cosign

`make lint-jenkins` starts a throwaway Jenkins (pinned in `jenkins/tools.yaml`) on 127.0.0.1:8099 and installs the
pipeline plugins on its first start, a few minutes; `KEEP=1` leaves it running for the next call.
