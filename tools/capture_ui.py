#!/usr/bin/env python3
"""Run PCB screenshot UI tests on an existing iOS simulator and export attachments.
Usage: python3 tools/capture_ui.py <simulator-udid> [output-directory]
The output directory must not exist; failed runs retain their result bundle.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import uuid

ROOT = Path(__file__).resolve().parent.parent
SHOTS = ("01_board", "02_pan_zoom", "03_layer_hidden", "04_controls")


def test_command(device, output):
    return ["xcodebuild", "test", "-project", str(ROOT / "Swiftium.xcodeproj"),
            "-scheme", "Swiftium", "-destination", f"platform=iOS Simulator,id={device}",
            "-only-testing:SwiftiumUITests/ScreenshotTests/testCapturePCB",
            "-parallel-testing-enabled", "NO", "-resultBundlePath", str(output / "run.xcresult"),
            "-derivedDataPath", str(output / "DerivedData"), "CODE_SIGNING_ALLOWED=YES", "CODE_SIGN_IDENTITY=-"]


def export_screenshots(export, output):
    found = set()
    for test in json.loads((export / "manifest.json").read_text()):
        for attachment in test.get("attachments", []):
            name = attachment.get("suggestedHumanReadableName", "")
            key = next((key for key in SHOTS if name.startswith(key)), None)
            if key is None:
                continue
            source = (export / attachment["exportedFileName"]).resolve()
            if not source.is_relative_to(export.resolve()) or source.suffix.lower() != ".png":
                raise ValueError("Invalid screenshot attachment path")
            if key in found:
                raise ValueError(f"Duplicate screenshot: {key}")
            shutil.copyfile(source, output / f"{key}.png")
            found.add(key)
    if found != set(SHOTS):
        raise ValueError(f"Missing screenshots: {sorted(set(SHOTS) - found)}")


def main(args):
    if not 1 <= len(args) <= 2:
        raise ValueError(__doc__)
    device = str(uuid.UUID(args[0])).upper()
    output = Path(args[1]).resolve() if len(args) == 2 else ROOT / "ui-captures" / str(uuid.uuid4())
    if output.exists():
        raise ValueError(f"Output already exists: {output}")
    env = dict(os.environ, DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer")
    listing = subprocess.run(["xcrun", "simctl", "list", "devices", "available", "-j"],
                             env=env, check=True, capture_output=True, text=True)
    devices = [item for group in json.loads(listing.stdout)["devices"].values() for item in group]
    simulator = next((item for item in devices if item["udid"].upper() == device), None)
    if simulator is None:
        raise ValueError(f"Available simulator not found: {device}")
    if simulator["state"] != "Booted":
        subprocess.run(["xcrun", "simctl", "boot", device], env=env, check=True)
    subprocess.run(["xcrun", "simctl", "bootstatus", device, "-b"], env=env, check=True)
    output.mkdir(parents=True)
    subprocess.run(test_command(device, output), env=env, check=True)
    export = output / "attachments"
    subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", str(output / "run.xcresult"),
                    "--output-path", str(export)], env=env, check=True)
    export_screenshots(export, output)
    print(f"Four screenshots: {output}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except subprocess.CalledProcessError as error:
        print(f"Capture failed: {error}", file=sys.stderr)
        sys.exit(error.returncode)
    except (ValueError, OSError, KeyError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
