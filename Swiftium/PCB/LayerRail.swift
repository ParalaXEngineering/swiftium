import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorPCB
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumEditor

/// The layer rail (editor-ux B6) at the right edge of a PCB or footprint canvas: the layer set picker (F11), then one row per
/// layer (palette swatch, short name, eye), the current layer marked; clicking a row makes its layer current. It widens to full
/// names under the Mac pointer, by the capsule's Layers button on iPad; widened it also has Hide All and (2D) the layer opacity
/// (the All set shows every layer).
struct LayerRail: View {
    let layers: [PcbLayer]
    let name: (PcbLayer) -> String
    let controls: CanvasControls
    /// The opacity slider: 2D only (3D draws its own materials).
    var opacity = true
    /// The board's own layer sets (Board6, read only).
    var fileSets: [LayerSet] = []
    @AppStorage(DisplaySettings.paletteKey, store: EditorSettings.store) private var palette = PCBPalette.altium
    /// The user's layer sets (app preferences).
    @AppStorage(LayerSet.key, store: EditorSettings.store) private var stored = Data()
    @State private var hovering = false
    /// The Save or Rename prompt (the renamed set's name) and its name field.
    @State private var naming: String??
    @State private var setName = ""
    /// The set last applied or saved: it names the rail while it matches, though others may too.
    @State private var chosen: LayerSet?
    #if os(iOS)
    static let narrow: CGFloat = 100
    #else
    static let narrow: CGFloat = 84
    #endif
    static let wide: CGFloat = 220
    /// The rail's 12 pt gap to the top, right and bottom edges (the Swiftium board).
    static let inset: CGFloat = 12
    /// The canvas width the rail covers (`canvasTrailingInset`): the narrow rail's, and on iPad the widened one's too (the capsule,
    /// which has the Layers button, and the fitted view stay left of it); the Mac pointer's widening lies over the canvas.
    static func reserved(_ controls: CanvasControls) -> CGFloat {
        #if os(iOS)
        (controls.railExpanded ? wide : narrow) + inset
        #else
        narrow + inset
        #endif
    }

