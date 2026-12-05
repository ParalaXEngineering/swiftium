import CoreGraphics
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftUI
import SwiftiumEditor
import SwiftiumEditorWorkspace

/// Shared net/part facts and colour controls above the unified workspace's tiles.
struct NetProbeView: View {
    let model: BoardViewModel
    let state: BoardViewModel.ProbeState
    @State private var picked = CGColor(srgbRed: 1, green: 0.45, blue: 0, alpha: 1)
    var body: some View { header }
    private var isParts: Bool { !state.probe.components.isEmpty }

    @ViewBuilder private var header: some View {
        if isParts { partsHeader } else { netHeader }
    }

    private var netHeader: some View {
        let p = state.probe
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(p.net).font(.largeTitle.bold()).textSelection(.enabled)
                Spacer(minLength: 12)
                colorOverride
            }
            HStack(spacing: 16) {
                if !p.members.isEmpty { Label(Self.count(p.members.count, "member net"), systemImage: "point.3.connected.trianglepath.dotted") }
                Label(Self.count(p.pins, "pin"), icon: "sw.pin")
                Label(Self.count(p.sheets, "sheet"), icon: DocumentTab.Kind.schematic.symbol)
                Label(Self.count(p.layers, "PCB layer"), icon: DocumentTab.Kind.stackup.symbol)
                if !p.pcbNets.isEmpty, p.pcbNets != [p.net] { Label("PCB " + p.pcbNets.joined(separator: ", "), icon: DocumentTab.Kind.pcb.symbol) }
            }
            .font(.callout).foregroundStyle(.secondary)
            if !p.aliases.isEmpty {
                Text("Also named " + p.aliases.joined(separator: ", ")).font(.callout).foregroundStyle(.secondary).lineLimit(3)
            }
            if !p.members.isEmpty {
                // A bus or harness: each member opens its own probe.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(zip(p.memberKeys, p.members)), id: \.0) { key, net in
                            Button(net) { model.probe(net: key, in: state.project) }.buttonStyle(.bordered).controlSize(.small)
                        }
                    }
                }
                // The shell's error banner sits behind the modal: a member that is no longer a net says so here.
                if let error = model.error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            }
        }
    }

    /// Designators, their comment and footprint (from the compile), counts and the BOM lines it was opened from.
    private var partsHeader: some View {
        let p = state.probe, references = Set(p.components)
        let parts = model.projects.first { $0.url == state.project }?.compiled?.components.filter { references.contains($0.reference) } ?? []
        func values(_ list: [String]) -> String {
            let unique = Array(Set(list.filter { !$0.isEmpty })).sorted(by: CompiledProject.natural)
            return unique.isEmpty ? "—" : unique.prefix(3).joined(separator: ", ") + (unique.count > 3 ? " +\(unique.count - 3)" : "")
        }
        let sides = p.tiles.filter { $0.kind == .layer }.map { Self.isBottom($0) ? "Bottom" : "Top" }
        let facts = ["\(p.components.count) \(p.components.count == 1 ? "part" : "parts")", "\(p.sheets) \(p.sheets == 1 ? "sheet" : "sheets")",
                     sides.isEmpty ? "Not on PCB" : "PCB " + sides.joined(separator: "/")]
        return VStack(alignment: .leading, spacing: 6) {
            Text(p.net).font(.largeTitle.bold()).textSelection(.enabled).lineLimit(2)
            HStack(spacing: 16) {
                Label(values(parts.map(\.comment)), systemImage: "text.quote").help("Comment")
                Label(values(parts.map(\.footprint)), icon: "sw.library-footprint").help("Footprint")
            }
            .font(.callout)
            HStack(spacing: 16) {
                Text(facts.joined(separator: " · "))
                if !state.bomLines.isEmpty {
                    Label((state.bomLines.count == 1 ? "BOM line " : "BOM lines ") + state.bomLines.map(String.init).joined(separator: ", "), icon: DocumentTab.Kind.bom.symbol)
                }
            }
            .font(.callout).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    /// The net's colour on every schematic and PCB viewer of the project, or a bus's on the schematic ones (view state only).
    /// Picking a colour sets the override.
    private var colorOverride: some View {
        // Several copies' nets (a sheet file tab of a channel sheet): no `key`, so colour every member net.
        let nets = state.probe.memberKeys.isEmpty ? [state.probe.key] : state.probe.memberKeys, group = state.probe.group, project = state.project
        let current = group.map { model.groupColor($0, in: project) } ?? nets.lazy.compactMap { model.netColor($0, in: project) }.first
        func set(_ color: SceneColor?) {
            if let group { model.setColor(color, forGroup: group, in: project) } else { for net in nets { model.setColor(color, forNet: net, in: project) } }
        }
        return HStack(spacing: 10) {
            Toggle("Color override", isOn: Binding { current != nil } set: { set($0 ? SceneColor(picked) : nil) })
                #if os(macOS)
                .toggleStyle(.checkbox)
                #endif
                .fixedSize()
                .accessibilityIdentifier("probe-color-override")
            ColorPicker("Override color", selection: Binding { current?.cgColor ?? picked } set: {
                picked = $0; set(SceneColor($0))
            }, supportsOpacity: false)
            .labelsHidden()
        }
    }

    static func isBottom(_ tile: NetProbe.Tile) -> Bool { tile.side == PcbLayer(0x0100FFFF) }
    /// Side tiles read "PCB Top" / "PCB Bottom"; the others keep their sheet or layer name.
    static func title(_ tile: NetProbe.Tile) -> String { tile.side == nil ? tile.title : isBottom(tile) ? "PCB Bottom" : "PCB Top" }
    static func caption(_ tile: NetProbe.Tile, parts: Bool) -> String {
        switch (tile.kind, parts) {
        case (.sheet, false): count(tile.members, "pin")
        case (.sheet, true): count(tile.members, "part")
        case (.layer, _) where tile.side != nil: count(tile.members, "component")
        case (.layer, _): count(tile.members, "primitive")
        }
    }
    static func count(_ n: Int, _ noun: String) -> String { ProbeFind.count(n, noun) }

}

/// A kind filter of the Find column: tinted when on.
/// One tile: its image (a placeholder while it renders off the main actor), the Find column's matches outlined over it (no
/// re-render per keystroke), and its caption. With a query and no match on it, the tile dims to 40 %.
struct ProbeTile: View {
    let model: BoardViewModel
    let state: BoardViewModel.ProbeState
    let tile: NetProbe.Tile
    /// nil without a query.
    let matches: [ProbeSearch.Match]?
    var objectMatches = false
    @State private var image: CGImage?
    /// Settings > Display: a change redraws the tiles of an open probe.
    @AppStorage(DisplaySettings.paletteKey, store: EditorSettings.store) private var palette = PCBPalette.altium
    @AppStorage(DisplaySettings.themeKey, store: EditorSettings.store) private var theme = SchematicTheme.altium
    /// Rendered size: 320 x 200 points at 2x, shown scaled to the tile width.
    static let pixels = (width: 640, height: 400)

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                if let image {
                    Image(decorative: image, scale: 2).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    ProgressView()
                }
                if let matches, !matches.isEmpty { outlines(matches) }
            }
            .aspectRatio(CGFloat(Self.pixels.width) / CGFloat(Self.pixels.height), contentMode: .fit)
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
            .overlay(alignment: .topTrailing) {
                if let matches, !matches.isEmpty {
                    Text("\(matches.count)").font(.caption.weight(.bold).monospacedDigit()).foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 2).background(Inspector.accent, in: Capsule()).padding(6)
                        .accessibilityIdentifier("probe-badge-" + tile.id)
                }
            }
            HStack(spacing: 6) {
                SwiftiumIcon(tile.kind == .sheet ? DocumentTab.Kind.schematic.symbol : tile.side != nil ? DocumentTab.Kind.pcb.symbol : "sw.single-layer").foregroundStyle(.secondary)
                Text(NetProbeView.title(tile)).font(.callout.weight(.medium)).lineLimit(1)
                Spacer(minLength: 4)
                Text(objectMatches ? NetProbeView.count(tile.members, "object") : NetProbeView.caption(tile, parts: !state.probe.components.isEmpty)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .opacity(matches?.isEmpty == true ? 0.4 : 1)
        .contentShape(Rectangle())
        .task(id: "\(state.probe.key)|\(state.compile?.description ?? "")|\(tile.id)|\(palette)|\(theme)") { image = await model.image(for: tile, of: state, width: Self.pixels.width, height: Self.pixels.height) }
    }

    /// Match bounds through the tile image's camera into the shown rect: rounded boxes at least 8 points across.
    private func outlines(_ matches: [ProbeSearch.Match]) -> some View {
        let view = BoardViewModel.probeView(tile, width: Self.pixels.width, height: Self.pixels.height)
        let w = Double(Self.pixels.width), h = Double(Self.pixels.height)
        return Canvas { context, size in
            let scale = size.width / w
            for match in matches {
                let a = view.screenPoint(at: .init(x: Double(match.bounds.minX), y: Double(match.bounds.minY)), width: w, height: h)
                let b = view.screenPoint(at: .init(x: Double(match.bounds.maxX), y: Double(match.bounds.maxY)), width: w, height: h)
                let rect = CGRect(x: min(a.x, b.x) * scale, y: min(a.y, b.y) * scale, width: abs(b.x - a.x) * scale, height: abs(b.y - a.y) * scale)
                let grown = rect.insetBy(dx: min(0, rect.width - 8) / 2 - 2, dy: min(0, rect.height - 8) / 2 - 2)
                context.stroke(RoundedRectangle(cornerRadius: 3).path(in: grown), with: .color(Inspector.accent), lineWidth: 1.5)
            }
        }
        .allowsHitTesting(false).clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// A component probe's BomDoc lines and Variant Manager rows as destination cards beside its tiles (phase 5): a compact
/// preview of the real row, a click opens its table on it; an unavailable destination is a disabled card saying why. The rows
/// load off the main actor from the probe's compile (`BoardViewModel.probeDestinations`); navigation only (DF-16).
struct ProbeDestinationCards: View {
    let model: BoardViewModel
    let state: BoardViewModel.ProbeState
    let enabled: Bool
    let dismiss: () -> Void
    @State private var loaded: (key: String, result: Result<ProbeDestinations, any Error>)?
    /// Cards per kind; a larger match (Find Similar Any) says how many more rows it has.
    static let limit = 6
    private var key: String { "\(state.project.path)|\(state.probe.key)|\(state.compile?.description ?? "")" }

    var body: some View {
        Group {
            if let loaded, loaded.key == key {
                switch loaded.result {
                case .success(let found):
                    ForEach(Array(found.bom.prefix(Self.limit).enumerated()), id: \.element.id) { i, row in
                        card(icon: DocumentTab.Kind.bom.symbol, title: "\(URL(filePath: row.bom).lastPathComponent) · Line \(row.number)",
                             caption: more(i, found.bom.count, "line") ?? "×\(row.quantity)" + (found.variant.map { " in " + $0 } ?? ""),
                             id: "bom-\(URL(filePath: row.bom).lastPathComponent)-\(row.line)", action: { model.show(row, of: state) }) { bomPreview(row) }
                    }
                    if let reason = found.bomUnavailable { unavailable(icon: DocumentTab.Kind.bom.symbol, title: "BomDoc", reason: reason, id: "bom") }
                    // Distinct IDs: both lists share the grid with the tiles (an offset would collide).
                    ForEach(Array(found.variants.prefix(Self.limit).enumerated()), id: \.element.id) { i, row in
                        card(icon: DocumentTab.Kind.variants.symbol, title: "Variants · \(row.designator)",
                             caption: more(i, found.variants.count, "row") ?? (row.fitting?.label ?? "Fitted"),
                             id: "variant-\(row.id)", action: { model.show(row, of: state) }) { variantPreview(row, variant: found.variant) }
                    }
                    if let reason = found.variantsUnavailable { unavailable(icon: DocumentTab.Kind.variants.symbol, title: "Variant Manager", reason: reason, id: "variants") }
                case .failure(let error):
                    unavailable(icon: DocumentTab.Kind.bom.symbol, title: "BomDoc and Variants", reason: String(describing: error), id: "error")
                }
            } else {
                placeholder(icon: DocumentTab.Kind.bom.symbol, title: "BomDoc"); placeholder(icon: DocumentTab.Kind.variants.symbol, title: "Variant Manager")
            }
        }
        .task(id: key) {
            let key = key
            do {
                guard let found = try await model.probeDestinations(of: state) else { return }
                loaded = (key, .success(found))
            } catch is CancellationError {
            } catch { loaded = (key, .failure(error)) }
        }
    }

    /// The last card's caption when rows were left out.
    private func more(_ i: Int, _ count: Int, _ noun: String) -> String? {
        i == Self.limit - 1 && count > Self.limit ? "+\(count - Self.limit + 1) more \(noun)s" : nil
    }

    private func card(icon: String, title: String, caption: String, id: String, action: @escaping () -> Bool, @ViewBuilder preview: () -> some View) -> some View {
        Button { if action() { dismiss() } } label: {
            frame(icon: icon, title: title, caption: caption) { preview().padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading) }
        }
        .buttonStyle(.plain).disabled(!enabled).frame(minWidth: 0, maxWidth: .infinity)
        .accessibilityIdentifier("probe-destination-" + id)
    }

    private func unavailable(icon: String, title: String, reason: String, id: String) -> some View {
        frame(icon: icon, title: title, caption: "Unavailable") {
            Label(reason, systemImage: "slash.circle").font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(16)
        }
        .opacity(0.7).frame(minWidth: 0, maxWidth: .infinity)
        .accessibilityElement(children: .combine).accessibilityIdentifier("probe-destination-" + id + "-unavailable")
    }

    private func placeholder(icon: String, title: String) -> some View {
        frame(icon: icon, title: title, caption: "") { ProgressView() }.frame(minWidth: 0, maxWidth: .infinity)
    }

    /// The tile frame of `ProbeTile` (same aspect, fill, border and caption row), so the cards sit in its grid.
    private func frame(icon: String, title: String, caption: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack { RoundedRectangle(cornerRadius: 8).fill(.quaternary); content() }
                .aspectRatio(CGFloat(ProbeTile.pixels.width) / CGFloat(ProbeTile.pixels.height), contentMode: .fit)
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
            HStack(spacing: 6) {
                SwiftiumIcon(icon).foregroundStyle(.secondary)
                Text(title).font(.callout.weight(.medium)).lineLimit(1)
                Spacer(minLength: 4)
                Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .contentShape(Rectangle())
    }

    private func bomPreview(_ row: ProbeDestinations.BomRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Line \(row.number)").font(.headline).monospacedDigit()
                if row.derived {
                    Text("Not in BomDoc").font(.caption2.weight(.semibold)).foregroundStyle(.orange)
                        .padding(.horizontal, 5).padding(.vertical, 1).background(.orange.opacity(0.14), in: Capsule())
                }
            }
            fact("Designators", row.designators.joined(separator: ", "))
            fact("Comment", row.comment)
            fact("Footprint", row.footprint)
            fact("Quantity", String(row.quantity))
        }
    }

    private func variantPreview(_ row: ProbeDestinations.VariantRow, variant: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(row.designator).font(.headline)
            fact("Sheet", row.sheet)
            fact("Comment", row.comment)
            fact(variant ?? "Base", (row.fitting?.label ?? "Fitted") + (row.alternate.map { " · " + $0 } ?? ""))
        }
    }

    private func fact(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(name).font(.caption).foregroundStyle(.secondary).frame(width: 80, alignment: .leading)
            Text(value.isEmpty ? "—" : value).font(.callout).lineLimit(2)
        }
    }
}

extension SceneColor {
    var cgColor: CGColor { CGColor(srgbRed: CGFloat(red), green: CGFloat(green), blue: CGFloat(blue), alpha: CGFloat(alpha)) }
    /// Opaque sRGB, clamped (renderers take 0...1 components).
    init(_ color: CGColor) {
        let c = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components ?? [0, 0, 0]
        func clamp(_ i: Int) -> Float { Float(min(1, max(0, c.count > i ? c[i] : 0))) }
        self.init(red: clamp(0), green: clamp(1), blue: clamp(2))
    }
}
