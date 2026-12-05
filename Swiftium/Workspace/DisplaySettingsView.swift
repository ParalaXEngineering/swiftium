import SwiftUI
import SwiftiumEditorSchematic
import UniformTypeIdentifiers
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftiumEditor
import SwiftiumEditorLibrary

struct EditorSettingsView: View {
    @AppStorage(EditorSettings.unitKey, store: EditorSettings.store) private var unit = LengthUnit.mil
    @AppStorage(EditorSettings.gridKey(.mil), store: EditorSettings.store) private var milGrid = EditorSettings.standardGrid.mil
    @AppStorage(EditorSettings.gridKey(.mm), store: EditorSettings.store) private var mmGrid = EditorSettings.standardGrid.mm
    @AppStorage(EditorSettings.solderKey, store: EditorSettings.store) private var solder = EditorSettings.standardSolder
    @AppStorage(EditorSettings.pasteKey, store: EditorSettings.store) private var paste = 0
    @AppStorage(EditorSettings.repourKey, store: EditorSettings.store) private var repours = true
    @AppStorage(EditorSettings.rotationStepKey, store: EditorSettings.store) private var rotationStep = 90.0

    @State private var choosingTemplate = false
    @State private var templateName = "None"
    @State private var templateError: String?
    @State private var gpuFeatures = EditorSettings.gpuFeatures()
    @AppStorage(EditorSettings.sheetSizeKey, store: EditorSettings.store) private var sheetSize = SchematicSheetSize.a4
    var body: some View {
        Form {
            Section {
                Picker("Units", selection: $unit) { ForEach(LengthUnit.allCases, id: \.self) { Text($0.rawValue) } }
                grid("Snap grid (mil)", $milGrid, .mil)
                grid("Snap grid (mm)", $mmGrid, .mm)
            } header: { Text("New Tabs") }
            Section("New Schematic Sheets") {
                LabeledContent("Default template", value: templateName)
                Button("Choose Template…") { choosingTemplate = true }
                Button("None") { try? EditorSettings.setTemplate(nil); templateName = "None" }
                Picker("Sheet size without template", selection: $sheetSize) { ForEach(SchematicSheetSize.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                if let templateError { Text(templateError).foregroundStyle(.red) }
            }
            Section {
                LengthRow(title: "Solder mask", ticks: $solder, unit: unit)
                LengthRow(title: "Paste mask", ticks: $paste, unit: unit)
            } header: { Text("Default Mask Expansion") } footer: {
                Text("Pads whose mask follows the rule use these values where no design rule applies, as in footprint libraries.")
            }
            Section("PCB") {
                Toggle("Repour polygons after modification", isOn: $repours).accessibilityIdentifier("settings-repour-after-modification")
                LabeledContent("Rotation step (degrees)") {
                    TextField("Rotation step", value: $rotationStep, format: .number).multilineTextAlignment(.trailing).frame(width: 80)
                        .accessibilityIdentifier("settings-rotation-step")
                        .onChange(of: rotationStep) { if !(rotationStep > 0 && rotationStep < 360) { rotationStep = 90 } }
                }
            }
            Section {
                ForEach(EditorSettings.GpuFeature.allCases, id: \.self) { feature in
                    Toggle(feature.title, isOn: Binding(get: { gpuFeatures.contains(feature) }, set: {
                        EditorSettings.setGpuFeature(feature, enabled: $0); gpuFeatures = EditorSettings.gpuFeatures(); EditorSettings.applyGpuFeatures()
                    }))
                }
            } header: { Text("GPU") } footer: {
                if !MetalPCBRenderer.isAvailable { Text("No Metal device") }
            }
            .disabled(!MetalPCBRenderer.isAvailable)
        }
        .formStyle(.grouped)
        .task { do { templateName = try EditorSettings.template()?.lastPathComponent ?? "None" } catch { templateError = String(describing: error) } }
        .templatePicker(isPresented: $choosingTemplate) { access in
            do { try EditorSettings.setTemplate(access.url); templateName = access.url.lastPathComponent; templateError = nil }
            catch { templateError = String(describing: error) }
        } failed: { templateError = String(describing: $0) }
    }
    /// The unit's presets (Set Snap Grid… edits them), and the default when the grid editor has since changed or removed it.
    static func gridOptions(_ presets: [Double], _ value: Double) -> [Double] { presets.contains(value) ? presets : presets + [value] }
    private func grid(_ title: String, _ value: Binding<Double>, _ unit: LengthUnit) -> some View {
        Picker(title, selection: value) {
            ForEach(Self.gridOptions(GridPresets.shared[unit], value.wrappedValue), id: \.self) { Text(PropertyFormat.length(measured: GridPresets.ticks($0, unit), unit)).tag($0) }
        }
    }
    /// A length typed in the unit (or with mm or mil), applied on Return or when the field loses focus; invalid text reverts.
    struct LengthRow: View {
        let title: String
        @Binding var ticks: Int
        let unit: LengthUnit
        @State private var text = ""
        /// The value as shown (rounded: 0.1 mm shows as 3.94 mil); committing it unchanged keeps the exact value.
        @State private var shown = ""
        @FocusState private var focused: Bool
        var body: some View {
            // LabeledContent: an iPad form shows a text field's title only as its placeholder.
            LabeledContent(title) {
                TextField(title, text: $text).labelsHidden().multilineTextAlignment(.trailing).autocorrectionDisabled().focused($focused).onSubmit(commit)
            }
            .task(id: "\(ticks) \(unit)") { shown = PropertyFormat.length(Int64(ticks), unit); text = shown }
            .onChange(of: focused) { if !focused { commit() } }
        }
        private func commit() { ticks = Self.ticks(text, shown: shown, ticks: ticks, unit); text = shown }
        /// The value `text` sets: `ticks` while it is the `shown` text or invalid, else the typed length.
        static func ticks(_ text: String, shown: String, ticks: Int, _ unit: LengthUnit) -> Int {
            guard text != shown, let value = PropertyFormat.parseLength(text, unit), let n = Int(exactly: value) else { return ticks }
            return n
        }
    }
}

struct DisplaySettingsView: View {
    @AppStorage(DisplaySettings.paletteKey, store: EditorSettings.store) private var palette = PCBPalette.altium
    @AppStorage(DisplaySettings.themeKey, store: EditorSettings.store) private var theme = SchematicTheme.altium
    @AppStorage(DisplaySettings.netNamesKey, store: EditorSettings.store) private var netNames = true

    var body: some View {
        Form {
            Section {
                Picker("PCB Colors", selection: $palette) { ForEach(PCBPalette.allCases, id: \.self) { Text($0.title) } }
                PCBPreview(palette: palette)
                Picker("PCB net names", selection: $netNames) { Text("Off").tag(false); Text("On").tag(true) }
            }
            Section {
                Picker("Schematic Theme", selection: $theme) { ForEach(SchematicTheme.allCases, id: \.self) { Text($0.title) } }
                SchematicPreview(theme: theme)
            } footer: {
                Text("The Swiftium theme redraws only colors left at Altium’s defaults. Files keep their stored colors.")
            }
        }
        .formStyle(.grouped)
    }
}

private extension SceneColor { var color: Color { Color(cgColor: cgColor) } }

/// Tracks on Top and Bottom, Multi-Layer pads with holes and a Top Overlay outline in the palette.
private struct PCBPreview: View {
    let palette: PCBPalette
    var body: some View {
        Canvas { g, size in
            func color(_ layer: UInt32) -> GraphicsContext.Shading {
                let c = palette.color(for: PcbLayer(layer)); return .color(Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z)))
            }
            func at(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * size.width, y: y * size.height) }
            func line(_ points: [(Double, Double)], _ layer: UInt32, _ width: Double) {
                var path = Path(); path.addLines(points.map { at($0.0, $0.1) })
                g.stroke(path, with: color(layer), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
            line([(0.1, 0.72), (0.4, 0.72), (0.55, 0.38), (0.9, 0.38)], 0x0100FFFF, 5)
            line([(0.1, 0.28), (0.38, 0.28), (0.53, 0.62), (0.9, 0.62)], 0x01000001, 5)
            g.stroke(Path(CGRect(origin: at(0.3, 0.12), size: CGSize(width: size.width * 0.4, height: size.height * 0.76))), with: color(0x01030006), lineWidth: 1.5)
            for (x, y) in [(0.1, 0.28), (0.1, 0.72), (0.9, 0.38), (0.9, 0.62)] {
                let p = at(x, y)
                g.fill(Path(ellipseIn: CGRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16)), with: color(0x0103000F))
                g.fill(Path(ellipseIn: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)), with: color(0x01030016))
            }
        }
        .frame(height: 96)
        .background(Color(red: Double(palette.background.x), green: Double(palette.background.y), blue: Double(palette.background.z)),
                    in: RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
    }
}

