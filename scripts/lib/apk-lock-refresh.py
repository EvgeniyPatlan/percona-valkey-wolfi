"""apk-lock-refresh.py <lock> <out>: copy an apko lock file to <out>, with the entries of the locally built packages
recomputed from their apks.

The lock pins every package by the ranges and checksums of its three gzip members (signature, control, data). For
Wolfi packages those come from packages.wolfi.dev and stay as committed. Our own packages (a url that is a path, not
http(s)) are rebuilt in every run, and their control member (.PKGINFO) records the build-input commit (melange
--git-commit): any commit to the build scripts changes it, with the package contents unchanged. Their entries are
therefore taken from the apk just built: signature (empty for an unsigned apk), control, data and the Q1 checksum
(the control member's sha1, as apk computes it). Name, version and architecture must still match the lock: a
different package or version needs a relock. <lock> is never modified; <out> is written only on success. Paths in
the lock are read relative to the current directory. Stdlib only; run as `python3 -I`.
"""
import base64
import hashlib
import io
import json
import os
import sys
import tarfile
import zlib


def die(msg: str) -> None:
    sys.exit(f"apk-lock-refresh: {msg}")


def members(data: bytes) -> list[tuple[int, int]]:
    """(offset, length) of each gzip member of an apk."""
    out, off = [], 0
    while off < len(data):
        d = zlib.decompressobj(31)
        try:
            d.decompress(data[off:])
        except zlib.error as e:
            raise ValueError(f"not a gzip stream at byte {off}: {e}") from e
        if not d.eof:
            raise ValueError(f"truncated gzip member at byte {off}")
        n = len(data) - off - len(d.unused_data)
        out.append((off, n))
        off += n
    return out


def tar_names_and_pkginfo(member: bytes) -> tuple[list[str], dict]:
    raw = zlib.decompress(member, 31)
    names, info = [], {}
    with tarfile.open(fileobj=io.BytesIO(raw), mode="r:") as t:
        for m in t:
            names.append(m.name)
            if m.name == ".PKGINFO":
                for line in t.extractfile(m).read().decode().splitlines():
                    k, sep, v = line.partition(" = ")
                    if sep and k not in info:
                        info[k] = v
    return names, info


def b64(digest: bytes) -> str:
    return base64.b64encode(digest).decode()


def entry_from_apk(pkg: dict) -> dict:
    url = pkg["url"]
    try:
        with open(url, "rb") as f:
            data = f.read()
    except OSError as e:
        die(f"{pkg['name']}: cannot read {url} ({e.strerror}): not built in this run? relock the image")
    try:
        ms = members(data)
    except ValueError as e:
        die(f"{url}: {e}")
    if len(ms) == 3:
        sig, ctl, dat = ms
        names, _ = tar_names_and_pkginfo(data[sig[0]:sig[0] + sig[1]])
        if not names or not names[0].startswith(".SIGN."):
            die(f"{url}: three members but the first is not a signature")
    elif len(ms) == 2:
        sig, (ctl, dat) = None, ms
    else:
        die(f"{url}: {len(ms)} gzip members, expected 2 (unsigned) or 3")
    _, info = tar_names_and_pkginfo(data[ctl[0]:ctl[0] + ctl[1]])
    got = (info.get("pkgname"), info.get("pkgver"), info.get("arch"))
    want = (pkg["name"], pkg["version"], pkg["architecture"])
    if got != want:
        die(f"{url} is {'/'.join(map(str, got))}, the lock has {'/'.join(want)}: relock the image")
    def rng(m: tuple[int, int]) -> str:
        return f"bytes={m[0]}-{m[0] + m[1] - 1}"

    def part(m: tuple[int, int]) -> bytes:
        return data[m[0]:m[0] + m[1]]

    ctl_sha1 = hashlib.sha1(part(ctl)).digest()
    signature = (
        {"range": rng(sig), "checksum": "sha1-" + b64(hashlib.sha1(part(sig)).digest())}
        if sig else {"range": "", "checksum": ""}
    )
    return {
        **pkg,
        "signature": signature,
        "control": {"range": rng(ctl), "checksum": "sha1-" + b64(ctl_sha1)},
        "data": {"range": rng(dat), "checksum": "sha256-" + b64(hashlib.sha256(part(dat)).digest())},
        "checksum": "Q1" + b64(ctl_sha1),
    }


def is_local(pkg: dict) -> bool:
    """a package of the local apk repo: its url is a path (an entry without one is left as is)"""
    url = pkg.get("url") or ""
    return bool(url) and not url.startswith(("http://", "https://"))


def main(argv: list[str]) -> None:
    if len(argv) != 2:
        die("usage: apk-lock-refresh.py <lock> <out>")
    src, dst = argv
    try:
        with open(src) as f:
            lock = json.load(f)
    except (OSError, ValueError) as e:
        die(f"cannot read {src}: {e}")
    contents = lock.get("contents") if isinstance(lock, dict) else None
    if isinstance(contents, dict) and isinstance(contents.get("packages"), list):
        packages = [entry_from_apk(p) if is_local(p) else p for p in contents["packages"]]
        lock = {**lock, "contents": {**contents, "packages": packages}}
    tmp = dst + ".tmp"
    with open(tmp, "w") as f:
        json.dump(lock, f, indent=2)
        f.write("\n")
    os.replace(tmp, dst)


if __name__ == "__main__":
    main(sys.argv[1:])
