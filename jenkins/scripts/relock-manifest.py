#!/usr/bin/env python3
"""relock-manifest.py: relock.json, the manifest of a relock hand-off artifact (jenkins/scripts/relock-handoff.sh).

write <out> <series> <stamp> <base> <commit> <message file> <path=file>...
    Writes the manifest: schema 1, purpose, series, stamp, base and commit (full hashes), the commit message, and the
    sha256 of every lock file by its repository path.
precheck <OCI manifest.json> <artifact type>
    Before anything is pulled: the artifact type, at most MAX_FILES layers of at most MAX_SIZE bytes each, each named
    (org.opencontainers.image.title) with a plain file name, and no annotation that would make oras unpack it.
check <artifact dir> <series> <stamp> <message out> <known image>...
    Checks a pulled artifact (its signature already verified): the fields, every path
    (series/<series>/images/<known image>.lock.json), that the dir holds exactly relock.json, relock.bundle and one
    regular file per path (by base name) with the recorded sha256, each a JSON object, and a message without control
    characters (but newlines) or backticks: it goes into a commit and a PR. Writes the message to <message out> and
    prints "base <hash>", "commit <hash>", then "file <path> <base name>" per file.
Exits 3 on a fault of the artifact (any mismatch, unreadable content), 1 on any other failure (a file of this side
that cannot be read or written).
"""
import hashlib
import json
import os
import re
import sys

SCHEMA = 1
PURPOSE = "valkey-wolfi-relock"
HASH = re.compile(r"[0-9a-f]{40}")
NAME = re.compile(r"[a-z0-9][a-z0-9.-]*")
BAD_MESSAGE = re.compile(r"[\x00-\x09\x0b-\x1f\x7f-\x9f`]")
FIXED = {"relock.json", "relock.bundle"}
MAX_FILES = 20
MAX_SIZE = 4 * 1024 * 1024


def fail(why: str) -> None:
    print(f"relock manifest: {why}", file=sys.stderr)
    sys.exit(3)


def sha256(path: str) -> str:
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def read_json(path: str) -> object:
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def write(out: str, series: str, stamp: str, base: str, commit: str, message_file: str, pairs: list[str]) -> None:
    with open(message_file, encoding="utf-8") as f:
        message = f.read()
    files = {}
    for pair in pairs:
        path, _, src = pair.partition("=")
        files[path] = sha256(src)
    manifest = {"schema": SCHEMA, "purpose": PURPOSE, "series": series, "stamp": stamp, "base": base,
                "commit": commit, "message": message, "files": files}
    with open(out, "w", encoding="utf-8") as f:
        json.dump(manifest, f, indent=1, sort_keys=True)
        f.write("\n")


def precheck(path: str, artifact_type: str) -> None:
    m = read_json(path)
    if not isinstance(m, dict) or m.get("artifactType") != artifact_type:
        fail(f"artifact type {m.get('artifactType') if isinstance(m, dict) else None!r}, not {artifact_type}")
    layers = m.get("layers")
    if not isinstance(layers, list) or not 3 <= len(layers) <= MAX_FILES:
        fail("not 3 to %d files" % MAX_FILES)
    for layer in layers:
        notes = layer.get("annotations") if isinstance(layer, dict) else None
        if not isinstance(notes, dict) or set(notes) != {"org.opencontainers.image.title"}:
            fail(f"a file with other annotations than its name: {notes!r}")
        name = notes["org.opencontainers.image.title"]
        if not isinstance(name, str) or not NAME.fullmatch(name):
            fail(f"bad file name {name!r}")
        size = layer.get("size")
        if not isinstance(size, int) or not 0 <= size <= MAX_SIZE:
            fail(f"{name}: size {size!r} over {MAX_SIZE}")


def check_files(art: str, series: str, files: object, images: list[str]) -> list[str]:
    if not isinstance(files, dict) or not files:
        fail("no files")
    path_re = re.compile(r"series/" + re.escape(series) + r"/images/([a-z0-9][a-z0-9-]*)\.lock\.json")
    names, out = set(), []
    for path, digest in sorted(files.items()):
        match = path_re.fullmatch(path)
        if not match or match.group(1) not in images:
            fail(f"path not allowed: {path!r}")
        name = os.path.basename(path)
        if name in FIXED or name in names:
            fail(f"duplicate file {name!r}")
        names.add(name)
        src = os.path.join(art, name)
        if not os.path.isfile(src) or os.path.islink(src) or sha256(src) != digest:
            fail(f"{name}: missing or not the recorded content")
        if not isinstance(read_json(src), dict):
            fail(f"{name}: not a JSON object")
        out.append(f"file {path} {name}")
    present = set(os.listdir(art))
    if present != names | FIXED:
        fail(f"unexpected files: {sorted(present - names - FIXED)} missing: {sorted(names | FIXED - present)}")
    for name in FIXED:
        if os.path.islink(os.path.join(art, name)) or not os.path.isfile(os.path.join(art, name)):
            fail(f"{name} is not a regular file")
    return out


def check(art: str, series: str, stamp: str, message_out: str, images: list[str]) -> None:
    m = read_json(os.path.join(art, "relock.json"))
    if not isinstance(m, dict) or m.get("schema") != SCHEMA or m.get("purpose") != PURPOSE:
        fail("not a schema 1 relock manifest")
    if m.get("series") != series or m.get("stamp") != stamp:
        fail(f"series {m.get('series')!r} / stamp {m.get('stamp')!r} do not match the tag ({series}, {stamp})")
    for key in ("base", "commit"):
        if not isinstance(m.get(key), str) or not HASH.fullmatch(m[key]):
            fail(f"bad {key}")
    message = m.get("message")
    if not isinstance(message, str) or not message.strip() or BAD_MESSAGE.search(message):
        fail("bad message")
    out = [f"base {m['base']}", f"commit {m['commit']}"] + check_files(art, series, m.get("files"), images)
    with open(message_out, "w", encoding="utf-8") as f:
        f.write(message)
    print("\n".join(out))


def main() -> None:
    args = sys.argv[1:]
    try:
        if len(args) >= 7 and args[0] == "write":
            write(args[1], args[2], args[3], args[4], args[5], args[6], args[7:])
        elif len(args) == 3 and args[0] == "precheck":
            precheck(args[1], args[2])
        elif len(args) >= 6 and args[0] == "check":
            check(args[1], args[2], args[3], args[4], args[5:])
        else:
            sys.exit("usage: relock-manifest.py write ... | precheck ... | check ...")  # exit 1
    except OSError as e:
        sys.exit(f"relock manifest: {e}")
    except (ValueError, AttributeError, TypeError, KeyError) as e:
        fail(f"unreadable: {e}")


if __name__ == "__main__":
    main()
