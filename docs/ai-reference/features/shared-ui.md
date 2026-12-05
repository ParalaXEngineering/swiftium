# Shared UI package and restyle

Scope: how the app uses the `ParalaXSwiftUI` package (modals, command clusters, theme tokens) and the app's own
styling on top of it.

## Package

- The Swiftium app target depends on the public package `ParalaXSwiftUI`
  (`https://github.com/ParalaXEngineering/ParalaXSwiftUI.git`, up to next major from 1.2.0), pinned in
  `Swiftium.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`. It is the public copy of the private
  `paralax-swift-ui` (the owner's other apps keep the private one). SwiftiumKit does not import it; the hosted test target
  imports it through the host app.
- Modals: `ModalShell`, `ModalButtonStyle`, `ModalKeyHint`, `ModalLayout`, `View.modalSizing(_:)` and `\.modalWidth`
  come from the package. `ModalShell(icon:subtitle:...)` with an app icon name is an extension in
  `Swiftium/Workspace/SwiftiumIcon.swift`. App presets are `extension ModalLayout` (`recordEditor`). `PartPickerLayout`
  lives in `SwiftiumEditorWorkspace` with its own `threeColumnsFrom` (1000); `PartPickerTests` pins it to
  `ModalLayout.placePart.stackedBelow`. A prominent footer button fills with `accentFill` (light #0A63D6, dark #1F6FE5; white text above
  4.5:1).
- Command cluster and bar rows: `CommandCluster` and `FittingRows` (with `FittingRows.fit`/`maxCell`) come from the
  package. The bar builds `ParalaXAction` per render from `EditorCommand` + `CommandContext` (`ParalaXAction.init(_:_:)` and
  `CommandCluster.init(commands:context:columns:narrow:)` in `Swiftium/Workspace/SelectionBar.swift`); cell ids are
  `cluster-<id>` and `command-cluster`. `SelectionBar.clusterColumns` and `identityWidth(_:title:actions:)` live in the app
  (they use `CommandCluster.width`); their test is the hosted `narrowBarsKeepThePropertyColumns`. `FittingRows` caps a
  2-cell row (name, value) like a 3-cell one when the bar is narrow.
- `enum Inspector` forwards every token and the form metrics to `ParalaXTheme` (identical in light and dark); none is
  Swiftium-only.

## Restyle

- Accent: `PartPickerView`'s `Board.accent` is `ParalaXTheme.accent` (#0A63D6 light / #3D8BFF dark). No `AccentColor`
  asset exists, so `Color.accentColor` is the system accent.
- Layer rail: `.paralaxGlass(in: RoundedRectangle(cornerRadius: 16))` with a 12 pt gap to the top, right and bottom
  edges (`LayerRail.inset`, added to `LayerRail.reserved`), no leading divider. The canvas runs full width under the glass
  (`layerRail`); see [pcb-viewing](pcb-viewing.md) "Layer rail".
- Contrast: white text on a fill uses `ParalaXTheme.accentFill` (part picker selected row and numbered badges), `accent`
  only for tints and strokes.
- Selection bar: an opaque `.bar` strip; the cluster is the package's `CommandCluster`.
