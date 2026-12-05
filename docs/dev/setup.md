# Setup

How to get a working build of the app, the package and the CLI on a developer Mac, and what configuration and
secrets a developer needs. Bringing the product itself to a working state (libraries, catalogs, supplier keys) is the
[first-time setup](user-flows/first-time-setup.md) user flow.

## Requirements

| Need | Detail |
|---|---|
| Machine | A Mac on Apple silicon. The app targets macOS 15 and iPadOS/iOS 18 and the iPad builds and tests exist, but the release is macOS only; there is no Windows or Linux build. |
| Xcode | Xcode 27 (`LastUpgradeCheck = 2700`, `objectVersion = 90`), with Swift language mode 6.0 (`swift-tools-version: 6.0`, `SWIFT_VERSION = 6.0`). Installed at `/Applications/Xcode.app`. Prefix every Swift or Xcode command with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`: the Command Line Tools alone lack the Swift Testing macro plugin. |
| Python 3.12+ | Only to build the OCCT binary (STEP support and the build need it). Nothing is installed system-wide. |

## Repository layout

| Folder | Holds |
|---|---|
| `Swiftium/` | The app: SwiftUI views and Apple-only adapters (Metal canvases, file pickers, recovery view). |
| `Swiftium.xcodeproj` | The app project and its schemes; folder membership is filesystem-synchronized. |
| `SwiftiumKit/` | The Swift package: core targets, the five `SwiftiumEditor*` targets and the `swiftium` CLI. Sources in `SwiftiumKit/Sources/`, tests in `SwiftiumKit/Tests/<Module>Tests/`. |
| `tools/` | Repo scripts (OCCT build, perf check, doc checks, test map). |

## The shared UI package

The app target depends on the public package [ParalaXSwiftUI](https://github.com/ParalaXEngineering/ParalaXSwiftUI)
(MPL-2.0, up to next major from 1.2.0), pinned in
`Swiftium.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`; Xcode fetches it over HTTPS. `SwiftiumKit`
does not import the package; only the app (and the hosted tests through the app) do.

## OCCT (required)

STEP reads, the board STEP export and the build itself need the ignored binary `SwiftiumKit/Vendor/SwiftiumOCCT.xcframework`.
Build it once:

```sh
python3 tools/build_occt.py
```

`tools/occt/README.md` describes the build. `Package.swift` stops with a message naming this script when the framework is
missing. A git worktree has no copy (the framework is ignored): link the main checkout's:

```sh
mkdir -p SwiftiumKit/Vendor
ln -sfn /path/to/main/checkout/SwiftiumKit/Vendor/SwiftiumOCCT.xcframework SwiftiumKit/Vendor/SwiftiumOCCT.xcframework
```

## Build and run

From the repository root:

```sh
# Package tests (all core and editor targets)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path SwiftiumKit

# Mac app build
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project Swiftium.xcodeproj -scheme Swiftium -destination 'platform=macOS' build

# Hosted app tests (iPad simulator only)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project Swiftium.xcodeproj -scheme Swiftium -destination 'platform=iOS Simulator,id=<iPad-UUID>' -only-testing:SwiftiumAppTests -collect-test-diagnostics never test
```

The CLI is a package product: run `swift build -c release --show-bin-path` in `SwiftiumKit/` to find the built
`swiftium`. A copied release binary needs the `SwiftiumKit_SwiftiumDerived.bundle` from the same build folder beside it.

| Scheme | Use |
|---|---|
| `Swiftium` | Debug app; without `-only-testing` it also runs the UI tests. |
| `Swiftium Benchmarks` | Release build without debugger, for benchmarks. |
| `Swiftium Release` | The Release app (its tests build Debug). |

Signing is automatic with the team set on the app target, so a local Debug Mac run signs with that team (the Mac target has
no App Sandbox) or with your own team picked in Signing & Capabilities; simulator builds need no device signing. Running on a
physical device needs the maintainer's signing account (ParalaX Engineering); bundle identifiers are never changed to work around signing. macOS builds are for running the app; hosted tests run on the iPad simulator.

## Configuration and secrets

| What | Where it lives | Notes |
|---|---|---|
| Supplier API keys (DigiKey client ID and secret, Mouser API key) | The Keychain, service `engineering.paralax.swiftium.suppliers`, account = provider | Entered in Settings > Suppliers. On macOS the login keychain; on iPad "after first unlock, this device only". Never shown back, never written to a file. |
| SQL Server login for a live DbLib | The DbLib file's own connection string | Read on every connect and kept in memory only; never copied into settings, statuses or logs. Edited through the DbLib's Edit Connection sheet. |
| Library registry | A private, versioned `libraries.json` (version 1) at `~/Library/Application Support/Swiftium/libraries.json` | Paths and roles; access bookmarks are stored separately. Headless callers need an isolated config. |
| Recovery snapshots, save backups, output cache | `~/Library/Application Support/Swiftium/Recovery/`, `SaveBackups/`, `Outputs/` (`SupportFolder`) | Inside the app container on iPad. A test host, or a process with `SWIFTIUM_TEST_SUPPORT` set, uses a temp folder instead, so tests never touch the real one. |
| Debug launch arguments | `EditorSettings.store` | Launch hooks for captures and profiling: [help captures](help-captures.md). |

The Mac app runs without the App Sandbox (`ENABLE_APP_SANDBOX = NO`, Developer ID distribution), so macOS asks once per
protected location and project folders are writable. The iPad app is sandboxed and works through security-scoped
grants, so the grant code runs on both platforms (a no-op path on the Mac).

## Test prerequisites

- Ordinary package tests need nothing beyond the build. A test whose fixture is missing cancels with a reason.
- Tests that need sample boards cancel unless `SWIFTIUM_CORPUS` is set. Fetch the public boards with
  `python3 tools/fetch_samples.py` (into `resources/boards`) and set `SWIFTIUM_CORPUS=<repo>/resources/boards`; tests
  that need the data skip without it.
- Hosted app tests and UI scenarios need a booted iPad simulator; see [development](development.md#tests-to-run).
- Timing tests are skipped unless the process sees `SWIFTIUM_TIMING=1`.
- SwiftPM tests run in the machine's locale, hosted tests in `en_US`; a test that compares English number text must pass
  an explicit locale or stay hosted.
