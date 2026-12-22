#!/usr/bin/env python3
"""relock-check.py <findings.tsv> <APKINDEX.tar.gz> <repo dir>: refines the relock findings of cve-classify.py
before a relock build is started, so a relock that could not change anything is never built (it would otherwise be
started again every day). Every other line passes through unchanged. A relock finding becomes:

  release  the committed lock file (<repo dir>/series/<series>/images/<image>.lock.json, i.e. main) already has
           another version of the package than the published image: main is ahead, releasing main removes it
  relock   a fixed version is in the Wolfi index: re-resolving the lock files picks it up
  pending  no fixed version is in the Wolfi index yet: a relock would change nothing

Exits 1 when the index or a lock file cannot be read (fail closed).
"""
import gzip
import io
import json
import sys
import tarfile


def die(msg: str) -> None:
    print(f"relock-check: {msg}", file=sys.stderr)
    sys.exit(1)


def index_versions(path: str) -> dict[str, set[str]]:
    """package -> versions of a Wolfi APKINDEX.tar.gz (a signature tar, then the index tar, gzip members)."""
    try:
        with open(path, "rb") as f:
            raw = gzip.decompress(f.read())
        # ignore_zeros: the signature tar may end with end-of-archive blocks before the index tar
        with tarfile.open(fileobj=io.BytesIO(raw), mode="r:", ignore_zeros=True) as tar:
            member = tar.extractfile("APKINDEX")
            text = member.read().decode("utf-8") if member else ""
    except (OSError, EOFError, KeyError, tarfile.TarError, UnicodeDecodeError, gzip.BadGzipFile) as e:
        die(f"cannot read the index {path}: {e}")
    versions: dict[str, set[str]] = {}
    for record in text.split("\n\n"):
        fields = dict(line.split(":", 1) for line in record.splitlines() if len(line) > 2 and line[1] == ":")
        if "P" in fields and "V" in fields:
            versions.setdefault(fields["P"], set()).add(fields["V"])
    if not versions:
        die(f"no packages in the index {path}")
    return versions


def lock_versions(repo: str, series: str, image: str, cache: dict) -> dict[str, str]:
    key = (series, image)
    if key not in cache:
        path = f"{repo}/series/{series}/images/{image}.lock.json"
        try:
            with open(path, encoding="utf-8") as f:
                doc = json.load(f)
            cache[key] = {p["name"]: p["version"] for p in doc["contents"]["packages"]}
        except (OSError, ValueError, KeyError, TypeError) as e:
            die(f"cannot read the lock file {path}: {e}")
    return cache[key]


def refine(fields: list[str], index: dict[str, set[str]], repo: str, cache: dict) -> str:
    series, image, _, _, _, pkg, installed, fixed, action = fields
    if action != "relock":
        return action
    locked = lock_versions(repo, series, image, cache).get(pkg)
    if locked is not None and locked != installed:
        return "release"
    if any(v in index.get(pkg, set()) for v in fixed.split(",")):
        return "relock"
    return "pending"


def main(argv: list[str]) -> None:
    if len(argv) != 4:
        die("usage: relock-check.py <findings.tsv> <APKINDEX.tar.gz> <repo dir>")
    findings, index_path, repo = argv[1:]
    try:
        with open(findings, encoding="utf-8") as f:
            rows = [line.rstrip("\n").split("\t") for line in f if line.strip()]
    except OSError as e:
        die(f"cannot read {findings}: {e}")
    index = index_versions(index_path) if any(r[-1] == "relock" for r in rows) else {}
    cache: dict = {}
    for n, fields in enumerate(rows, 1):
        if len(fields) != 9:
            die(f"{findings}:{n}: expected 9 fields, got {len(fields)}")
        print("\t".join(fields[:8] + [refine(fields, index, repo, cache)]))


if __name__ == "__main__":
    main(sys.argv)
