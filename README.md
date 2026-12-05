# Swiftium

Swiftium is a native electronics design tool for the Mac: schematics, libraries, PCB editing, 3D and manufacturing outputs. It works on Altium Designer projects directly, so Swiftium and Altium can share the same design without conversion.

## Platforms

- macOS 15 or later on Apple silicon.

## Documentation

- [User help](docs/user/index.md)
- [Developer manual](docs/dev/index.md)

## Download

Release builds are on the [GitHub releases page](https://github.com/ParalaXEngineering/swiftium/releases) of this repository.

## Build

You need Xcode on an Apple silicon Mac. Setup, build and test commands are in [docs/dev/setup.md](docs/dev/setup.md).
In short, from the repository root:

```sh
swift test --package-path SwiftiumKit
xcodebuild -project Swiftium.xcodeproj -scheme Swiftium -destination 'platform=macOS' build
```

STEP and the build need the Open CASCADE (OCCT) XCFramework, built once with `python3 tools/build_occt.py`
([tools/occt/README.md](tools/occt/README.md)).

## Licence

Swiftium is licensed under the [Mozilla Public License 2.0](LICENSE). Third-party components and their licences are listed in
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md). Contributions follow [CONTRIBUTING.md](CONTRIBUTING.md) (Developer
Certificate of Origin).

## Trademarks

Swiftium and its icon are trademarks of ParalaX Engineering; the licence does not grant trademark rights.

Altium and Altium Designer are trademarks of Altium Limited. Swiftium is not affiliated with or endorsed by Altium.
