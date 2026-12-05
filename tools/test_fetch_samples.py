#!/usr/bin/env python3
"""Offline checks for tools/fetch_samples.py: python3 tools/test_fetch_samples.py"""
import contextlib
import hashlib
import io
import json
import sys
import tarfile
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fetch_samples as fs


def zip_bytes(members):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        for name, data in members.items():
            z.writestr(name, data)
    return buf.getvalue()


class FetchSamplesTests(unittest.TestCase):
    def test_manifest_is_sane(self):
        manifest = json.loads(fs.MANIFEST.read_text())
        self.assertEqual(fs.check_manifest(manifest), [])
        for b in manifest["boards"]:
            self.assertTrue(b["files"], b["id"])
            self.assertTrue(all(f["sha256"] for f in b["files"].values()), b["id"])

    def test_check_manifest_catches_bad_entries(self):
        bad = {"schemaVersion": 1, "boards": [
            {"id": "a", "source": {"type": "git", "commit": "abc"}, "files": {"../x": {"src": "x", "sha256": "zz"}}},
            {"id": "a", "source": {"type": "url"}, "files": {"other/x": {"src": "/abs"}}}]}
        text = "\n".join(fs.check_manifest(bad))
        for needle in ("40 hex", "bad dest '../x'", "bad sha256", "duplicate id", "bad dest 'other/x'", "bad src"):
            self.assertIn(needle, text)

    def test_nested_zip_member(self):
        inner = zip_bytes({"dir/leaf.SchDoc": b"leaf"})
        outer = fs.open_archive(zip_bytes({"a/inner.zip": inner, "top.txt": b"top"}))
        opened = {}
        self.assertEqual(fs.read_nested(outer, "a/inner.zip!dir/leaf.SchDoc", opened), b"leaf")
        self.assertEqual(fs.read_nested(outer, "top.txt", opened), b"top")
        self.assertIn("a/inner.zip", opened)

    def test_tar_member_and_symlink_rejected(self):
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w") as t:
            info = tarfile.TarInfo("f.txt")
            info.size = 2
            t.addfile(info, io.BytesIO(b"hi"))
            link = tarfile.TarInfo("l")
            link.type, link.linkname = tarfile.SYMTYPE, "/etc/passwd"
            t.addfile(link)
        archive = fs.open_archive(buf.getvalue())
        self.assertEqual(fs.read_member(archive, "f.txt"), b"hi")
        with self.assertRaises(fs.FetchError):
            fs.read_member(archive, "l")

    def test_unsafe_member_paths_rejected(self):
        archive = fs.open_archive(zip_bytes({"ok": b"1"}))
        for name in ("../evil", "a/../../evil", "/etc/passwd", "C:\\evil", "a\\..\\..\\evil"):
            with self.assertRaises(fs.FetchError, msg=name):
                fs.read_member(archive, name)

    def test_lfs_pointer_resolved_on_github(self):
        pointer = fs.LFS_PREFIX + b"\noid sha256:00\nsize 3\n"
        calls = []
        real = fs.http_get
        fs.http_get = lambda url, out=None: calls.append(url) or (pointer if len(calls) == 1 else b"big")
        try:
            src = {"host": "github", "repo": "o/r", "commit": "c" * 40}
            self.assertEqual(fs.fetch_git(src, "d/a b.PcbDoc"), b"big")
        finally:
            fs.http_get = real
        self.assertEqual(calls, [f"https://raw.githubusercontent.com/o/r/{'c' * 40}/d/a%20b.PcbDoc",
                                 f"https://media.githubusercontent.com/media/o/r/{'c' * 40}/d/a%20b.PcbDoc"])

    def test_corrupt_archives_raise_fetch_error(self):
        data = bytearray(zip_bytes({"a.bin": b"x" * 1000}))
        data[40] ^= 0xFF  # inside the stored member: CRC mismatch on read
        with self.assertRaises(fs.FetchError):
            fs.read_nested(fs.open_archive(bytes(data)), "a.bin", {})
        with self.assertRaises(fs.FetchError):
            fs.open_archive(b"not an archive")
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz") as t:
            info = tarfile.TarInfo("f")
            info.size = 5000
            t.addfile(info, io.BytesIO(bytes(range(256)) * 20))
        with self.assertRaises(fs.FetchError):  # truncated gzip
            fs.read_nested(fs.open_archive(buf.getvalue()[:-200]), "f", {})

    def test_verify_checks_files_and_board_json(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            board = {"id": "b", "title": "t", "refs": [], "covers": "", "licence": "", "altium": "",
                     "source": {"type": "url", "url": "u", "page": "p"},
                     "files": {"design/x.SchDoc": {"src": "x", "sha256": hashlib.sha256(b"x").hexdigest()}}}
            manifest = tmp / "m.json"
            manifest.write_text(json.dumps({"schemaVersion": 1, "boards": [board]}))
            fs.write_atomic(tmp / "b/design/x.SchDoc", b"x")
            fs.write_atomic(tmp / "b/board.json", fs.board_json(board))
            run = lambda: fs.main(["--manifest", str(manifest), "--dest", str(tmp), "--verify"])
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(run(), 0)
                (tmp / "b/board.json").write_text("{}")
                self.assertEqual(run(), 1)

    def test_incompatible_flags_rejected(self):
        for extra in (["--verify"], ["--list"], ["--only", "urukul"]):
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                fs.main(["--freeze", "urukul"] + extra)

    def test_writes_refuse_symlinked_dest_dirs(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            outside = tmp / "outside"
            outside.mkdir()
            (outside / "victim").write_bytes(b"keep")
            (tmp / "dest/b").mkdir(parents=True)
            (tmp / "dest/b/design").symlink_to(outside)
            with self.assertRaises(fs.FetchError):
                fs.check_dest(tmp / "dest/b", "design/victim")
            self.assertEqual(fs.check_dest(tmp / "dest/b", "fab/x"), tmp / "dest/b/fab/x")
            self.assertEqual((outside / "victim").read_bytes(), b"keep")

    def test_short_read_against_content_length_fails(self):
        class Short(io.BytesIO):
            headers = {"Content-Length": "10240"}
            def __enter__(self): return self
            def __exit__(self, *exc): self.close()
        calls = []
        real_open, real_sleep = fs.urllib.request.urlopen, fs.time.sleep
        fs.urllib.request.urlopen = lambda req, timeout: calls.append(1) or Short(b"x" * 1024)
        fs.time.sleep = lambda s: None
        try:
            with self.assertRaises(fs.FetchError):
                fs.http_get("https://example.invalid/a")
            with tempfile.TemporaryFile() as out, self.assertRaises(fs.FetchError):
                fs.http_get("https://example.invalid/a", out)
        finally:
            fs.urllib.request.urlopen, fs.time.sleep = real_open, real_sleep
        self.assertEqual(len(calls), 6)  # 3 attempts each


if __name__ == "__main__":
    unittest.main()
