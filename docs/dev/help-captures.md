# Help captures

The user help (`docs/user/`) shows screenshots of the app. They are regenerated from the app itself, driven by debug
launch arguments that open a project, select an object and open a panel, so a capture is repeatable.

## How a capture is driven

```mermaid
flowchart LR
    Copy[Disposable copy of a project] --> Launch[Launch with debug arguments]
    Launch --> State[Project, tab, selection, panel open]
    State --> Shot[Screenshot]
    Shot --> Help[docs/user page]
```

Each capture starts from a disposable copy of a project, because some hooks commit edits. The launch arguments bring the
app to the wanted state (open project and document, selected object, open panel, layer and camera settings), then the
screenshot is taken. The full list of launch arguments is in
[debug launch arguments](../ai-reference/gui-handoff.md#debug-launch-arguments).

| Argument family | Examples |
|---|---|
| Open | `-openProject <path>`, `-openDocument <name>`, `-openCatalog <path>`, `-openTemplate <folder.PrjTpl>` |
| Select and inspect | `-select kind:name`, `-properties YES -propertiesTab <name>`, `-pick <ref>` |
| PCB view | `-currentLayer`, `-hideLayers`, `-show3D YES -camera3D '...'`, `-highlightNet <net>` |
| Panels | `-showLayers`, `-showProblems`, `-findSimilar YES`, `-showLibrarySettings YES`, `-templatePage <page>` |
| Rule editor | `-openDocument "Design Rules" -select rule:<name> -editRule YES` |

Lists use plist syntax (`'("A","B")'`). A launch with file arguments writes no recent documents.

## iPad captures

iPad captures run on a booted iPad simulator and are always landscape.

1. Install the `Swiftium` scheme on the simulator.
2. Run `ScreenshotTests/testRotateLandscape` once: `simctl` cannot rotate the device.
3. Launch with the debug arguments, then take the screenshot:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun simctl launch <iPad-UUID> engineering.paralax.SwiftiumPreview -openProject <disposable-project-path>
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun simctl io <iPad-UUID> screenshot <private-output-path.png>
```

- Paths like `~/Documents/...` are relative to the app container; quote them (`'~/Documents/X.PrjTpl'`) so the shell does
  not expand `~` to the host home.
- Keep capture build folders separate from plain builds, and write outputs to private paths.
- Uninstalling the app from the simulator deletes all its documents, settings and recovery snapshots: copy what you need
  first, or use a disposable simulator.

`tools/capture_ui.py <simulator-udid> [output-dir]` is a separate, fixed capture: it boots an available iPad simulator,
runs `ScreenshotTests/testCapturePCB` through `xcodebuild test` and exports four PNGs (`01_board`, `02_pan_zoom`,
`03_layer_hidden`, `04_controls`) into a new directory (it refuses an existing one). It does not take debug arguments.

The `SwiftiumUITests/ScreenshotTests.swift` scenarios (some skip without their input files) are also
the iPad UI check.

## Mac captures

Mac captures go through the script `tools/capture-mac.sh`. It launches and drives the real Mac app and moves the real
cursor, so it runs only when the maintainer is away or gives a go.

`python3 tools/make_capture_inputs.py <capture-dir> <checkout>/resources` prepares the capture folder. The script exports 15 shots into `tools/captures/macos` (git-ignored): five website shots and the ten images of
`docs/user/img/` (same names). The capture folder holds the LimeSDR copy (`limesdr-usb-1v4/`) and two generated, public
inputs: `catalog/catalog.sqlite` (a small SQLite catalog of generic passive parts) and `Starter.PrjTpl` (a clean copy of a
sample template). Convert the ten help images to PNG under `docs/user/img/` (each at most 600 KB: `sips -Z 1800` or
`sips -s format png`) and look at each before committing.
