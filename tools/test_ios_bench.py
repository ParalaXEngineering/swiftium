"""Check benchmark staging and the Xcode invocation without a device or signing."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class IOSBenchTests(unittest.TestCase):
    def test_staging_and_hosted_test_selection(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            (repo / "tools").mkdir()
            script = repo / "tools/ios-bench.sh"
            shutil.copyfile(Path(__file__).with_name("ios-bench.sh"), script)
            corpus = repo / "resources/boards"
            (corpus / "board dir").mkdir(parents=True)
            (corpus / "board dir/test.PcbDoc").write_bytes(b"fixture")
            dest = repo / "SwiftiumDeviceBenchTests/Corpus"
            dest.mkdir(parents=True)
            (dest / ".gitkeep").touch()
            (dest / "previous").write_text("keep until inputs are valid")
            bin_dir = repo / "bin"
            bin_dir.mkdir()
            for name, body in {
                "git": "echo test-commit",
                "xcodebuild": 'printf "%s\\n" "$@" "$TEST_RUNNER_SWIFTIUM_COMMIT" "$TEST_RUNNER_SWIFTIUM_BENCH_REQUIRED"; exit 7',
            }.items():
                command = bin_dir / name
                command.write_text("#!/bin/sh\n" + body + "\n")
                command.chmod(0o755)
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", SWIFTIUM_CORPUS=str(corpus))

            def run(path):
                return subprocess.run(["sh", str(script), "device-id", "team-id", path],
                                      env=env, capture_output=True, text=True)

            for path, status in [("../outside.PcbDoc", 64), ("/absolute.PcbDoc", 64),
                                 ("missing.PcbDoc", 66), ("manifest.txt", 64)]:
                self.assertEqual(run(path).returncode, status)
                self.assertTrue((dest / "previous").exists())
            result = run("board dir/test.PcbDoc")
            self.assertEqual(result.returncode, 7, result.stderr)
            self.assertEqual((dest / "board dir/test.PcbDoc").read_bytes(), b"fixture")
            self.assertEqual((dest / "manifest.txt").read_text(), "board dir/test.PcbDoc\n")
            self.assertTrue((dest / ".gitkeep").exists())
            self.assertFalse((dest / "previous").exists())
            self.assertEqual(result.stdout.splitlines(), [
                "test", "-project", str(repo / "Swiftium.xcodeproj"), "-scheme", "Swiftium Benchmarks",
                "-destination", "id=device-id", "-only-testing:SwiftiumDeviceBenchTests",
                "-allowProvisioningUpdates", "DEVELOPMENT_TEAM=team-id", "test-commit", "1",
            ])


if __name__ == "__main__":
    unittest.main()
