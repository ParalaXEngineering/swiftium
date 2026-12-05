#!/usr/bin/env python3
"""Re-create the Swiftium sample corpus from its public sources (stdlib only).

    python3 tools/fetch_samples.py                 # fetch every board into <repo>/resources/boards
    python3 tools/fetch_samples.py --only urukul   # some boards
    python3 tools/fetch_samples.py --verify        # hash check only, no network
    python3 tools/fetch_samples.py --list

Layout per board: <dest>/<id>/board.json (generated), design/ (Altium project, relative
paths kept), fab/ (manufacturer outputs), 3d/ (whole-board STEP).

Manifest (tools/samples/manifest.json), schemaVersion 1:

    {"schemaVersion": 1, "boards": [{
        "id", "title", "refs": [...], "covers", "licence", "altium",
        "source": {"type": "git", "host": "github"|"gitlab", "repo": "owner/name", "commit": "<40 hex>"}
                | {"type": "url", "url": "...", "page": "<human download page>"}     (zip/tar archive)
                | {"type": "gdrive", "id": "...", "page": "..."},
        "files": {"<dest under the board dir>": {"src": "<repo path | archive member, nested with '!'>",
                                                 "sha256": "<hex>"}}}]}

A multi-source board replaces "source" with "sources": {"<origin>": <git source>, ...} and
names its origin per file: {"source": "<origin>", "src": ..., "sha256": ...}.

Git files come from the raw URL at the pinned commit (Git LFS pointers are resolved through
the GitHub media URL). Archives are downloaded once to --cache as <id>.archive and read in
memory. Every written file is checked against its sha256. --freeze ID (developers adding a
board) downloads the sources and fills missing sha256 values in the manifest.
"""
import argparse
import concurrent.futures
import hashlib
import http.client
import io
import json
import os
import re
import stat
import sys
import tarfile
import tempfile
import time
import urllib.parse
import urllib.request
import zipfile
import zlib
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
MANIFEST = REPO / "tools" / "samples" / "manifest.json"
MAX_MEMBER = 1 << 30
LFS_PREFIX = b"version https://git-lfs.github.com/spec/v1"
# Raised by zipfile/tarfile/gzip on corrupt or truncated archives.
ARCHIVE_ERRORS = (zipfile.BadZipFile, tarfile.TarError, EOFError, zlib.error, OSError)
UMASK = os.umask(0o022)
os.umask(UMASK)
BOARD_KEYS = ("id", "title", "source", "sources", "licence", "altium", "refs", "covers")


class FetchError(Exception):
    pass


def default_cache():
    base = Path.home() / ("Library/Caches" if sys.platform == "darwin" else ".cache")
    return base / "swiftium-samples"


def http_get(url, out=None):
    """Return the body (or stream it into the open file `out`), retrying transient failures."""
    req = urllib.request.Request(url, headers={"User-Agent": "swiftium-fetch-samples/1"})
    for attempt in range(3):
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                expected = r.headers.get("Content-Length")
                if out is None:
                    data = r.read()
                    got = len(data)
                else:
                    out.seek(0)
                    out.truncate()
                    got = 0
                    while chunk := r.read(1 << 20):
                        out.write(chunk)
                        got += len(chunk)
                    data = None
                if expected is not None and got != int(expected):
                    raise http.client.IncompleteRead(b"", int(expected) - got)
                return data
        except (OSError, http.client.HTTPException) as e:  # URLError/HTTPError are OSErrors; IncompleteRead is not
            code = getattr(e, "code", None)
            if attempt == 2 or (code is not None and code < 500 and code != 429):
                raise FetchError(f"download failed: {url}: {e}") from e
            time.sleep(2 ** attempt)


def safe_rel(path):
    """True for a relative path with no '..' or absolute/drive component."""
    p = path.replace("\\", "/")
    return bool(p) and not p.startswith("/") and not re.match(r"^[A-Za-z]:", p) \
        and ".." not in p.split("/")


def git_url(src, path):
    quoted = "/".join(urllib.parse.quote(s) for s in path.split("/"))
    if src["host"] == "github":
        return f"https://raw.githubusercontent.com/{src['repo']}/{src['commit']}/{quoted}"
    if src["host"] == "gitlab":
        return f"https://gitlab.com/{src['repo']}/-/raw/{src['commit']}/{quoted}"
    raise FetchError(f"unknown git host {src['host']!r}")


def fetch_git(src, path):
    data = http_get(git_url(src, path))
    if data.startswith(LFS_PREFIX):
        if src["host"] != "github":
            raise FetchError(f"Git LFS pointer on {src['host']} not supported: {path}")
        quoted = "/".join(urllib.parse.quote(s) for s in path.split("/"))
        data = http_get(f"https://media.githubusercontent.com/media/{src['repo']}/{src['commit']}/{quoted}")
    return data


