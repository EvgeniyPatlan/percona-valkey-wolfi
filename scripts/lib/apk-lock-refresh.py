"""apk-lock-refresh.py <lock> <out>: copy an apko lock file to <out>, with the entries of the locally built packages
recomputed from their apks.

The lock pins every package by the ranges and checksums of its three gzip members (signature, control, data). For
Wolfi packages those come from packages.wolfi.dev and stay as committed. Our own packages (a url that is a path, not
http(s)) are rebuilt in every run, and their control member (.PKGINFO) records the build-input commit (melange
--git-commit): any commit to the build scripts changes it, with the package contents unchanged. Their entries are
therefore taken from the apk just built, which must be signed: signature, control, data and the Q1 checksum (the
control member's sha1, as apk computes it). Name, version and architecture must still match the lock: a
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


def tar_names_and_pkginfo(url: str, member: bytes) -> tuple[list[str], dict]:
    """the entry names of a gzip member's tar, and its .PKGINFO as a dict (first value of each key)"""
    names, info = [], {}
    try:
        raw = zlib.decompress(member, 31)
        with tarfile.open(fileobj=io.BytesIO(raw), mode="r:") as t:
            for m in t:
                names.append(m.name)
                if m.name == ".PKGINFO":
                    for line in t.extractfile(m).read().decode().splitlines():
                        k, sep, v = line.partition(" = ")
                        if sep and k not in info:
                            info[k] = v
    except (zlib.error, tarfile.TarError, UnicodeDecodeError, AttributeError) as e:
        die(f"{url}: not a valid apk member ({e})")
    return names, info


def b64(digest: bytes) -> str:
    return base64.b64encode(digest).decode()


def read_members(url: str, name: str) -> tuple[bytes, tuple, tuple, tuple]:
    """the apk at <url> and its signature, control and data members; a signed apk is required"""
    try:
        with open(url, "rb") as f:
            data = f.read()
    except OSError as e:
        die(f"{name}: cannot read {url} ({e.strerror}): not built in this run? relock the image")
    try:
        ms = members(data)
    except ValueError as e:
        die(f"{url}: {e}")
    if len(ms) != 3:
        die(f"{url}: {len(ms)} gzip member(s); a package built here is signed (signature, control, data): not signed?")
    sig, ctl, dat = ms
    names, _ = tar_names_and_pkginfo(url, data[sig[0]:sig[0] + sig[1]])
    if not names or not names[0].startswith(".SIGN."):
        die(f"{url}: the first member is not a signature (.SIGN.*): not signed?")
    return data, sig, ctl, dat


def entry_from_apk(pkg: dict) -> dict:
    try:
        url, want = pkg["url"], (pkg["name"], pkg["version"], pkg["architecture"])
    except KeyError as e:
        die(f"lock entry {pkg.get('name', pkg)} has no {e}: relock the image")
    data, sig, ctl, dat = read_members(url, want[0])
    _, info = tar_names_and_pkginfo(url, data[ctl[0]:ctl[0] + ctl[1]])
    got = (info.get("pkgname"), info.get("pkgver"), info.get("arch"))
    if got != want:
        die(f"{url} is {'/'.join(map(str, got))}, the lock has {'/'.join(want)}: relock the image")

    def rng(m: tuple[int, int]) -> str:
        return f"bytes={m[0]}-{m[0] + m[1] - 1}"

    def sha(algo: str, m: tuple[int, int]) -> bytes:
        return hashlib.new(algo, data[m[0]:m[0] + m[1]]).digest()

    ctl_sha1 = sha("sha1", ctl)
    return {
        **pkg,
        "signature": {"range": rng(sig), "checksum": "sha1-" + b64(sha("sha1", sig))},
        "control": {"range": rng(ctl), "checksum": "sha1-" + b64(ctl_sha1)},
        "data": {"range": rng(dat), "checksum": "sha256-" + b64(sha("sha256", dat))},
        "checksum": "Q1" + b64(ctl_sha1),
    }


def is_local(pkg: dict) -> bool:
    """a package of the local apk repo: its url is a plain path. Wolfi's http(s) entries and entries without a url are
    left as they are; any other scheme (file://...) fails: a lock made here never has one."""
    url = pkg.get("url") or ""
    if url.startswith(("http://", "https://")) or not url:
        return False
    if "://" in url:
        die(f"{pkg.get('name')}: unexpected url {url}: relock the image")
    return True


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
    try:
        with open(tmp, "w") as f:
            json.dump(lock, f, indent=2)
            f.write("\n")
        os.replace(tmp, dst)
    except OSError as e:
        if os.path.exists(tmp):
            os.remove(tmp)
        die(f"cannot write {dst}: {e}")


if __name__ == "__main__":
    main(sys.argv[1:])
