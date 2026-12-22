#!/usr/bin/env bash
# relock-pr.sh open <series>: whether the automatic relock pull request of a series is open (the CVE watch starts no
# other relock of that series while it is). Prints "open <url> <age in days>" for the oldest open PR from a branch
# auto/relock-<series>-* of this repository (a fork's branch of that name does not count), or "none". Exit 0 for
# both; any error exits non-zero, so it is never read as "none" (the watch would start a relock it cannot
# deduplicate). The PRs themselves are opened by the GitHub Action relock-pr.yaml (relock-handoff.sh pr).
# The last line of stdout is the result; logs go to stderr.
# Env: GITHUB_TOKEN (optional: the repository is public), GITHUB_REPOSITORY (<owner>/<repo>; default from the origin
#      URL), GITHUB_API (https://api.github.com), RELOCK_REPO_DIR (the work tree; default this repository), CURL.
# A token goes only into a header file, never onto a command line.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.."
# shellcheck source=../../scripts/lib/common.sh
. scripts/lib/common.sh
# shellcheck source=lib.sh
. jenkins/scripts/lib.sh

(($# == 2)) && [[ $1 == open ]] || die "usage: relock-pr.sh open <series>"
series=$2
[[ " $(series_list | tr '\n' ' ') " == *" $series "* ]] || die "unknown series: $series"
work=${RELOCK_REPO_DIR:-$PWD}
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

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT
chmod 700 "$tmp"
# the API headers; the token, when there is one, only in this file
{
  echo 'Accept: application/vnd.github+json'
  echo 'X-GitHub-Api-Version: 2022-11-28'
  [[ -z ${GITHUB_TOKEN:-} ]] || echo "Authorization: Bearer $GITHUB_TOKEN"
} > "$tmp/headers"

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