def open_archive(data):
    """Open zip or tar bytes (or a file path) as (kind, handle)."""
    try:
        f = open(data, "rb") if isinstance(data, Path) else io.BytesIO(data)
        if zipfile.is_zipfile(f):
            return "zip", zipfile.ZipFile(f)
        f.seek(0)
        return "tar", tarfile.open(fileobj=f)
    except ARCHIVE_ERRORS as e:
        raise FetchError(f"not a valid zip or tar archive ({type(e).__name__})") from None


def read_member(archive, name):
    kind, h = archive
    if not safe_rel(name):
        raise FetchError(f"unsafe member path: {name!r}")
    if kind == "zip":
        info = h.getinfo(name)
        if stat.S_ISLNK(info.external_attr >> 16):
            raise FetchError(f"symlink member rejected: {name}")
        if info.file_size > MAX_MEMBER:
            raise FetchError(f"member too large: {name}")
        return h.read(info)
    info = h.getmember(name)
    if not info.isfile():
        raise FetchError(f"non-regular member rejected: {name}")
    if info.size > MAX_MEMBER:
        raise FetchError(f"member too large: {name}")
    return h.extractfile(info).read()


def read_nested(root, src, opened):
    """Read 'a.zip!b.zip!c' from the opened root archive; `opened` caches inner archives."""
    parts = src.split("!")
    archive = root
    try:
        for i, part in enumerate(parts[:-1]):
            key = "!".join(parts[: i + 1])
            if key not in opened:
                opened[key] = open_archive(read_member(archive, part))
            archive = opened[key]
        return read_member(archive, parts[-1])
    except KeyError:
        raise FetchError(f"member not in archive: {src}") from None
    except ARCHIVE_ERRORS as e:
        raise FetchError(f"corrupt archive data reading {src} ({e})") from None


def cache_archive(board, cache):
    """Return the cached archive path, downloading it if absent."""
    src = board["source"]
    path = cache / f"{board['id']}.archive"
    if path.exists():
        return path
    url = src["url"] if src["type"] == "url" else \
        f"https://drive.usercontent.google.com/download?id={src['id']}&export=download&confirm=t"
    cache.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=cache, prefix=f".{board['id']}-", suffix=".part")
    try:
        with os.fdopen(fd, "wb") as f:
            http_get(url, f)
        open_archive(Path(tmp))[1].close()
        os.replace(tmp, path)
    except BaseException as e:
        os.unlink(tmp)
        if isinstance(e, FetchError):
            raise FetchError(f"{e}; download it manually from {src['page']} and save it as {path}") from None
        raise
    return path


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def write_atomic(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".tmp-")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.chmod(tmp, 0o666 & ~UMASK)  # mkstemp creates 0600
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def check_dest(root, rel):
    """Reject a destination whose path below `root` passes through a symlink (it could write outside)."""
    p = root.parent
    for part in Path(root.name, rel).parts:
        p = p / part
        if p.is_symlink():
            raise FetchError(f"refusing to write through symlink {p}")
    return root / rel


def check_manifest(manifest):
    """Return a list of schema problems (empty when the manifest is sane)."""
    errors, ids = [], set()
    if manifest.get("schemaVersion") != 1:
        errors.append("schemaVersion must be 1")
    for b in manifest.get("boards", []):
        bid = b.get("id", "?")
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", bid) or bid in ids:
            errors.append(f"bad or duplicate id {bid!r}")
        ids.add(bid)
        if ("source" in b) == ("sources" in b):
            errors.append(f"{bid}: needs exactly one of source/sources")
        for src in [b["source"]] if "source" in b else b.get("sources", {}).values():
            if src.get("type") == "git" and not re.fullmatch(r"[0-9a-f]{40}", src.get("commit", "")):
                errors.append(f"{bid}: git commit must be 40 hex")
        for d, f in b.get("files", {}).items():
            if not safe_rel(d) or d.split("/")[0] not in ("design", "fab", "3d") or "/" not in d:
                errors.append(f"{bid}: bad dest {d!r}")
            if f.get("sha256") and not re.fullmatch(r"[0-9a-f]{64}", f["sha256"]):
                errors.append(f"{bid}: bad sha256 for {d}")
            if "sources" in b and f.get("source") not in b["sources"]:
                errors.append(f"{bid}: unknown source for {d}")
            if not safe_rel(f.get("src", "").replace("!", "/")):
                errors.append(f"{bid}: bad src for {d}")
    return errors