    var body: some View {
        @Bindable var controls = controls
        let wide = hovering || controls.railExpanded
        VStack(alignment: .leading, spacing: 0) {
            if !layers.isEmpty { setPicker.padding(4); Divider() }
            ScrollView {
                VStack(alignment: .leading, spacing: 1) { ForEach(layers, id: \.rawValue) { row($0, wide: wide) } }.padding(4)
            }
            if wide, !layers.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Button("Hide All", systemImage: "eye.slash") { controls.hiddenLayers = Set(layers) }.buttonStyle(.borderless)
                    if opacity { LabeledContent("Opacity") { Slider(value: $controls.opacity, in: 0.05...1) } }
                }
                .padding(8)
            }
        }
        .font(.caption).controlSize(.small)
        .frame(width: wide ? Self.wide : Self.narrow).frame(maxHeight: .infinity, alignment: .top)
        .paralaxGlass(in: RoundedRectangle(cornerRadius: 16))
        .padding(EdgeInsets(top: Self.inset, leading: 0, bottom: Self.inset, trailing: Self.inset))
        #if os(macOS)
        .onHover { hovering = $0 }
        #endif
        .animation(.snappy(duration: 0.15), value: wide)
        .alert(naming == .some(nil) ? "Save Layer Set" : "Rename Layer Set", isPresented: Binding { naming != nil } set: { if !$0 { naming = nil } }) {
            TextField("Name", text: $setName)
            Button(naming == .some(nil) ? "Save" : "Rename") {
                let name = setName.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, let naming else { return }
                var sets = LayerSet.decode(stored)
                if let old = naming { sets.rename(old, to: name); if chosen?.name == old { chosen?.name = name } }
                else { let set = LayerSet.saving(name, layers, controls); sets.save(set); chosen = set }
                stored = LayerSet.encode(sets)
            }
            Button("Cancel", role: .cancel) { }
        } message: { if naming == .some(nil) { Text("The shown layers and the current layer.") } }
        .accessibilityElement(children: .contain).accessibilityIdentifier("layer-rail")
    }

    /// Editor-ux F11: the built-in sets, the board's and the user's that have layers here (or none, saved after Hide All), the
    /// one the rail shows checked; then Save, Rename and Delete of the user's sets.
    private var setPicker: some View {
        let user = LayerSet.decode(stored), here = { (sets: [LayerSet]) in sets.filter { $0.layers.isEmpty || $0.layers.contains(where: layers.contains) } }
        let groups = [("", LayerSet.builtIn(layers)), ("This Board", here(fileSets)), ("My Layer Sets", here(user))]
        let shown = LayerSet.shown(groups.flatMap(\.1), chosen: chosen, layers, controls)
        return Menu {
            ForEach(groups, id: \.0) { title, sets in
                let toggles = ForEach(sets, id: \.name) { set in
                    Toggle(isOn: Binding { set == shown } set: { _ in set.apply(layers, controls); chosen = set }) { Label(set.name, icon: "sw.layer-rail") }
                }
                if title.isEmpty { toggles } else if !sets.isEmpty { Section(title) { toggles } }
            }
            Divider()
            Button("Save Layer Set…", systemImage: "square.and.arrow.down") { setName = ""; naming = .some(nil) }
            if !user.isEmpty {
                Menu("Rename Layer Set", systemImage: "pencil") { ForEach(user, id: \.name) { set in Button(set.name) { setName = set.name; naming = set.name } } }
                Menu("Delete Layer Set", systemImage: "trash") {
                    ForEach(user, id: \.name) { set in Button(set.name, role: .destructive) { var sets = user; sets.delete(set.name); stored = LayerSet.encode(sets) } }
                }
            }
        } label: {
            Label(shown?.name ?? "Custom", icon: "sw.layer-rail").lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
        }
        .menuStyle(.button).buttonStyle(.borderless)
        .help("Layer Set").accessibilityLabel("Layer Set, \(shown?.name ?? "Custom")").accessibilityIdentifier("layer-sets")
    }

    private func row(_ layer: PcbLayer, wide: Bool) -> some View {
        let current = controls.currentLayer == layer, hidden = controls.hiddenLayers.contains(layer), full = name(layer), c = palette.color(for: layer)
        return HStack(spacing: 5) {
            Button { controls.currentLayer = layer } label: {
                HStack(spacing: 5) {
                    SwiftiumIcon(Self.icon(layer)).foregroundStyle(Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z)))
                        .frame(width: 12).opacity(hidden ? 0.35 : 1).accessibilityHidden(true)
                    Text(wide ? full : Self.shortName(layer, full)).lineLimit(1).fontWeight(current ? .semibold : .regular).monospaced(!wide)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(full)
            .accessibilityLabel(full).accessibilityAddTraits(current ? .isSelected : []).accessibilityIdentifier("layer-" + full)
            Button(hidden ? "Show \(full)" : "Hide \(full)", systemImage: hidden ? "eye.slash" : "eye") {
                if hidden { controls.hiddenLayers.remove(layer) } else { controls.hiddenLayers.insert(layer) }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless).imageScale(.small).foregroundStyle(hidden ? .tertiary : .secondary)
            .accessibilityIdentifier("layer-eye-" + full)
        }
        .foregroundStyle(hidden ? .secondary : .primary)
        #if os(iOS)
        .padding(.vertical, 7)
        #else
        .padding(.vertical, 3)
        #endif
        .padding(.horizontal, 5)
        .background(current ? Color.accentColor.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 5))
    }

    static func icon(_ layer: PcbLayer) -> String {
        switch layer.rawValue >> 16 {
        case 0x0100: "sw.track"
        case 0x0101: "square.fill"
        case 0x0102: "ruler"
        case 0x0103:
            switch layer.rawValue & 0xFFFF {
            case 6, 7: "textformat"
            case 8, 9: "square.dotted"
            case 10, 11: "square.on.square"
            case 12: "sw.grid"
            case 13: "sw.keepout"
            case 14: "circle.dashed"
            case 15: "sw.eda-pad"
            default: "sw.single-layer"
            }
        default: "sw.single-layer"
        }
    }

    /// Short names for the narrow rail: a copper or plane layer named by number keeps it (`L4 (PWR)` is L4); else Altium's layer
    /// families TL, BL, ML1, IP1, M1, TO, BO, TP, BP, TS, BS, DG, KO, DD, MU; anything else its name's first three characters.
    static func shortName(_ layer: PcbLayer, _ name: String) -> String {
        let n = layer.rawValue & 0xFFFF, word = name.prefix { $0 != " " }
        if layer.rawValue >> 16 <= 0x0101, word.count <= 4, word.contains(where: \.isNumber) { return String(word) }
        switch layer.rawValue >> 16 {
        case 0x0100: return n == 1 ? "TL" : n == 0xFFFF ? "BL" : "ML\(n - 1)"
        case 0x0101: return "IP\(n)"
        case 0x0102: return "M\(n)"
        case 0x0103 where (6...15).contains(n): return ["TO", "BO", "TP", "BP", "TS", "BS", "DG", "KO", "DD", "MU"][Int(n) - 6]
        default: return String(name.prefix(3))
        }
    }

    /// Altium's names of the layers a footprint draws on (a PcbLib keeps none of its own here).
    nonisolated static func standardName(_ layer: PcbLayer) -> String {
        Board.standardLayerName(layer)
    }
}

extension View {
    /// The canvas at full size with the layer rail floating over its right edge. Canvas pixels run under the glass; the content
    /// learns the covered width (`canvasTrailingInset`, `LayerRail.reserved`) to frame and inset what must stay clear. The content
    /// fills the space, so a small one (a loading 3D view's progress) leaves the rail at the edge (editor-ux F10).
    func layerRail(_ layers: [PcbLayer], name: @escaping (PcbLayer) -> String, controls: CanvasControls, opacity: Bool = true, fileSets: [LayerSet] = []) -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity).environment(\.canvasTrailingInset, LayerRail.reserved(controls))
            .overlay(alignment: .trailing) { LayerRail(layers: layers, name: name, controls: controls, opacity: opacity, fileSets: fileSets) }
    }
}