/// A part with pins, a wire with a junction and net label, and the part selected, in the theme.
private struct SchematicPreview: View {
    let theme: SchematicTheme
    var body: some View {
        Canvas { g, size in
            func at(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * size.width, y: y * size.height) }
            let body = CGRect(origin: at(0.18, 0.25), size: CGSize(width: size.width * 0.2, height: size.height * 0.5))
            g.fill(Path(body), with: .color(theme.defaultColor(.rectangle, "AREACOLOR").color))
            g.stroke(Path(body), with: .color(theme.defaultColor(.rectangle).color), lineWidth: 1)
            for y in [0.38, 0.62] {
                var pin = Path(); pin.move(to: at(0.38, y)); pin.addLine(to: at(0.48, y))
                g.stroke(pin, with: .color(theme.defaultColor(.pin).color), lineWidth: 1)
            }
            var wire = Path(); wire.addLines([at(0.48, 0.38), at(0.85, 0.38)]); wire.move(to: at(0.48, 0.62)); wire.addLines([at(0.48, 0.62), at(0.66, 0.62), at(0.66, 0.38)])
            g.stroke(wire, with: .color(theme.defaultColor(.wire).color), lineWidth: 1.5)
            let dot = at(0.66, 0.38)
            g.fill(Path(ellipseIn: CGRect(x: dot.x - 3, y: dot.y - 3, width: 6, height: 6)), with: .color(theme.defaultColor(.junction).color))
            g.draw(Text("VCC").font(.caption2).foregroundStyle(theme.defaultColor(.netLabel).color), at: at(0.76, 0.28))
            g.draw(Text("U1").font(.caption2).foregroundStyle(theme.defaultColor(.designator).color), at: at(0.28, 0.15))
            g.stroke(Path(body.insetBy(dx: -4, dy: -4)), with: .color(DisplaySettings.selection(theme).color), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        }
        .frame(height: 96)
        .background(theme.defaultColor(.sheet, "AREACOLOR").color, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
    }
}
