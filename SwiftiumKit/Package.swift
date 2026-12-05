// swift-tools-version: 6.0
import Foundation
import PackageDescription

// OCCT is required (STEP reading and the board STEP export). The ignored xcframework is built once with
// `python3 tools/build_occt.py`; a worktree links the main checkout's copy (docs/dev/setup.md).
guard FileManager.default.fileExists(atPath: Context.packageDirectory + "/Vendor/SwiftiumOCCT.xcframework") else {
    fatalError("SwiftiumKit/Vendor/SwiftiumOCCT.xcframework is missing: run `python3 tools/build_occt.py` (in a worktree, link the main checkout's copy: docs/dev/setup.md)")
}

// Dependency directions follow Architecture section 7.
let package = Package(
    name: "SwiftiumKit",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .executable(name: "swiftium", targets: ["swiftium"]),
        // Everything the app links, once. App test bundles use the app as host and link none
        // of it: a product linked by app and tests turns into a framework embedded beside a
        // static copy, giving two copies of each type in the process.
        .library(
            name: "SwiftiumKit",
            targets: [
                "SwiftiumModel", "SwiftiumGeometry", "AltiumFormats", "SwiftiumDerived", "SwiftiumSession", "SwiftiumSTEP", "SwiftiumRender", "SwiftiumBench",
                "SwiftiumEditor", "SwiftiumEditorLibrary", "SwiftiumEditorSchematic", "SwiftiumEditorPCB", "SwiftiumEditorWorkspace",
            ]),
        .library(name: "SwiftiumTestSupport", targets: ["SwiftiumTestSupport"]),
        // The Quick Look extensions' renderer (macOS app extensions, one process each): static, so the two extensions never
        // turn it into a shared framework. The app keeps linking SwiftiumKit only.
        .library(name: "SwiftiumPreview", type: .static, targets: ["SwiftiumPreview"]),
    ],
    targets: [
        .target(
            name: "SwiftiumSTEP", dependencies: ["SwiftiumOCCT", "SwiftiumModel", "SwiftiumDerived"],
            linkerSettings: [.linkedLibrary("c++")]),
        .target(name: "SwiftiumModel"),
        // Exact tick geometry (C4): a leaf with no imports at all.
        .target(name: "SwiftiumGeometry"),
        .target(name: "SwiftiumSQL"),
        .target(name: "SwiftiumFileIO"),
        .target(name: "AltiumContainer", dependencies: ["SwiftiumFileIO"]),
        .target(name: "SwiftiumZlib", publicHeadersPath: "include", linkerSettings: [.linkedLibrary("z")]),
        .target(name: "SwiftiumSQLite", publicHeadersPath: "include", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "AltiumFormats", dependencies: ["SwiftiumModel", "AltiumContainer", "SwiftiumZlib", "SwiftiumSQLite", "SwiftiumFileIO"]),
        .target(name: "SwiftiumEarcut", exclude: ["LICENSE", "PROVENANCE.md"], publicHeadersPath: "include"),
        .target(name: "SwiftiumClipper", exclude: ["LICENSE", "PROVENANCE.md"], publicHeadersPath: "include", cxxSettings: [.headerSearchPath(".")]),
        .target(name: "SwiftiumDerived", dependencies: ["SwiftiumModel", "SwiftiumGeometry", "SwiftiumEarcut", "SwiftiumClipper"], resources: [.copy("Resources/StrokeFonts.json")]),
        .target(name: "SwiftiumSession", dependencies: ["SwiftiumModel", "AltiumFormats", "AltiumContainer", "SwiftiumDerived", "SwiftiumFileIO", "SwiftiumSQL"]),
        .target(name: "SwiftiumRender", dependencies: ["SwiftiumDerived", "SwiftiumModel"]),
        .target(name: "SwiftiumBench"),
        .target(name: "SwiftiumPreview", dependencies: ["AltiumContainer", "AltiumFormats", "SwiftiumModel", "SwiftiumDerived", "SwiftiumRender"]),
        // Stage 2: UI session state (no SwiftUI, Render or Formats); the CLI never depends on these.
        .target(name: "SwiftiumEditor", dependencies: ["SwiftiumModel", "SwiftiumDerived", "SwiftiumSession"]),
        .target(name: "SwiftiumEditorLibrary", dependencies: ["SwiftiumEditor"]),
        .target(name: "SwiftiumEditorSchematic", dependencies: ["SwiftiumEditor"]),
        .target(name: "SwiftiumEditorPCB", dependencies: ["SwiftiumEditor"]),
        .target(
            name: "SwiftiumEditorWorkspace", dependencies: ["SwiftiumEditor", "SwiftiumEditorLibrary", "SwiftiumEditorSchematic", "SwiftiumEditorPCB"]),
        .executableTarget(
            name: "swiftium",
            dependencies: [
                "AltiumContainer", "AltiumFormats", "SwiftiumModel", "SwiftiumDerived", "SwiftiumSession", "SwiftiumBench", "SwiftiumRender", "SwiftiumSTEP",
            ]),
        .target(name: "SwiftiumTestSupport", dependencies: ["SwiftiumSQLite", "AltiumFormats", "SwiftiumModel"]),

        .testTarget(name: "SwiftiumSTEPTests", dependencies: ["SwiftiumSTEP", "SwiftiumDerived", "AltiumFormats", "AltiumContainer", "SwiftiumTestSupport"], resources: [.copy("Fixtures")]),
        .testTarget(name: "SwiftiumModelTests", dependencies: ["SwiftiumModel"]),
        .testTarget(name: "SwiftiumGeometryTests", dependencies: ["SwiftiumGeometry"]),
        .testTarget(name: "SwiftiumSQLTests", dependencies: ["SwiftiumSQL"], resources: [.copy("Fixtures")]),
        .testTarget(name: "AltiumContainerTests", dependencies: ["AltiumContainer", "SwiftiumTestSupport"]),
        .testTarget(name: "AltiumFormatsTests", dependencies: ["AltiumFormats", "AltiumContainer", "SwiftiumModel", "SwiftiumTestSupport"]),
        .testTarget(
            name: "SwiftiumDerivedTests",
            dependencies: ["SwiftiumDerived", "SwiftiumModel", "SwiftiumGeometry", "AltiumFormats", "AltiumContainer", "SwiftiumTestSupport"]),
        .testTarget(
            name: "SwiftiumSessionTests",
            dependencies: ["SwiftiumSession", "SwiftiumSQL", "SwiftiumModel", "SwiftiumDerived", "AltiumFormats", "AltiumContainer", "SwiftiumTestSupport"]),
        .testTarget(name: "SwiftiumRenderTests", dependencies: ["SwiftiumRender", "SwiftiumDerived", "SwiftiumGeometry", "SwiftiumModel", "SwiftiumSession", "AltiumFormats", "SwiftiumTestSupport"]),
        .testTarget(name: "SwiftiumPreviewTests", dependencies: ["SwiftiumPreview", "SwiftiumModel", "SwiftiumDerived", "AltiumFormats", "SwiftiumTestSupport"]),
        .testTarget(
            name: "SwiftiumBenchTests", dependencies: ["SwiftiumBench", "SwiftiumTestSupport"]),
        .testTarget(name: "SwiftiumEditorTests", dependencies: ["SwiftiumEditor", "AltiumFormats", "SwiftiumModel", "SwiftiumDerived", "SwiftiumSession"]),
        .testTarget(name: "SwiftiumEditorLibraryTests", dependencies: ["SwiftiumEditorLibrary", "SwiftiumEditor", "AltiumFormats", "SwiftiumModel", "SwiftiumDerived", "SwiftiumSession", "SwiftiumTestSupport"]),
        .testTarget(name: "SwiftiumEditorSchematicTests", dependencies: ["SwiftiumEditorSchematic", "SwiftiumEditor", "AltiumFormats", "SwiftiumModel", "SwiftiumDerived", "SwiftiumSession", "SwiftiumTestSupport"]),
        .testTarget(name: "SwiftiumEditorPCBTests", dependencies: ["SwiftiumEditorPCB", "AltiumFormats", "SwiftiumModel", "SwiftiumDerived", "SwiftiumSession", "SwiftiumTestSupport"]),
        .testTarget(
            name: "SwiftiumEditorWorkspaceTests",
            dependencies: ["SwiftiumEditorWorkspace", "SwiftiumEditor", "SwiftiumEditorLibrary", "SwiftiumEditorSchematic", "SwiftiumEditorPCB", "AltiumFormats", "SwiftiumModel", "SwiftiumDerived", "SwiftiumSession", "SwiftiumSQL", "SwiftiumRender", "SwiftiumSTEP", "SwiftiumTestSupport"]),
        .testTarget(name: "SwiftiumTestSupportTests", dependencies: ["SwiftiumTestSupport"]),
        // Runs the built swiftium binary; depending on it makes `swift test` build it.
        .testTarget(name: "SwiftiumCLITests", dependencies: ["swiftium", "SwiftiumBench", "SwiftiumModel", "SwiftiumTestSupport"]),
    ],
    // Clipper2 requires C++17.
    cxxLanguageStandard: .cxx17
)

package.targets.append(.binaryTarget(name: "SwiftiumOCCT", path: "Vendor/SwiftiumOCCT.xcframework"))

// Enforce module boundaries on every Swift target, including tests and the CLI.
for target in package.targets where target.type != .binary && !["SwiftiumSQLite", "SwiftiumZlib", "SwiftiumEarcut", "SwiftiumClipper"].contains(target.name) {
    target.swiftSettings = (target.swiftSettings ?? []) + [.enableUpcomingFeature("MemberImportVisibility")]
}
