import hashlib
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import io

from build_occt import archive, install


class ArchiveTests(unittest.TestCase):
    def test_pinned_archive_validation_and_modified_source_reuse(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            original = root / 'original'
            original.mkdir()
            (original / 'source.txt').write_text('original')
            compressed = root / 'archive.tar.gz'
            with tarfile.open(compressed, 'w:gz') as output:
                output.add(original, arcname='library')
            checksum = hashlib.sha256(compressed.read_bytes()).hexdigest()
            extracted = archive('unused', checksum, compressed, root)
            self.assertEqual((extracted / 'source.txt').read_text(), 'original')
            (extracted / 'source.txt').write_text('user modification')
            archive('unused', checksum, compressed, root)
            self.assertEqual((extracted / 'source.txt').read_text(), 'user modification')
            with self.assertRaisesRegex(RuntimeError, 'checksum mismatch'):
                archive('unused', '0' * 64, compressed, root)

    def test_interrupted_download_leaves_retryable_cache(self):
        class Interrupted(io.BytesIO):
            def read(self, *args):
                if self.tell() > 0:
                    raise OSError('interrupted')
                return super().read(4)
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            payload = io.BytesIO()
            with tarfile.open(fileobj=payload, mode='w:gz') as output:
                info = tarfile.TarInfo('library/source.txt')
                info.size = 2
                output.addfile(info, io.BytesIO(b'ok'))
            data = payload.getvalue()
            checksum = hashlib.sha256(data).hexdigest()
            target = root / 'download.tar.gz'
            with patch('build_occt.urllib.request.urlopen', return_value=Interrupted(data)):
                with self.assertRaisesRegex(OSError, 'interrupted'):
                    archive('unused', checksum, target, root)
            self.assertFalse(target.exists())
            with patch('build_occt.urllib.request.urlopen', return_value=io.BytesIO(data)):
                extracted = archive('unused', checksum, target, root)
            self.assertEqual((extracted / 'source.txt').read_bytes(), b'ok')

    def test_install_replaces_a_linked_output_but_never_its_target(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            built, shared = root / 'built', root / 'main/Shared.xcframework'
            built.mkdir()
            (built / 'new').write_text('new')
            shared.mkdir(parents=True)
            (shared / 'old').write_text('old')
            link = root / 'worktree/Vendor/Shared.xcframework'
            link.parent.mkdir(parents=True)
            link.symlink_to(shared)
            install(built, link)
            self.assertFalse(link.is_symlink())
            self.assertEqual((link / 'new').read_text(), 'new')
            self.assertEqual((shared / 'old').read_text(), 'old')
            install(built, shared)
            self.assertEqual(sorted(x.name for x in shared.iterdir()), ['new'])


if __name__ == '__main__':
    unittest.main()
