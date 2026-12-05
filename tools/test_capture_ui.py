import json
from pathlib import Path
import tempfile
import subprocess
import unittest
from unittest.mock import patch

import capture_ui


class CaptureTests(unittest.TestCase):
    def test_command_keeps_paths_and_destination_as_single_arguments(self):
        out = Path("/tmp/screens with spaces")
        command = capture_ui.test_command("ABC", out)
        self.assertEqual(command[command.index("-destination") + 1], "platform=iOS Simulator,id=ABC")
        self.assertEqual(command[command.index("-resultBundlePath") + 1], str(out / "run.xcresult"))
        self.assertIn("-only-testing:SwiftiumUITests/ScreenshotTests/testCapturePCB", command)

    def test_rejects_invalid_input_without_running_xcode(self):
        with patch("capture_ui.subprocess.run") as run:
            with self.assertRaises(ValueError):
                capture_ui.main(["not-a-udid"])
            run.assert_not_called()

    def test_xcode_failure_stops_before_export(self):
        device = "00000000-0000-0000-0000-000000000001"
        listing = subprocess.CompletedProcess([], 0, stdout=json.dumps({"devices": {"iOS": [dict(udid=device, state="Booted")]}}))
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory) / "capture"
            failure = subprocess.CalledProcessError(65, ["xcodebuild"])
            with patch("capture_ui.subprocess.run", side_effect=[listing, subprocess.CompletedProcess([], 0), failure]) as run:
                with self.assertRaises(subprocess.CalledProcessError) as result:
                    capture_ui.main([device, str(out)])
                self.assertEqual(result.exception.returncode, 65)
                self.assertEqual(run.call_count, 3)
                self.assertTrue(out.exists())

    def test_exports_complete_set_and_fails_missing_attachment(self):
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory)
            export = out / "attachments"
            export.mkdir()
            attachments = []
            for index, name in enumerate(capture_ui.SHOTS):
                filename = f"{index}.png"
                (export / filename).write_bytes(b"png-test")
                attachments.append(dict(suggestedHumanReadableName=name + "_screenshot", exportedFileName=filename))
            manifest = export / "manifest.json"
            manifest.write_text(json.dumps([dict(attachments=attachments)]))
            capture_ui.export_screenshots(export, out)
            self.assertEqual(len(list(out.glob("*.png"))), 4)
            manifest.write_text(json.dumps([dict(attachments=attachments[:1])]))
            with self.assertRaisesRegex(ValueError, "Missing screenshots"):
                capture_ui.export_screenshots(export, out)


if __name__ == "__main__":
    unittest.main()
