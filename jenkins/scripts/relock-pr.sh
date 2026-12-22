#!/usr/bin/env bash
# relock-pr.sh push <series> | open <series>: the automatic relock pull request of a series.
#
# push  After `make images-lock` in the work tree: when series/<series>/images/*.lock.json changed, commits only those
#       files ("chore(locks): relock <series>", with the package versions that moved), pushes the commit to origin as
#       branch auto/relock-<series>-<stamp> and tag relock-<series>-<stamp> (the tag keeps the commit the images
#       record reachable after the PR is merged), opens a PR from the branch into $RELOCK_BASE, and prints the tag.
#       Prints "unchanged" (and pushes nothing) when the lock files did not change, or changed without a package
#       version moving (checksums of our own rebuilt packages).
# open  Prints "open <url> <age in days>" for the oldest open PR from a branch auto/relock-<series>-* of this
#       repository (a fork's branch of that name does not count), or "none". Exit 0 for both; any error exits
#       non-zero, so it is never read as "none" (the watch would start a relock it cannot deduplicate).
# The last line of stdout is the result; logs go to stderr.
# Env: GITHUB_TOKEN (push: required; open: optional), GITHUB_REPOSITORY (<owner>/<repo>; default from the origin
#      URL), GITHUB_API (https://api.github.com), RELOCK_REPO_DIR (the work tree; default this repository),
#      RELOCK_BASE (main), RELOCK_STAMP (UTC yyyymmddThhmmssZ; default now), BUILD_URL (named in the PR, from
#      Jenkins), RELOCK_GIT_NAME + RELOCK_GIT_EMAIL (the commit identity), CURL (curl).
# The token goes only into a header file and to git through GIT_ASKPASS, never onto a command line or into a git
# config.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.."
# shellcheck source=../../scripts/lib/common.sh
. scripts/lib/common.sh
# shellcheck source=lib.sh
. jenkins/scripts/lib.sh

