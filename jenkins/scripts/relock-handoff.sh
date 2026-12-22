#!/usr/bin/env bash
# relock-handoff.sh create <series> | apply <ref> | pr | pending <series>: the lock files of an automatic relock, from the AUTO_RELOCK
# build in Jenkins (which cannot write to GitHub) to a pull request opened by the GitHub Action relock-pr.yaml (with
# its own token), through a signed OCI artifact in perconalab/valkey. Never in percona: official releases stay apart.
#
# create  Jenkins, after `make images-lock`: when a package version moved in series/<series>/images/*.lock.json,
#         makes the relock commit (only the changed lock files; fixed identity, date and message, so it gets the same
#         hash wherever it is made; HEAD must be on origin's $RELOCK_BASE) as a git object, and pushes <registry>/perconalab/valkey:relock-<series>-<stamp>-locks:
#         relock.json (series, stamp, base and relock commit, message, sha256 of each file; relock-manifest.py),
#         relock.bundle (its cosign signature with the release key) and the changed lock files. Prints
#         <ref>@<digest>, or "unchanged" (nothing moved, or only checksums of our own rebuilt packages).
# apply   The release build, from a clean work tree at the artifact's base: checks the artifact's OCI manifest (type,
#         file names, sizes) before pulling it, verifies relock.bundle with keys/cosign.pub of HEAD, checks every field
#         and file, makes the relock commit on the base and checks it out; its hash must be the recorded one. Prints
#         the commit.
# pr      The GitHub Action: every relock-<series>-<stamp>-locks tag not handled yet (no git tag relock-<series>-<stamp>
#         or relock-<series>-<stamp>-rejected on origin): its base must be on origin's $RELOCK_BASE; apply, push the
#         commit as branch auto/relock-<series>-<stamp>, open the PR with gh (no PR: the branch is deleted again), then
#         tag relock-<series>-<stamp>, which marks it done (a PR an earlier run opened is completed with the tag). An
#         artifact that fails its checks for good gets the tag relock-<series>-<stamp>-rejected (on $RELOCK_BASE) and is
#         not tried again; one that cannot be read now is retried next run. Either fails the run, not the others.
# pending The CVE watch: "pending <tag>" for a relock-<series>-*-locks tag the Action has not handled yet (no relock
#         is started then: the Action is behind or failing), else "none". Errors exit non-zero.
# The last line of stdout is the result; logs go to stderr.
# Env: RELOCK_REPO_DIR (the work tree; default this repository), DEST_REGISTRY (docker.io), DEST_PLAIN_HTTP=1 (a
#      local test registry), DOCKER_USER + DOCKER_PASS (create: required; apply, pr: optional), KEY_DIR (create:
#      cosign.key; default ~/.config/valkey-wolfi), COSIGN_PASSWORD, RELOCK_STAMP (create: UTC yyyymmddThhmmssZ;
#      default now), RELOCK_BASE (main), GITHUB_REPOSITORY + GH (pr: <owner>/<repo>, the gh command), GH_TOKEN (pr:
#      the git pushes use it through GIT_ASKPASS, so it is in no git config the tool containers could read),
#      RELOCK_MAX_PER_RUN (pr: artifacts handled a run, 5; the rest wait for the next run).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.."
# shellcheck source=../../scripts/lib/common.sh
. scripts/lib/common.sh
# shellcheck source=lib.sh
. jenkins/scripts/lib.sh