def board_json(board):
    meta = {k: board[k] for k in BOARD_KEYS if k in board}
    return (json.dumps(meta, indent=2, ensure_ascii=False) + "\n").encode()


def bad_files(board, root):
    return [d for d, f in board["files"].items()
            if not f.get("sha256") or not (root / d).is_file() or sha256_file(root / d) != f["sha256"]]


def sync_board(board, dest, cache, freeze):
    """Fetch missing or mismatching files; return a summary line. Raises FetchError."""
    root = dest / board["id"]
    todo = bad_files(board, root)
    if not (root / "board.json").is_file() or (root / "board.json").read_bytes() != board_json(board):
        write_atomic(check_dest(root, "board.json"), board_json(board))
    if not todo:
        return "verified, skipped"
    missing = [d for d in todo if not board["files"][d].get("sha256")]
    if missing and not freeze:
        raise FetchError(f"{len(missing)} file(s) have no sha256 (run --freeze {board['id']})")

    def store(d, data):
        f = board["files"][d]
        digest = hashlib.sha256(data).hexdigest()
        if not f.get("sha256"):
            f["sha256"] = digest
        elif digest != f["sha256"]:
            raise FetchError(f"sha256 mismatch for {d} (src {f['src']})")
        write_atomic(check_dest(root, d), data)

    if "sources" in board or board["source"]["type"] == "git":
        def one(d):
            f = board["files"][d]
            src = board["sources"][f["source"]] if "sources" in board else board["source"]
            try:
                store(d, fetch_git(src, f["src"]))
            except FetchError as e:
                raise FetchError(f"{e}; source {git_url(src, f['src'])}") from None
        with concurrent.futures.ThreadPoolExecutor(8) as pool:
            list(pool.map(one, todo))
    else:
        path = cache_archive(board, cache)
        try:
            opened, archive = {}, open_archive(path)
            for d in todo:
                store(d, read_nested(archive, board["files"][d]["src"], opened))
        except FetchError as e:
            raise FetchError(f"{e}; source {board['source'].get('url') or board['source']['id']}, "
                             f"manual download page {board['source']['page']}, cached archive {path} (delete it to re-download)") from None
    return f"fetched {len(todo)} file(s)"


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--dest", type=Path, default=REPO / "resources/boards")
    ap.add_argument("--cache", type=Path, default=default_cache())
    ap.add_argument("--manifest", type=Path, default=MANIFEST)
    ap.add_argument("--only", help="comma-separated board ids")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--verify", action="store_true", help="hash check only, no network")
    ap.add_argument("--freeze", metavar="ID", help="fill missing sha256 values for one board")
    a = ap.parse_args(argv)
    if a.freeze and (a.verify or a.list or a.only):
        ap.error("--freeze cannot be combined with --verify, --list or --only")

    manifest = json.loads(a.manifest.read_text())
    problems = check_manifest(manifest)
    if problems:
        sys.exit("manifest problems:\n  " + "\n  ".join(problems))
    boards = manifest["boards"]
    wanted = a.freeze.split(",") if a.freeze else a.only.split(",") if a.only else None
    if wanted:
        unknown = set(wanted) - {b["id"] for b in boards}
        if unknown:
            ap.error(f"unknown board id(s): {', '.join(sorted(unknown))}")
        boards = [b for b in boards if b["id"] in wanted]

    failed = 0
    for b in boards:
        if a.list:
            src = b.get("source") or {"type": "multi", "repo": ", ".join(b["sources"])}
            print(f"{b['id']:24} {len(b['files']):4} files  {src['type']}: {src.get('repo') or src.get('url') or src.get('id')}")
            continue
        try:
            if a.verify:
                bad = bad_files(b, a.dest / b["id"])
                bj = a.dest / b["id"] / "board.json"
                if not bj.is_file() or bj.read_bytes() != board_json(b):
                    bad.append("board.json")
                if bad:
                    raise FetchError(f"{len(bad)} file(s) missing or wrong, e.g. {bad[0]}")
                line = "ok"
            else:
                line = sync_board(b, a.dest, a.cache, bool(a.freeze))
        except FetchError as e:
            failed += 1
            line = f"FAILED: {e}"
        size = sum((a.dest / b["id"] / d).stat().st_size for d in b["files"] if (a.dest / b["id"] / d).is_file())
        print(f"{b['id']:24} {len(b['files']):4} files {size / 1e6:8.1f} MB  {line}", flush=True)

    if a.freeze:
        write_atomic(a.manifest, (json.dumps(manifest, indent=1, ensure_ascii=False) + "\n").encode())
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