(($# == 2)) || die "usage: relock-pr.sh push|open <series>"
cmd=$1 series=$2
[[ $cmd == push || $cmd == open ]] || die "usage: relock-pr.sh push|open <series>"
[[ " $(series_list | tr '\n' ' ') " == *" $series "* ]] || die "unknown series: $series"
work=${RELOCK_REPO_DIR:-$PWD}
base=${RELOCK_BASE:-main}
api=${GITHUB_API:-https://api.github.com}
curl_cmd=${CURL:-curl}
prefix=auto/relock-$series-

repo_slug() {
  local slug=${GITHUB_REPOSITORY:-} url
  if [[ -z $slug ]]; then
    url=$(git -C "$work" remote get-url origin) || die "no origin remote in $work"
    slug=$(sed -E 's#^(https://github\.com/|git@github\.com:)##; s#\.git$##' <<< "$url")
  fi
  [[ $slug =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "bad GitHub repository '$slug' (set GITHUB_REPOSITORY)"
  echo "$slug"
}
slug=$(repo_slug)
[[ $base =~ ^[A-Za-z0-9._/-]+$ ]] || die "bad RELOCK_BASE '$base'"

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT
chmod 700 "$tmp"
# the API headers; the token, when there is one, only in this file
{
  echo 'Accept: application/vnd.github+json'
  echo 'X-GitHub-Api-Version: 2022-11-28'
  [[ -z ${GITHUB_TOKEN:-} ]] || echo "Authorization: Bearer $GITHUB_TOKEN"
} > "$tmp/headers"

if [[ $cmd == open ]]; then
  # every page (100 a page, at most 20): a match on a later page must not be missed
  pages=()
  for ((page = 1; page <= 20; page++)); do
    f=$tmp/page-$page.json
    "$curl_cmd" -fsS -H @"$tmp/headers" "$api/repos/$slug/pulls?state=open&per_page=100&page=$page" > "$f" ||
      die "cannot list the pull requests of $slug"
    n=$(python3 -I -c 'import json, sys; d = json.load(open(sys.argv[1])); assert isinstance(d, list); print(len(d))' \
      "$f") || die "unexpected pull request list from $slug"
    ((n)) || break
    pages+=("$f")
    ((n == 100)) || break
  done
  python3 -I - "$prefix" "$slug" "${pages[@]}" <<'PY' || die "unexpected pull request list from $slug"
import datetime, json, sys
prefix, slug, paths = sys.argv[1], sys.argv[2], sys.argv[3:]
pulls = [p for path in paths for p in json.load(open(path))]
# only a branch of this repository: anyone can open a PR from a fork with a branch of the same name
mine = [p for p in pulls
        if p["head"]["ref"].startswith(prefix) and (p["head"].get("repo") or {}).get("full_name") == slug]
if not mine:
    print("none")
    sys.exit(0)
p = min(mine, key=lambda p: p["created_at"])
created = datetime.datetime.strptime(p["created_at"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
age = (datetime.datetime.now(datetime.timezone.utc) - created).days
print(f"open {p['html_url']} {age}")
PY
  exit 0
fi

[[ -n ${GITHUB_TOKEN:-} ]] || die "push needs GITHUB_TOKEN"
stamp=${RELOCK_STAMP:-$(date -u +%Y%m%dT%H%M%SZ)}
[[ $stamp =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || die "bad RELOCK_STAMP '$stamp'"
branch=$prefix$stamp tag=relock-$series-$stamp
locks=series/$series/images

shopt -s nullglob
lock_files=("$work/$locks"/*.lock.json)
shopt -u nullglob
((${#lock_files[@]})) || die "no lock files in $work/$locks"
lock_paths=("${lock_files[@]#"$work"/}")
if [[ -z $(git -C "$work" status --porcelain -- "${lock_paths[@]}") ]]; then
  log_info "$series: the lock files did not change"
  echo unchanged
  exit 0
fi

# summary: "<image>: <package> <old> -> <new>" per package that moved, was added or removed
for f in "${lock_files[@]}"; do
  rel=$locks/$(basename "$f")
  git -C "$work" show "HEAD:$rel" > "$tmp/old.json" 2> /dev/null || echo '{}' > "$tmp/old.json"
  python3 -I - "$(basename "$f" .lock.json)" "$tmp/old.json" "$f" <<'PY'
import json, sys
import re
def safe(v):
    # into a commit message and a Markdown code block: no control characters, no backticks
    return re.sub(r"[\x00-\x1f\x7f-\x9f`]", "", str(v)) or "-"
def pkgs(path):
    d = json.load(open(path))
    return {safe(p["name"]): safe(p["version"]) for p in (d.get("contents") or {}).get("packages") or []}
image, old, new = sys.argv[1], pkgs(sys.argv[2]), pkgs(sys.argv[3])
for name in sorted(old.keys() | new.keys()):
    a, b = old.get(name), new.get(name)
    if a == b:
        continue
    if a is None:
        print(f"{image}: {name} (new) {b}")
    elif b is None:
        print(f"{image}: {name} (removed) {a}")
    else:
        print(f"{image}: {name} {a} -> {b}")
PY
done > "$tmp/summary.txt"
# our own packages are rebuilt for every relock: checksums alone may move; only a package version that moved counts
if [[ ! -s $tmp/summary.txt ]]; then
  log_info "$series: the lock files changed, but no package version moved"
  echo unchanged
  exit 0
fi
log_info "$series: lock changes:"$'\n'"$(cat "$tmp/summary.txt")"

{
  echo "chore(locks): relock $series"
  echo
  echo "Re-resolved by the CVE watch: a published image had a finding with a fixed Wolfi package."
  echo
  cat "$tmp/summary.txt"
} > "$tmp/message.txt"
# the agents have no git identity: the commit and the annotated tag get one
id=(-c user.name="${RELOCK_GIT_NAME:-valkey-wolfi-ci}" -c user.email="${RELOCK_GIT_EMAIL:-valkey-wolfi-ci@users.noreply.github.com}")
git -C "$work" add -- "${lock_paths[@]}"
git -C "$work" "${id[@]}" commit -q -F "$tmp/message.txt" -- "${lock_paths[@]}"
git -C "$work" "${id[@]}" tag -a -m "relock $series $stamp" "$tag"

# git asks GIT_ASKPASS for the credentials of an https remote: the token comes from the environment
cat > "$tmp/askpass" <<'S'
#!/bin/sh
case "$1" in
  Username*) echo x-access-token ;;
  *) printf '%s\n' "$GITHUB_TOKEN" ;;
esac
S
chmod 700 "$tmp/askpass"
GIT_ASKPASS=$tmp/askpass GIT_TERMINAL_PROMPT=0 \
  git -C "$work" push -q origin "HEAD:refs/heads/$branch" "refs/tags/$tag" || die "cannot push $branch and $tag"
log_info "pushed $branch and $tag"

python3 -I - "$tmp/summary.txt" "$branch" "$base" "$series" "$tag" "${BUILD_URL:-}" > "$tmp/pr.json" <<'PY'
import json, sys
summary, branch, base, series, tag, build = sys.argv[1:]
lines = open(summary).read().strip()
body = (f"The CVE watch found a published {series} image with a fixed Wolfi package; these lock files were "
        f"re-resolved{' by ' + build if build else ''}.\n\nPackage versions that moved:\n\n```\n{lines}\n```\n\n"
        f"The release build of tag `{tag}` publishes the rebuilt images to perconalab and waits for approval "
        f"before percona. Merge this PR so main has the new lock files.")
print(json.dumps({"title": f"chore(locks): relock {series}", "head": branch, "base": base, "body": body},
                 indent=1))
PY
# no PR: take the branch and the tag back, so no orphan is left and the next run starts clean
unpush() {
  GIT_ASKPASS=$tmp/askpass GIT_TERMINAL_PROMPT=0 git -C "$work" push -q origin --delete "refs/heads/$branch" "refs/tags/$tag" ||
    log_warn "could not delete $branch and $tag from origin: delete them by hand"
  die "$1"
}
"$curl_cmd" -fsS -H @"$tmp/headers" -X POST --data-binary @"$tmp/pr.json" "$api/repos/$slug/pulls" \
  > "$tmp/created.json" || unpush "cannot open the pull request for $branch"
url=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["html_url"])' "$tmp/created.json") ||
  unpush "unexpected answer to the pull request"
log_info "opened $url"
echo "$tag"