usage() { die "usage: relock-handoff.sh create <series> | apply <ref> | pr | pending <series>"; }
(($#)) || usage
cmd=$1
shift
case $cmd in
  create | apply | pending) (($# == 1)) || usage ;;
  pr) (($# == 0)) || usage ;;
  pr-tag) (($# == 2)) || usage ;;
  *) usage ;;
esac

work=$(cd "${RELOCK_REPO_DIR:-$PWD}" && pwd) || die "no work tree ${RELOCK_REPO_DIR:-}"
registry=${DEST_REGISTRY:-docker.io}
[[ $registry =~ ^[a-z0-9][a-z0-9.-]*(:[0-9]+)?$ ]] || die "bad DEST_REGISTRY '$registry'"
repo=$registry/perconalab/valkey
base_branch=${RELOCK_BASE:-main}
[[ $base_branch =~ ^[A-Za-z0-9._/-]+$ ]] || die "bad RELOCK_BASE '$base_branch'"
artifact_type=application/vnd.percona.valkey-wolfi.relock.v1+json
series_re='[0-9]+\.[0-9]+' stamp_re='[0-9]{8}T[0-9]{6}Z'
git_name=valkey-wolfi-ci git_email=valkey-wolfi-ci@users.noreply.github.com

tmp=$(mktemp -d)
cfg=''
trap 'rm -rf "${tmp:?}" ${cfg:+"$cfg"}' EXIT
chmod 700 "$tmp"
cfg=$(registry_login_dir "$registry")
run_args=(--user "$(id -u):$(id -g)" -e HOME=/tmp --network host -v "$tmp:/d")
oras_flags=(--registry-config /cfg/config.json)
[[ ${DEST_PLAIN_HTTP:-0} != 1 ]] || oras_flags+=(--plain-http)
# oras_in <dir under $tmp> <oras args...>: oras with the login config, working in /d/<dir>
oras_in() {
  local dir=$1
  shift
  ci_tool oras "${run_args[@]}" -v "$cfg:/cfg:ro" -w "/d/$dir" -- "$@"
}

# reject <why>: an artifact that fails its checks for good (exit 3: `pr` marks it rejected)
reject() {
  printf '[%s] ERROR %s\n' "$(ts)" "$*" >&2
  exit 3
}

# fault <exit status of relock-manifest.py> <why>: 0 passes; 3 (a fault of the artifact) rejects; anything else dies
fault() {
  (($1 == 0)) && return 0
  (($1 == 3)) && reject "$2"
  die "$2 (relock-manifest.py failed: $1)"
}

known_series() { [[ " $(series_list | tr '\n' ' ') " == *" $1 "* ]]; }

# make_commit <base> <message file> <stamp> <path=file>...: the relock commit as a git object (no ref, work tree and
# index untouched): <base>'s tree with each path set to the file's content, the fixed identity, the stamp as both
# dates. The same inputs give the same hash on any machine. Prints the hash.
make_commit() {
  local base=$1 message=$2 stamp=$3 pair blob date
  shift 3
  local index=$tmp/index tree
  # called in $(...), where set -e does not hold: every step is checked
  rm -f "$index" || return 1
  GIT_INDEX_FILE=$index git -C "$work" read-tree "$base" || return 1
  for pair in "$@"; do
    blob=$(git -C "$work" hash-object -w --no-filters -- "${pair#*=}") || return 1
    GIT_INDEX_FILE=$index git -C "$work" update-index --add --cacheinfo "100644,$blob,${pair%%=*}" || return 1
  done
  tree=$(GIT_INDEX_FILE=$index git -C "$work" write-tree) || return 1
  rm -f "$index" || return 1
  date="${stamp:0:4}-${stamp:4:2}-${stamp:6:2}T${stamp:9:2}:${stamp:11:2}:${stamp:13:2}+0000"
  GIT_AUTHOR_NAME=$git_name GIT_AUTHOR_EMAIL=$git_email GIT_AUTHOR_DATE=$date \
    GIT_COMMITTER_NAME=$git_name GIT_COMMITTER_EMAIL=$git_email GIT_COMMITTER_DATE=$date \
    git -C "$work" commit-tree --no-gpg-sign -p "$base" -F "$message" "$tree"
}

# changed_locks <series>: the lock files of the series that differ from HEAD, one path per line; the package versions
# that moved go to $tmp/summary.txt
changed_locks() {
  local series=$1 f rel
  : > "$tmp/summary.txt"
  for f in "$work/series/$series/images"/*.lock.json; do
    [[ -f $f ]] || continue
    rel=${f#"$work"/}
    [[ -n $(git -C "$work" status --porcelain -- "$rel") ]] || continue
    git -C "$work" show "HEAD:$rel" > "$tmp/old.json" 2> /dev/null || echo '{}' > "$tmp/old.json"
    jenkins/scripts/relock-summary.py "$(basename "$f" .lock.json)" "$tmp/old.json" "$f" >> "$tmp/summary.txt" ||
      die "cannot read $rel"
    echo "$rel"
  done
}

create() {
  local series=$1 stamp key_dir rel changed pairs=() commit digest ref
  known_series "$series" || die "unknown series: $series"
  stamp=${RELOCK_STAMP:-$(date -u +%Y%m%dT%H%M%SZ)}
  [[ $stamp =~ ^$stamp_re$ ]] || die "bad RELOCK_STAMP '$stamp'"
  [[ -n ${DOCKER_USER:-} && -n ${DOCKER_PASS:-} ]] || die "create needs DOCKER_USER and DOCKER_PASS"
  key_dir=${KEY_DIR:-$HOME/.config/valkey-wolfi}
  [[ -r $key_dir/cosign.key ]] || die "no release key $key_dir/cosign.key (install-keys.sh install release)"

  git -C "$work" fetch -q origin "refs/heads/$base_branch" || die "cannot fetch $base_branch"
  git -C "$work" merge-base --is-ancestor HEAD FETCH_HEAD ||
    die "HEAD $(git -C "$work" rev-parse HEAD) is not on $base_branch: relock $base_branch only"

  mkdir "$tmp/art"
  changed=$(changed_locks "$series") || exit 1
  if [[ ! -s $tmp/summary.txt ]]; then
    log_info "$series: no package version moved in the lock files"
    echo unchanged
    return 0
  fi
  log_info "$series: lock changes:"$'\n'"$(cat "$tmp/summary.txt")"
  {
    echo "chore(locks): relock $series"
    echo
    echo "Re-resolved by the CVE watch: a published image had a finding with a fixed Wolfi package."
    echo
    cat "$tmp/summary.txt"
  } > "$tmp/message.txt"
  for rel in $changed; do
    cp "$work/$rel" "$tmp/art/$(basename "$rel")"
    pairs+=("$rel=$tmp/art/$(basename "$rel")")
  done
  commit=$(make_commit HEAD "$tmp/message.txt" "$stamp" "${pairs[@]}") || die "cannot make the relock commit"
  jenkins/scripts/relock-manifest.py write "$tmp/art/relock.json" "$series" "$stamp" \
    "$(git -C "$work" rev-parse HEAD)" "$commit" "$tmp/message.txt" "${pairs[@]}" || die "cannot write relock.json"

  tool cosign "${run_args[@]}" -e COSIGN_PASSWORD -v "$key_dir:/keys:ro" -- sign-blob --key /keys/cosign.key \
    --signing-config /work/keys/cosign-signing-config.json --bundle /d/art/relock.bundle --yes /d/art/relock.json \
    > /dev/null || die "cannot sign relock.json"
  ref=$repo:relock-$series-$stamp-locks
  # shellcheck disable=SC2016,SC2046 # a go template for oras; one word per lock file
  digest=$(oras_in art push "${oras_flags[@]}" --artifact-type "$artifact_type" --format go-template='{{.digest}}' \
    "$ref" relock.json relock.bundle $(for rel in $changed; do basename "$rel"; done)) || die "cannot push $ref"
  [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || die "unexpected digest '$digest' from the push of $ref"
  log_info "pushed $ref@$digest (relock commit $commit)"
  echo "$ref@$digest"
}

# apply_ref <ref> <series> <stamp> <tip>: check, pull, verify the artifact, then check out its relock commit. <tip>:
# the base must be an ancestor of it (pr), or "head": the base must be HEAD (apply). A failure to read the registry
# dies (retried later); anything wrong with the artifact itself rejects it. Sets COMMIT, BASE and MESSAGE (a file).
apply_ref() {
  local ref=$1 series=$2 stamp=$3 tip=$4 dir kind a b pairs=() images digest rc
  dir=art-$RANDOM$RANDOM
  mkdir "$tmp/$dir" "$tmp/$dir-key"
  [[ -z $(git -C "$work" status --porcelain --untracked-files=no) ]] || die "the work tree $work has changes"
  git -C "$work" show HEAD:keys/cosign.pub > "$tmp/$dir-key/cosign.pub" || die "no keys/cosign.pub at HEAD"
  images=$(images_list) || die "cannot list the images"
  # the OCI manifest first, and the pull by its digest: nothing but what was checked is downloaded
  oras_in "$dir" manifest fetch "${oras_flags[@]}" "$ref" > "$tmp/$dir.manifest" || die "cannot read $ref"
  digest=sha256:$(sha256sum < "$tmp/$dir.manifest" | cut -c1-64)
  [[ $ref != *@* || ${ref#*@} == "$digest" ]] || die "$ref: the registry answered another manifest ($digest)"
  rc=0
  jenkins/scripts/relock-manifest.py precheck "$tmp/$dir.manifest" "$artifact_type" || rc=$?
  fault "$rc" "$ref: not a relock artifact"
  oras_in "$dir" pull "${oras_flags[@]}" -o "/d/$dir" "$repo@$digest" > /dev/null || die "cannot pull $repo@$digest"
  [[ -f $tmp/$dir/relock.json && -f $tmp/$dir/relock.bundle ]] || reject "$ref: no relock.json or relock.bundle"
  rc=0
  tool cosign "${run_args[@]}" -- verify-blob --key "/d/$dir-key/cosign.pub" --bundle "/d/$dir/relock.bundle" \
    --insecure-ignore-tlog "/d/$dir/relock.json" > /dev/null 2> "$tmp/$dir.cosign" || rc=$?
  # docker's own failures (125-127: no image, cannot run) are not the artifact's fault
  ((rc < 125 || rc > 127)) || die "cannot run cosign: $(tail -1 "$tmp/$dir.cosign")"
  ((rc == 0)) || reject "$ref: the signature does not verify"
  rc=0
  # shellcheck disable=SC2086 # one word per image
  jenkins/scripts/relock-manifest.py check "$tmp/$dir" "$series" "$stamp" "$tmp/$dir.msg" $images \
    > "$tmp/$dir.out" || rc=$?
  fault "$rc" "$ref: bad artifact"
  BASE='' COMMIT='' MESSAGE=$tmp/$dir.msg
  while read -r kind a b; do
    case $kind in
      base) BASE=$a ;;
      commit) COMMIT=$a ;;
      file) pairs+=("$a=$tmp/$dir/$b") ;;
    esac
  done < "$tmp/$dir.out"
  if [[ $tip == head ]]; then
    [[ $(git -C "$work" rev-parse HEAD) == "$BASE" ]] || reject "$ref: HEAD is not the artifact's base $BASE"
  else
    git -C "$work" merge-base --is-ancestor "$BASE" "$tip" 2> /dev/null || reject "$ref: its base $BASE is not on $base_branch"
  fi
  git -C "$work" cat-file -e "$BASE^{commit}" 2> /dev/null || reject "$ref: unknown base $BASE"
  [[ $(make_commit "$BASE" "$MESSAGE" "$stamp" "${pairs[@]}") == "$COMMIT" ]] ||
    reject "$ref: the lock files on $BASE do not give the recorded commit $COMMIT"
  git -C "$work" checkout -q --detach "$COMMIT" || die "cannot check out $COMMIT"
  log_info "$ref: checked out the relock commit $COMMIT (on $BASE)"
}

apply() {
  local ref=$1
  [[ $ref =~ ^${registry//./\\.}/perconalab/valkey:relock-($series_re)-($stamp_re)-locks(@sha256:[0-9a-f]{64})?$ ]] ||
    die "not a relock artifact of $repo: '$ref'"
  local series=${BASH_REMATCH[1]} stamp=${BASH_REMATCH[2]}
  known_series "$series" || die "unknown series: $series"
  apply_ref "$ref" "$series" "$stamp" head
  echo "$COMMIT"
}

# done_tags: the relock-* git tags of origin, one name per line (one request per run); dies when origin cannot be read
done_tags() {
  local refs
  refs=$(git -C "$work" ls-remote --tags origin 'refs/tags/relock-*') || die "cannot read the tags of origin"
  awk '{ sub("^refs/tags/", "", $2); print $2 }' <<< "$refs"
}

# unhandled <done tags> <tag>: 0 when artifact <tag> has neither relock-<series>-<stamp> nor its -rejected tag
unhandled() {
  local id=${2%-locks}
  ! grep -qxF -e "$id" -e "$id-rejected" <<< "$1"
}

# relock_tags: the relock-<series>-<stamp>-locks tags of perconalab/valkey
relock_tags() {
  local tags
  tags=$(oras_in . repo tags "${oras_flags[@]}" "$repo") || die "cannot list the tags of $repo"
  grep -E "^relock-$series_re-$stamp_re-locks$" <<< "$tags" | sort || true
}

pending() {
  local series=$1 t tags handled
  known_series "$series" || die "unknown series: $series"
  # not in the for list: a failure there would only end its subshell, and read as "none"
  tags=$(relock_tags) || exit 1
  handled=$(done_tags) || exit 1
  for t in $tags; do
    [[ $t == "relock-$series-"* ]] || continue
    if unhandled "$handled" "$t"; then
      echo "pending $t"
      return 0
    fi
  done
  echo none
}

# pr_body <tag>: the PR text, from the artifact's message ($MESSAGE)
pr_body() {
  echo "The CVE watch found a published image with a fixed Wolfi package. The AUTO_RELOCK build re-resolved the"
  echo "lock files and handed them over as the signed artifact \`$repo:$1\`; its release build (in Jenkins)"
  echo "pushes the rebuilt images to perconalab, checks that the findings are gone and waits for approval before percona."
  echo
  echo "Merge this PR so main has the new lock files."
  echo
  echo '```'
  # the package versions that moved: the message after its subject and first paragraph
  awk 'n >= 2 { print } /^$/ { n++ }' "$MESSAGE"
  echo '```'
}

# pr_tag <tag> <tip>: one artifact of `pr`, in a child process of its own (exit 3: rejected)
pr_tag() {
  local t=$1 tip=$2 slug=${GITHUB_REPOSITORY:-} gh=${GH:-gh} series stamp branch tag prs oids
  [[ $t =~ ^relock-($series_re)-($stamp_re)-locks$ ]] || die "not a relock tag: '$t'"
  series=${BASH_REMATCH[1]} stamp=${BASH_REMATCH[2]}
  branch=auto/relock-$series-$stamp tag=relock-$series-$stamp
  apply_ref "$repo:$t" "$series" "$stamp" "$tip"
  prs=$("$gh" pr list --repo "$slug" --head "$branch" --state all --json isCrossRepository,headRefOid) ||
    die "cannot list the pull requests of $branch"
  # a fork can open a PR from a branch of the same name: only this repository's count
  oids=$(python3 -I -c 'import json, sys
prs = json.load(sys.stdin)
assert isinstance(prs, list)
print("\n".join(p["headRefOid"] for p in prs if p["isCrossRepository"] is False))' <<< "$prs") ||
    die "unexpected answer listing the pull requests of $branch"
  if grep -qvxF -e "$COMMIT" <<< "$oids" && [[ -n $oids ]]; then
    die "a pull request of $branch has another commit than $COMMIT: look at it"
  fi
  if [[ -z $oids ]]; then
    git -C "$work" push -q origin "$COMMIT:refs/heads/$branch" || die "cannot push $branch"
    pr_body "$t" > "$tmp/body.md"
    if ! "$gh" pr create --repo "$slug" --base "$base_branch" --head "$branch" --title "chore(locks): relock $series" \
      --body-file "$tmp/body.md"; then
      git -C "$work" push -q origin --delete "refs/heads/$branch" ||
        log_warn "could not delete $branch from origin: delete it by hand"
      die "cannot open the pull request for $branch"
    fi
  else
    log_info "$t: the pull request of $branch exists already"
  fi
  # last: the tag marks the artifact done
  git -C "$work" push -q origin "$COMMIT:refs/tags/$tag" || die "cannot push $tag (the next run retries)"
}

pr() {
  local slug=${GITHUB_REPOSITORY:-} orig tip t tags handled rc todo=() failed=() rejected=()
  local max=${RELOCK_MAX_PER_RUN:-5}
  [[ $max =~ ^[1-9][0-9]*$ ]] || die "bad RELOCK_MAX_PER_RUN '$max'"
  [[ $slug =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "bad GITHUB_REPOSITORY '$slug'"
  if [[ -n ${GH_TOKEN:-} ]]; then
    # the token reaches git from the environment, never through a config file
    cat > "$tmp/askpass" <<'S'
#!/bin/sh
case "$1" in
  Username*) echo x-access-token ;;
  *) printf '%s\n' "$GH_TOKEN" ;;
esac
S
    chmod 700 "$tmp/askpass"
    export GIT_ASKPASS=$tmp/askpass GIT_TERMINAL_PROMPT=0
  fi
  orig=$(git -C "$work" rev-parse HEAD)
  git -C "$work" fetch -q origin "refs/heads/$base_branch" || die "cannot fetch $base_branch"
  tip=$(git -C "$work" rev-parse FETCH_HEAD)
  tags=$(relock_tags) || exit 1
  handled=$(done_tags) || exit 1
  for t in $tags; do
    unhandled "$handled" "$t" || continue
    known_series "$(cut -d- -f2 <<< "$t")" || { log_info "$t: unknown series, skipped"; continue; }
    todo+=("$t")
  done
  if ((${#todo[@]} > max)); then
    log_warn "${#todo[@]} artifacts to handle: the oldest $max now, $((${#todo[@]} - max)) more next run"
    todo=("${todo[@]:0:max}")
  fi
  for t in "${todo[@]}"; do
    rc=0
    "$here/relock-handoff.sh" pr-tag "$t" "$tip" || rc=$?
    git -C "$work" checkout -q --detach "$orig"
    if ((rc == 3)); then
      if git -C "$work" push -q origin "$tip:refs/tags/${t%-locks}-rejected"; then
        rejected+=("$t")
      else
        log_warn "cannot mark $t rejected"
        failed+=("$t")
      fi
    elif ((rc != 0)); then
      failed+=("$t")
    fi
  done
  ((${#failed[@]} + ${#rejected[@]} == 0)) ||
    die "no PR from: ${failed[*]:-none} (retried next run); rejected: ${rejected[*]:-none} (look, then delete the tag in $repo)"
}

"${cmd//-/_}" "$@"
