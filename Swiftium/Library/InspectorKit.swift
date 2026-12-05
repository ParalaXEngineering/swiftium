import ParalaXSwiftUI
import SwiftUI
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor
import SwiftiumEditorLibrary
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Editor-ux J5: the properties modal's look, from the design canvas boards' CSS (light and dark).
/// The palette and form metrics are `ParalaXTheme`'s (same values); these forward so the call sites stay as they were.
enum Inspector {
    static func dynamic(_ light: UInt32, _ dark: UInt32, _ lightAlpha: Double = 1, _ darkAlpha: Double = 1) -> Color {
        ParalaXTheme.dynamic(light, dark, lightAlpha, darkAlpha)
    }
    static let panel = ParalaXTheme.panel, separator = ParalaXTheme.separator, text = ParalaXTheme.text, label = ParalaXTheme.label
    static let header = ParalaXTheme.header, field = ParalaXTheme.field, fieldBorder = ParalaXTheme.fieldBorder, button = ParalaXTheme.button
    static let track = ParalaXTheme.track, segment = ParalaXTheme.segment, accent = ParalaXTheme.accent, tint = ParalaXTheme.tint
    static let zebra = ParalaXTheme.zebra, control = ParalaXTheme.control, labelWidth = ParalaXTheme.labelWidth
}

/// The properties modals' footer hints (editor-ux): Return confirms, Esc cancels; Tab only moves between fields.
struct ModalCommitHints: View {
    var confirm = "Done"
    var body: some View { Group { ModalKeyHint("↩", confirm); ModalKeyHint("esc", "Cancel") } }
}

/// A collapsible section: 22 pt header (chevron, 11 pt semibold title, an optional trailing note), padded 8/12/12, a hairline under it.
struct InspectorSection<Content: View>: View {
    let title: String
    var note: String? = nil
    var collapsed = false
    @ViewBuilder var content: () -> Content
    @State private var expanded: Bool?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button { expanded = !isExpanded } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(Inspector.label).rotationEffect(.degrees(isExpanded ? 0 : -90))
                        Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Inspector.header)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(title).accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                Spacer()
                if let note { Text(note).font(.system(size: 10.5)).foregroundStyle(Inspector.label) }
            }.frame(height: 22)
            if isExpanded { content() }
        }
        .padding(EdgeInsets(top: 8, leading: 12, bottom: 12, trailing: 12)).frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Inspector.separator.frame(height: 1) }
    }
    private var isExpanded: Bool { expanded ?? !collapsed }
}

/// A row: a 76 pt right-aligned 11.5 pt label column, then its controls. A longer label wraps to a second line at full size.
struct InspectorLabeled<Content: View>: View {
    let label: String
    var top = false
    @ViewBuilder var content: () -> Content
    var body: some View {
        HStack(alignment: top ? .top : .center, spacing: 8) {
            Text(label).font(.system(size: 11.5)).foregroundStyle(Inspector.label).lineLimit(2).multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: Inspector.labelWidth, alignment: .trailing).padding(.top, top ? 4 : 0)
            HStack(spacing: 6) { content() }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(minHeight: 22)
    }
}

/// A field's frame: 22 pt, radius 5, a hairline border; an X/Y prefix inside on the left, a unit inside on the right.
struct InspectorBox<Content: View>: View {
    var prefix: String? = nil
    var suffix: String? = nil
    @ViewBuilder var content: () -> Content
    var body: some View {
        HStack(spacing: 4) {
            if let prefix { Text(prefix).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Inspector.label).fixedSize() }
            content().font(.system(size: 12).monospacedDigit()).foregroundStyle(Inspector.text)
            if let suffix { Text(suffix).font(.system(size: 11)).foregroundStyle(Inspector.label).fixedSize() }
        }
        .padding(.horizontal, 6).frame(height: Inspector.control)
        .background(Inspector.field, in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Inspector.fieldBorder))
    }
}

/// A segmented control: tinted track, radius 6, the selected segment white with a shadow. `tall`: line widths or line styles,
/// each segment with its line glyph. Accessibility sees a native segmented picker.
struct InspectorSegmented: View {
    enum Glyph { case widths, styles }
    let title: String
    let options: [String]
    @Binding var selection: String
    var glyph: Glyph? = nil
    /// Icons in place of the labels (alignment, kinds): SF Symbols or the app's `sw.` assets; each label stays its help and
    /// its accessibility name.
    var icons: [String]? = nil
    /// Options shown but not offered (the kind selector).
    var fixed = false
    /// Icons above their titles, as tall as the line glyph segments (the Kind selector).
    var titled = false
    var body: some View {
        HStack(spacing: 1) {
            ForEach(options.indices, id: \.self) { i in
                let on = options[i] == selection
                Button { if !fixed { selection = options[i] } } label: {
                    let tall = glyph != nil || titled && icons != nil
                    VStack(spacing: tall ? 4 : 0) {
                        if let glyph { line(glyph, i).frame(width: 30, height: 8) }
                        if let icons { SwiftiumIcon(icons[i]).font(.system(size: titled ? 15 : 12)) }
                        if icons == nil || titled { Text(options[i]).font(.system(size: tall ? 10 : 11.5)).lineLimit(1).minimumScaleFactor(0.7) }
                    }
                    .foregroundStyle(Inspector.text).opacity(fixed && !on ? 0.45 : 1)
                    .frame(maxWidth: .infinity).frame(height: tall ? 36 : Inspector.control - 2)
                    .background(on ? Inspector.segment : .clear, in: RoundedRectangle(cornerRadius: 5))
                    .shadow(color: .black.opacity(on ? 0.2 : 0), radius: 1, y: 0.5)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).help(icons == nil || titled ? "" : options[i])
            }
        }
        .padding(1).background(Inspector.track, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityRepresentation {
            Picker(title, selection: $selection) { ForEach(options, id: \.self) { Text($0).tag($0) } }.pickerStyle(.segmented)
        }
    }
    @ViewBuilder private func line(_ glyph: Glyph, _ i: Int) -> some View {
        Canvas { g, size in
            var path = Path(); path.move(to: .init(x: 1, y: size.height / 2)); path.addLine(to: .init(x: size.width - 1, y: size.height / 2))
            let style = glyph == .widths ? StrokeStyle(lineWidth: [0.6, 1.5, 3, 5][min(i, 3)])
                : StrokeStyle(lineWidth: 1.5, dash: [[], [5, 3], [1.5, 2.5], [6, 2.5, 1.5, 2.5]][min(i, 3)])
            g.stroke(path, with: .color(Inspector.text), style: style)
        }
    }
}

/// A pop-up: the value and a blue chevron box; the whole box opens the platform menu, the current value checkmarked (N1: an
/// invisible `.menu` picker over the box kept its intrinsic size on Mac, so most of the box did not react).
struct InspectorPopup: View {
    let title: String
    let options: [String]
    @Binding var selection: String
    var body: some View {
        let label = HStack(spacing: 6) {
            Text(selection).font(.system(size: 12)).foregroundStyle(Inspector.text).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            RoundedRectangle(cornerRadius: 4).fill(Inspector.accent).frame(width: 16, height: 16)
                .overlay(Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.white))
        }
        .padding(.leading, 7).padding(.trailing, 3).frame(height: Inspector.control).frame(maxWidth: .infinity)
        .background(Inspector.button, in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Inspector.fieldBorder))
        .shadow(color: .black.opacity(0.06), radius: 0.5, y: 0.5)
        .contentShape(RoundedRectangle(cornerRadius: 5)).accessibilityElement(children: .combine)
        Menu { Picker(title, selection: $selection) { ForEach(options, id: \.self) { Text($0).tag($0) } }.pickerStyle(.inline) } label: { label }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).accessibilityLabel(title).accessibilityValue(selection)
    }
}

/// A 22 pt icon toggle (eye, B, I), tinted when on. `mixed` (a multi-selection whose values differ, I3b): the track grey with a
/// dash under the glyph; a click turns it on for every object.
struct InspectorIconToggle<Label: View>: View {
    let title: String
    @Binding var isOn: Bool
    var mixed = false
    @ViewBuilder var label: () -> Label
    var body: some View {
        let on = isOn && !mixed
        Button { isOn = mixed || !isOn } label: {
            label().font(.system(size: 12)).foregroundStyle(on ? Inspector.accent : Inspector.label)
                .frame(width: Inspector.control, height: Inspector.control)
                .background(mixed ? Inspector.track : on ? Inspector.tint : .clear, in: RoundedRectangle(cornerRadius: 5))
                .overlay(alignment: .bottom) { if mixed { Capsule().fill(Inspector.label).frame(width: 8, height: 1.5).padding(.bottom, 2) } }
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(title).accessibilityValue(mixed ? "Mixed" : on ? "On" : "Off").accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// The boards' checkbox: 14 pt, accent when checked, a 12 pt label. `mixed`: accent with a dash (the platform's mixed
/// checkbox); a click checks it for every object.
struct InspectorCheckboxStyle: ToggleStyle {
    var mixed = false
    /// False: the box alone (`labelsHidden` does not reach a custom style).
    var labeled = true
    func makeBody(configuration: Configuration) -> some View {
        let filled = configuration.isOn || mixed
        Button { configuration.isOn = mixed || !configuration.isOn } label: {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 3.5).fill(filled ? Inspector.accent : Inspector.field).frame(width: 14, height: 14)
                    .overlay(RoundedRectangle(cornerRadius: 3.5).strokeBorder(filled ? .clear : Inspector.fieldBorder))
                    .overlay { if filled { Image(systemName: mixed ? "minus" : "checkmark").font(.system(size: 8.5, weight: .heavy)).foregroundStyle(.white) } }
                if labeled { configuration.label.font(.system(size: 12)).foregroundStyle(Inspector.text) }
            }.frame(minHeight: 20).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(.isButton)
            .accessibilityValue(mixed ? "Mixed" : configuration.isOn ? "Checked" : "Unchecked")
    }
}

/// A colour: a 44 × 22 swatch (an invisible platform colour well stretched over it) and an 80 pt hex field. `mixed`: a dash in
/// place of the colour.
struct InspectorSwatch: View {
    let title: String
    @Binding var hex: String
    var width: CGFloat = 44
    var mixed = false
    var body: some View {
        RoundedRectangle(cornerRadius: 2).fill(mixed ? Inspector.field : Color(cgColor: Self.color(hex)))
            .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(.black.opacity(0.12)))
            .overlay { if mixed { Capsule().fill(Inspector.label).frame(width: 10, height: 1.5) } }
            .padding(3).frame(width: width, height: Inspector.control)
            .background(Inspector.button, in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Inspector.fieldBorder))
            .allowsHitTesting(false).overlay { SwatchWell(title: title, color: Binding(get: { Self.color(hex) }, set: { hex = Self.hex($0) })).opacity(0.02) }
            .accessibilityLabel(title).accessibilityValue(mixed ? "Mixed" : hex)
    }
    static func color(_ hex: String) -> CGColor {
        let v = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "# ")), radix: 16) ?? 0
        return CGColor(srgbRed: CGFloat(v >> 16 & 0xFF) / 255, green: CGFloat(v >> 8 & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
    static func hex(_ color: CGColor) -> String {
        let c = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components ?? [0, 0, 0]
        func byte(_ i: Int) -> Int { Int((min(max(c[min(i, c.count - 1)], 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(0), byte(1), byte(2))
    }
}

/// The platform colour well at the swatch's full size (N1): SwiftUI's ColorPicker keeps the well's 48 × 24 intrinsic size, and the
/// drawn swatch must not take the hits (`allowsHitTesting(false)` under it).
private struct SwatchWell {
    let title: String
    @Binding var color: CGColor
    @MainActor final class Coordinator: NSObject {
        var set: (CGColor) -> Void = { _ in }
        /// The hex the well last sent: its echo through the binding is skipped, any other value is applied (also while active).
        var emitted: String?
        func send(_ color: CGColor) { emitted = InspectorSwatch.hex(color); set(color) }
        /// Whether the binding's `color` is new to the well showing `shown`.
        func external(_ color: CGColor, shown: CGColor?) -> Bool {
            let target = InspectorSwatch.hex(color)
            guard target != emitted, shown.map(InspectorSwatch.hex) != target else { return false }
            emitted = nil; return true
        }
        #if os(macOS)
        @objc func changed(_ well: NSColorWell) { send(well.color.cgColor) }
        #endif
    }
    @MainActor func makeCoordinator() -> Coordinator { Coordinator() }
}

#if os(macOS)
extension SwatchWell: NSViewRepresentable {
    func makeNSView(context: Context) -> NSColorWell {
        let well = NSColorWell(style: .default); well.supportsAlpha = false
        well.target = context.coordinator; well.action = #selector(Coordinator.changed(_:))
        return well
    }
    func updateNSView(_ well: NSColorWell, context: Context) {
        context.coordinator.set = { color = $0 }
        well.setAccessibilityLabel(title)
        // A hex-field or palette edit while the panel is open moves the panel too; the well's own echo would fight the drag.
        if context.coordinator.external(color, shown: well.color.cgColor) {
            well.color = NSColor(cgColor: color) ?? .black
            if well.isActive { NSColorPanel.shared.color = well.color }
        }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSColorWell, context: Context) -> CGSize? { proposal.replacingUnspecifiedDimensions() }
}
#else
extension SwatchWell: UIViewRepresentable {
    func makeUIView(context: Context) -> UIColorWell {
        let well = UIColorWell(); well.supportsAlpha = false
        let coordinator = context.coordinator
        well.addAction(UIAction { [weak well] _ in if let color = well?.selectedColor { coordinator.send(color.cgColor) } }, for: .valueChanged)
        return well
    }
    func updateUIView(_ well: UIColorWell, context: Context) {
        context.coordinator.set = { color = $0 }
        well.title = title; well.accessibilityLabel = title
        if context.coordinator.external(color, shown: well.selectedColor?.cgColor) { well.selectedColor = UIColor(cgColor: color) }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIColorWell, context: Context) -> CGSize? { proposal.replacingUnspecifiedDimensions() }
}
#endif

/// The note colours of the Note board, then the custom swatch.
struct InspectorPalette: View {
    @Binding var hex: String
    var mixed = false
    static let colors = ["#FFF1A6", "#FFD7A8", "#F9C9D6", "#CDEBC4", "#C9DDF7", "#DCCFF2"]
    var body: some View {
        HStack(spacing: 6) {
            ForEach(Self.colors, id: \.self) { color in
                let on = hex.uppercased() == color
                Button { hex = color } label: {
                    Circle().fill(Color(cgColor: InspectorSwatch.color(color))).frame(width: 20, height: 20)
                        .overlay(Circle().strokeBorder(.black.opacity(0.15)))
                        .padding(2).overlay(Circle().strokeBorder(on ? Inspector.accent : .clear, lineWidth: 1.5))
                }.buttonStyle(.plain).accessibilityLabel(color).accessibilityAddTraits(on ? .isSelected : [])
            }
            InspectorSwatch(title: "Custom note color", hex: $hex, width: 30, mixed: mixed)
        }
    }
}

/// The anchor: a 3 × 3 grid, 72 pt wide. Each cell draws where the text sits from its anchor point (two text bars aligned to
/// the column, above, beside or below the dot), as Keynote's and Altium's pickers do; the chosen cell accent with a white
/// glyph, none when mixed. Options in Altium's order, bottom left first.
struct InspectorAnchor: View {
    let options: [String]
    @Binding var selection: String
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Grid(horizontalSpacing: 2, verticalSpacing: 2) {
            ForEach([6, 3, 0], id: \.self) { start in
                GridRow {
                    ForEach(start..<(start + 3), id: \.self) { i in
                        let on = selection == options[i], name = options[i].prefix(1) + options[i].dropFirst().lowercased()
                        Button { selection = options[i] } label: {
                            Self.glyph(i, bars: on ? .white : Inspector.label, dot: on ? .white : Inspector.accent)
                                .frame(maxWidth: .infinity).frame(height: 20)
                                .background(on ? Inspector.accent : .clear, in: RoundedRectangle(cornerRadius: 4)).contentShape(Rectangle())
                        }.buttonStyle(.plain).help(options[i]).accessibilityLabel(name).accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
            }
        }.padding(2).frame(width: 72).background(Inspector.track, in: RoundedRectangle(cornerRadius: 6)).opacity(enabled ? 1 : 0.45)
    }
    /// Option `i`: column `i % 3` (left, centre, right), row `i / 3` (bottom, centre, top) of the text block at the dot.
    static func glyph(_ i: Int, bars: Color, dot: Color) -> some View {
        Canvas { g, size in
            let col = CGFloat(i % 3), row = CGFloat(i / 3), w: CGFloat = 8, h: CGFloat = 5, gap: CGFloat = 2
            let a = CGPoint(x: (size.width / 2).rounded(), y: (size.height / 2).rounded())
            let left = a.x - w / 2 + (1 - col) * (w / 2 + gap), top = a.y - h / 2 - (1 - row) * (h / 2 + gap)
            for (k, length) in [w, w * 0.6].enumerated() {
                let rect = CGRect(x: left + (w - length) * col / 2, y: top + CGFloat(k) * 3.5, width: length, height: 1.5)
                g.fill(Path(roundedRect: rect, cornerRadius: 0.75), with: .color(bars))
            }
            g.fill(Path(ellipseIn: CGRect(x: a.x - 1.75, y: a.y - 1.75, width: 3.5, height: 3.5)), with: .color(dot))
        }
    }
}

/// An arc's sweep (QM-U1): a 58 pt dial from the start to the end angle, counterclockwise from +X. A drag moves the nearer
/// handle in whole degrees (Shift: 15 on Mac, editor-ux D7), writing the same text as the angle boxes beside it; the centre
/// button makes it a full circle (0° to 360°). VoiceOver adjusts each handle by 1° (15° as an action). Disabled (read-only
/// angles): dimmed and inert. A text that does not parse (mixed values) draws no sweep.
struct InspectorDial: View {
    @Binding var start: String
    @Binding var end: String
    let locale: Locale
    @Environment(\.isEnabled) private var enabled
    @State private var handle: Int?
    private var angles: [Double?] { [start, end].map { PropertyFormat.parse($0, suffix: "°", locale: locale) } }
    var body: some View {
        let a = angles, full = a[0].flatMap { s in a[1].map { $0 - s } }.map { abs(abs($0) - 360) < 1e-9 } ?? false
        Canvas { g, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2), r = size.width / 2 - 9
            var ring = Path(); ring.addArc(center: c, radius: r, startAngle: .zero, endAngle: .degrees(360), clockwise: false)
            g.stroke(ring, with: .color(Inspector.separator), lineWidth: 3)
            guard let s = a[0], let e = a[1] else { return }
            var sweep = Path(); sweep.addArc(center: c, radius: r, startAngle: .degrees(-s), endAngle: .degrees(-e), clockwise: true)
            g.stroke(sweep, with: .color(Inspector.accent), style: StrokeStyle(lineWidth: 3, lineCap: .round))
            for (i, angle) in [s, e].enumerated() {
                let p = InspectorDialGeometry.point(angle, c, r), d: CGFloat = handle == i ? 9 : 7
                g.fill(Path(ellipseIn: CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d)), with: .color(Inspector.accent))
                g.stroke(Path(ellipseIn: CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d)), with: .color(Inspector.field), lineWidth: 1)
            }
        }
        .frame(width: InspectorDialGeometry.size, height: InspectorDialGeometry.size).background(Inspector.field, in: Circle()).overlay(Circle().strokeBorder(Inspector.fieldBorder))
        .contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 0).onChanged(drag).onEnded { _ in handle = nil }, including: enabled ? .all : .none)
        .overlay {
            Button { start = InspectorDialGeometry.text(0, locale); end = InspectorDialGeometry.text(360, locale) } label: {
                SwiftiumIcon("sw.full-circle").font(.system(size: 11)).foregroundStyle(full ? Inspector.accent : Inspector.label)
                    .frame(width: 22, height: 22).background(full ? Inspector.tint : .clear, in: Circle()).contentShape(Circle())
            }.buttonStyle(.plain).help("Full circle").accessibilityLabel("Full circle").accessibilityAddTraits(full ? .isSelected : [])
                .accessibilityIdentifier("library-dial-full-circle")
        }
        .opacity(enabled ? 1 : 0.45)
        .accessibilityElement(children: .contain)
        .accessibilityChildren {
            ForEach(0..<2, id: \.self) { i in
                Color.clear.accessibilityLabel(i == 0 ? "Start angle" : "End angle").accessibilityValue(a[i].map { PropertyFormat.angle($0, locale: locale) } ?? "Mixed")
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: nudge(i, 1)
                        case .decrement: nudge(i, -1)
                        @unknown default: break
                        }
                    }
                    .accessibilityAction(named: "Add 15°") { nudge(i, 15) }
                    .accessibilityAction(named: "Subtract 15°") { nudge(i, -15) }
            }
        }
    }
    private func drag(_ g: DragGesture.Value) {
        #if os(macOS)
        let step: Double = NSEvent.modifierFlags.contains(.shift) ? 15 : 1
        #else
        let step: Double = 1
        #endif
        let value = InspectorDialGeometry.angle(at: g.location, step: step), a = angles
        if handle == nil {
            // The nearer handle by angle; a dial without a parsed angle moves the start.
            func gap(_ x: Double?) -> Double { x.map { abs(($0 - value + 540).truncatingRemainder(dividingBy: 360) - 180) } ?? .infinity }
            handle = gap(a[1]) < gap(a[0]) ? 1 : 0
        }
        set(handle!, value)
    }
    private func nudge(_ i: Int, _ delta: Double) {
        guard let current = angles[i] else { return }
        set(i, ((current + delta).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360))
    }
    /// An end on 0° is stored as 360° (the same sweep, and a full circle from a start at 0°).
    private func set(_ i: Int, _ degrees: Double) {
        let value = i == 1 && degrees == 0 ? 360 : degrees
        guard angles[i].map({ abs($0 - value) > 1e-9 }) ?? true else { return }
        if i == 0 { start = InspectorDialGeometry.text(value, locale) } else { end = InspectorDialGeometry.text(value, locale) }
    }
}

/// Numbers on iPad: the numbers and punctuation keyboard (a minus, a decimal separator and unit letters stay reachable).
extension View {
    func numericKeyboard(_ numeric: Bool = true) -> some View {
        #if os(iOS)
        keyboardType(numeric ? .numbersAndPunctuation : .default)
        #else
        self
        #endif
    }
}

/// A table: bordered, radius 6, a header row, zebra rows, an accent selected row, and an optional + / − bar.
struct InspectorTable<Rows: View>: View {
    let columns: [(String, CGFloat?)]
    var add: (() -> Void)? = nil
    var remove: (() -> Void)? = nil
    var canRemove = true
    var addTitle = "Add", removeTitle = "Remove"
    var addID: String? = nil, removeID: String? = nil
    /// Buttons at the bar's right end (the bar shows only with add or remove).
    var trailing: AnyView? = nil
    @ViewBuilder var rows: () -> Rows
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(columns.indices, id: \.self) { i in
                    Text(columns[i].0).font(.system(size: 11, weight: .medium)).foregroundStyle(Inspector.label).lineLimit(1)
                        .padding(.horizontal, 8).frame(width: columns[i].1, alignment: .leading).frame(maxWidth: columns[i].1 == nil ? .infinity : nil, alignment: .leading)
                }
            }.padding(.vertical, 4).overlay(alignment: .bottom) { Inspector.separator.frame(height: 1) }
            rows()
            if add != nil || remove != nil {
                HStack(spacing: 0) {
                    if let add { barButton("plus", addTitle, id: addID, action: add); Inspector.separator.frame(width: 1, height: 12) }
                    if let remove { barButton("minus", removeTitle, id: removeID, action: remove).disabled(!canRemove); Inspector.separator.frame(width: 1, height: 12) }
                    Spacer()
                    trailing
                }.frame(height: 22).overlay(alignment: .top) { Inspector.separator.frame(height: 1) }
            }
        }
        .background(Inspector.field, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Inspector.separator))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
    func barButton(_ symbol: String, _ title: String, id: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(Inspector.label).frame(width: 26, height: 20).contentShape(Rectangle()) }
            .buttonStyle(.plain).accessibilityLabel(title).accessibilityIdentifier(id ?? "")
    }
}

/// One table row: zebra on even rows, accent and white text when selected.
struct InspectorTableRow<Cells: View>: View {
    let index: Int
    var selected = false
    @ViewBuilder var cells: () -> Cells
    var body: some View {
        HStack(spacing: 0) { cells() }
            .font(.system(size: 11.5).monospacedDigit())
            .foregroundStyle(selected ? Color.white : Inspector.text)
            .frame(minHeight: Inspector.control)
            .background(selected ? Inspector.accent : index % 2 == 1 ? Inspector.zebra : .clear)
    }
}

/// Editor-ux J5, the font row: a family pop-up, the size in pt, bold, italic and underline. Its text is the
/// schema's "Family size [Bold] [Italic] [Underline]".
struct InspectorFont: View {
    @Binding var text: String
    let families: [String]
    let locale: Locale
    var values: [SchematicFont] = []
    var edit: ((String, String) -> Void)? = nil
    @State private var size = ""
    var body: some View {
        let font = values.first ?? LibraryProperties.parseFont(text, locale: locale) ?? SchematicFont()
        let familyMixed = values.contains { $0.name != font.name }, sizeMixed = values.contains { $0.size != font.size }
        let set = { (component: String, value: String, change: (inout SchematicFont) -> Void) in
            if let edit { edit(component, value) }
            else { var f = font; change(&f); text = LibraryProperties.fontText(f, locale: locale) }
        }
        HStack(spacing: 6) {
            InspectorPopup(title: "Font family", options: (familyMixed ? ["—"] : []) + (families.contains(font.name) ? families : [font.name] + families),
                           selection: Binding(get: { familyMixed ? "—" : font.name }, set: { name in guard name != "—" else { return }; set("family", name) { $0.name = name } }))
            InspectorBox(suffix: "pt") {
                TextField(sizeMixed ? "Mixed" : "Font size", text: $size).textFieldStyle(.plain).autocorrectionDisabled().multilineTextAlignment(.trailing)
                    .onChange(of: size) { _, typed in if let value = PropertyFormat.parse(typed, locale: locale), value > 0, sizeMixed || value != font.size && typed != PropertyFormat.number(font.size, digits: 2, locale: locale) { set("size", typed) { $0.size = value } } }
            }.frame(width: sizeMixed ? 70 : 58)
            InspectorIconToggle(title: "Bold", isOn: Binding(get: { font.bold }, set: { on in set("bold", on ? "Yes" : "No") { $0.bold = on } }),
                                mixed: values.contains { $0.bold != font.bold }) { Text("B").bold() }
            InspectorIconToggle(title: "Italic", isOn: Binding(get: { font.italic }, set: { on in set("italic", on ? "Yes" : "No") { $0.italic = on } }),
                                mixed: values.contains { $0.italic != font.italic }) { Text("I").italic().font(.system(size: 13, design: .serif)) }
            InspectorIconToggle(title: "Underline", isOn: Binding(get: { font.underline }, set: { on in set("underline", on ? "Yes" : "No") { $0.underline = on } }),
                                mixed: values.contains { $0.underline != font.underline }) { Text("U").underline() }
        }
        .onAppear { size = sizeMixed ? "" : PropertyFormat.number(font.size, digits: 2, locale: locale) }
        .onChange(of: text) { _, _ in
            let now = LibraryProperties.parseFont(text, locale: locale)?.size ?? font.size
            if PropertyFormat.parse(size, locale: locale) != now { size = sizeMixed ? "" : PropertyFormat.number(now, digits: 2, locale: locale) }
        }
    }
}

/// The modal's top bar: centred tab buttons, 36 pt high.
struct InspectorTabs: View {
    let tabs: [(String, Int?)]
    @Binding var selection: String
    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs.indices, id: \.self) { i in
                let (name, count) = tabs[i], on = selection == name
                Button { selection = name } label: {
                    HStack(spacing: 5) {
                        Text(name).font(.system(size: 11.5, weight: .medium))
                        if let count { Text("\(count)").font(.system(size: 10).monospacedDigit()).foregroundStyle(Inspector.label) }
                    }
                    .foregroundStyle(on ? Inspector.text : Inspector.label).padding(.horizontal, 9).frame(height: 24)
                    .background(on ? Inspector.track : .clear, in: RoundedRectangle(cornerRadius: 6)).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .frame(maxWidth: .infinity).frame(height: 36)
        .overlay(alignment: .bottom) { Inspector.separator.frame(height: 1) }
        .accessibilityRepresentation { Picker("Properties tab", selection: $selection) { ForEach(tabs.map(\.0), id: \.self) { Text($0).tag($0) } }.pickerStyle(.segmented) }
    }
}

/// Glyph tiles (the Power Port board's styles, the Pad board's shapes): a grid of 50 pt tiles, the chosen one accented.
struct InspectorTiles: View {
    let title: String
    let options: [String]
    @Binding var selection: String
    var columns = 4
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: columns), spacing: 4) {
            ForEach(options, id: \.self) { option in
                let on = option == selection
                Button { selection = option } label: {
                    VStack(spacing: 3) {
                        if let asset = Self.pourIcons[option] {
                            Image(asset).renderingMode(.template).resizable().scaledToFit().foregroundStyle(on ? Inspector.accent : Inspector.text).frame(width: 30, height: 20)
                        } else {
                            Canvas { g, size in g.stroke(Self.glyph(option, size), with: .color(on ? Inspector.accent : Inspector.text), lineWidth: option == "Thick Cross" ? 3.5 : 1.3) }.frame(width: 30, height: 20)
                        }
                        Text(option.replacingOccurrences(of: "Ground", with: "GND").replacingOccurrences(of: "Rounded Rectangle", with: "Rounded Rect"))
                            .font(.system(size: 9.5)).foregroundStyle(on ? Inspector.accent : Inspector.label).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .frame(maxWidth: .infinity).frame(height: 50)
                    .background(Inspector.field, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? Inspector.accent : Inspector.separator, lineWidth: on ? 2 : 1))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(option).accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .accessibilityRepresentation { Picker(title, selection: $selection) { ForEach(options, id: \.self) { Text($0).tag($0) } } }
    }
    /// The PCB Polygon board's Fill and Pour over tiles draw image assets (`sw.pour-*`), not Canvas paths.
    static let pourIcons = ["Solid": "sw.pour-solid", "90 Degree": "sw.pour-hatch-90", "45 Degree": "sw.pour-hatch-45", "Horizontal": "sw.pour-hatch-h", "Vertical": "sw.pour-hatch-v", "None": "sw.pour-outline",
                            "Don't pour over": "sw.pour-over-none", "Pour over all": "sw.pour-over-all", "Polygons only": "sw.pour-over-polygons"]
    /// A stem with Altium's power port heads, a pad shape, or a No ERC symbol (the scene's 8-unit marker at 2 pt a unit), in `size`.
    static func glyph(_ option: String, _ size: CGSize) -> Path {
        let w = size.width, h = size.height, m = w / 2
        var p = Path()
        func line(_ a: CGPoint, _ b: CGPoint) { p.move(to: a); p.addLine(to: b) }
        func bar(_ y: CGFloat, _ half: CGFloat) { line(.init(x: m - half, y: y), .init(x: m + half, y: y)) }
        func unit(_ x: CGFloat, _ y: CGFloat) -> CGPoint { .init(x: m + 2 * x, y: h / 2 - 2 * y) }
        switch option {
        case "Thin Cross", "Small Cross", "Thick Cross":
            let half: CGFloat = option == "Small Cross" ? 2 : 4
            line(unit(-half, -half), unit(half, half)); line(unit(-half, half), unit(half, -half))
        case "Checkbox": p.addLines([unit(-4, -4), unit(4, -4), unit(4, 4), unit(-4, 4)]); p.closeSubpath(); p.addLines([unit(-3, 0), unit(-1, -2), unit(3, 3)])
        case "Triangle": p.addLines([unit(-4, -4), unit(4, -4), unit(0, 4)]); p.closeSubpath()
        case "Round": p.addEllipse(in: CGRect(x: m - 9, y: 1, width: 18, height: 18))
        case "Rectangular": p.addRect(CGRect(x: m - 11, y: 2, width: 22, height: 16))
        case "Octagonal": p.addLines([.init(x: m - 6, y: 2), .init(x: m + 6, y: 2), .init(x: m + 11, y: 7), .init(x: m + 11, y: 13), .init(x: m + 6, y: 18), .init(x: m - 6, y: 18), .init(x: m - 11, y: 13), .init(x: m - 11, y: 7)]); p.closeSubpath()
        case "Rounded Rectangle": p.addRoundedRect(in: CGRect(x: m - 11, y: 2, width: 22, height: 16), cornerSize: .init(width: 5, height: 5))
        case "Circle", "Arrow", "Bar", "Wave", "GOST Arrow", "GOST Bar":
            line(.init(x: m, y: h), .init(x: m, y: 7))
            switch option {
            case "Circle": p.addEllipse(in: CGRect(x: m - 3.5, y: 0, width: 7, height: 7))
            case "Arrow": p.addLines([.init(x: m - 5, y: 7), .init(x: m, y: 1), .init(x: m + 5, y: 7)]); p.closeSubpath()
            case "GOST Arrow": p.addLines([.init(x: m - 5, y: 6), .init(x: m, y: 1), .init(x: m + 5, y: 6)])
            case "Wave": p.move(to: .init(x: m - 9, y: 6)); p.addCurve(to: .init(x: m + 9, y: 6), control1: .init(x: m - 3, y: -2), control2: .init(x: m + 3, y: 14))
            default: bar(7, 9); if option == "GOST Bar" { bar(5.5, 9) }
            }
        default:
            // Grounds: the stem from the top, then the head.
            line(.init(x: m, y: 0), .init(x: m, y: 9))
            switch option {
            case "Signal Ground": p.addLines([.init(x: m - 8, y: 9), .init(x: m + 8, y: 9), .init(x: m, y: 17)]); p.closeSubpath()
            case "Earth", "GOST Earth": bar(9, 9); for x in stride(from: m - 8, through: m + 8, by: 5.5) { line(.init(x: x, y: 9), .init(x: x - 4, y: 15)) }
            case "GOST Power Ground": bar(9, 9); bar(13, 6)
            default: bar(9, 9); bar(12.5, 6); bar(16, 3)
            }
        }
        return p
    }
}

/// Editor-ux C, a multi-choice: checkboxes grouped under their option group, a filter and a scrolled list when long, the count
/// chosen, and "Not checked" beside values Swiftium's ERC does not check. `mixed`: values some but not all objects have
/// (indeterminate; a click turns one on for all).
struct InspectorChecklist: View {
    let title: String
    /// The row's caption ("Violations"): above the filter of a long list, beside the count of a short one.
    var caption: String? = nil
    let options: [LibraryProperty.ChoiceMetadata]
    let selected: Set<String>
    var mixed: Set<String> = []
    let toggle: (String, Bool) -> Void
    @State private var filter = ""
    private var long: Bool { options.count > 10 }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let caption, long { captionText(caption) }
            HStack(spacing: 8) {
                if !long, let caption { captionText(caption) }
                if long {
                    InspectorBox {
                        Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Inspector.label)
                        TextField("Filter " + title.lowercased(), text: $filter).textFieldStyle(.plain).autocorrectionDisabled()
                    }
                }
                Spacer(minLength: 0)
                Text(mixed.isEmpty ? "\(selected.count) selected" : "Mixed").font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Inspector.label).fixedSize()
                    .accessibilityIdentifier("library-count-" + title)
            }
            Group {
                if long { ScrollView { list }.frame(height: 260) } else { list }
            }
            .background(Inspector.field, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Inspector.separator))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }
    private func captionText(_ caption: String) -> some View {
        Text(caption).font(.system(size: 11)).foregroundStyle(Inspector.label).padding(.leading, 2)
    }
    private var list: some View {
        let shown = options.filter { filter.isEmpty || $0.caption.localizedCaseInsensitiveContains(filter) || $0.group.localizedCaseInsensitiveContains(filter) }
        let groups = shown.map(\.group).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(groups, id: \.self) { group in
                if Set(options.map(\.group)).count > 1 {
                    Text(group).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Inspector.header).padding(.top, group == groups.first ? 0 : 6)
                }
                ForEach(shown.filter { $0.group == group }, id: \.value) { option in
                    HStack(spacing: 6) {
                        Toggle(option.caption, isOn: Binding(get: { selected.contains(option.value) }, set: { toggle(option.value, $0) }))
                            .toggleStyle(InspectorCheckboxStyle(mixed: mixed.contains(option.value))).accessibilityIdentifier("library-option-" + option.value)
                        Spacer(minLength: 0)
                        if !option.checkedBySwiftium { Text("Not checked").font(.system(size: 10)).foregroundStyle(Inspector.label).fixedSize() }
                    }
                }
            }
            if shown.isEmpty { Text("No match").font(.system(size: 11)).foregroundStyle(Inspector.label) }
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
    }
    /// A comma-separated multi-choice value as its values.
    static func values(_ text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\""))) }.filter { !$0.isEmpty }
    }
    /// `current` with `value` turned on or off, in the options' order.
    static func toggled(_ current: Set<String>, _ value: String, on: Bool, options: [LibraryProperty.ChoiceMetadata]) -> String {
        var set = current; if on { set.insert(value) } else { set.remove(value) }
        return options.map(\.value).filter(set.contains).joined(separator: ",")
    }
}

/// Vertices as the boards' table (#, X, Y, a + / − bar), one per contour; the coordinate text stays one toggle away (QM-U1). A
/// row's tap selects it; + adds after the selected row (else the last) one grid `step` right of it, − removes the selected (else
/// the last). `stride` points at a time (a Bezier's cubic segment: 3), never below `minimum` (polygon 3, Bezier 4, paths 2).
struct InspectorVertexTable: View {
    @Binding var text: String
    let key: String
    let unit: LengthUnit
    let locale: Locale
    /// One grid step in ticks.
    var step: Int64 = 1
    var minimum = 2
    var stride = 1
    var autofocus = false
    /// Row labels for a fixed point count (a bus entry's Start and End) in place of the table.
    var labels: [String]? = nil
    @FocusState private var focusedCell: String?
    @State private var rawText = false
    @State private var selected: (contour: Int, row: Int)?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let labels, let parsed = InspectorPointText(text), parsed.contours.count == 1, parsed.contours[0].count == labels.count {
                ForEach(labels.indices, id: \.self) { row in
                    InspectorLabeled(label: labels[row]) {
                        InspectorBox(prefix: "X", suffix: unit.rawValue) { coordinate(parsed, 0, row, 0) }
                        InspectorBox(prefix: "Y", suffix: unit.rawValue) { coordinate(parsed, 0, row, 1) }
                    }
                }
            } else if !rawText, let parsed = InspectorPointText(text) {
                ForEach(parsed.contours.indices, id: \.self) { contour in
                    if parsed.contours.count > 1 { Text("Contour \(contour + 1)").font(.system(size: 10.5)).foregroundStyle(Inspector.label) }
                    let rows = parsed.contours[contour].count, chosen = selected?.contour == contour ? selected.map { min($0.row, rows - 1) } : nil
                    InspectorTable(columns: [("#", 34), ("X", nil), ("Y", nil)], add: {
                        var updated = parsed; updated.insert(after: chosen, contour: contour, count: stride, step: step, unit: unit); text = updated.text
                        selected = (contour, (chosen ?? rows - 1) + stride)
                    }, remove: {
                        var updated = parsed; updated.remove(contour: contour, row: chosen ?? rows - stride, count: stride); text = updated.text; selected = nil
                    }, canRemove: rows - stride >= minimum, addTitle: "Add Point", removeTitle: "Remove Point",
                       addID: "library-point-add-\(key)-\(contour)", removeID: "library-point-remove-\(key)-\(contour)") {
                        ForEach(0..<rows, id: \.self) { row in
                            InspectorTableRow(index: row, selected: chosen == row) {
                                Text("\(row + 1)").opacity(0.7).padding(.horizontal, 8).frame(width: 34, alignment: .leading)
                                coordinate(parsed, contour, row, 0)
                                coordinate(parsed, contour, row, 1)
                            }
                            .contentShape(Rectangle()).simultaneousGesture(TapGesture().onEnded { selected = (contour, row) })
                            .accessibilityAddTraits(chosen == row ? .isSelected : [])
                        }
                    }
                }
                .task { if autofocus { focusedCell = "0-0-0" } }
            } else {
                TextField(key, text: $text, axis: .vertical).textFieldStyle(.plain).font(.system(size: 12).monospacedDigit())
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .background(Inspector.field, in: RoundedRectangle(cornerRadius: 5)).overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Inspector.fieldBorder))
                    .accessibilityLabel(key + ": one contour per line, points separated by semicolons")
                    .accessibilityIdentifier("library-point-text-" + key)
            }
            if labels == nil {
                Toggle("Edit coordinate text", isOn: $rawText)
                    .toggleStyle(InspectorCheckboxStyle())
                    .accessibilityIdentifier("library-point-text-mode-" + key)
            }
        }
        .onChange(of: focusedCell) { _, cell in
            let parts = cell?.split(separator: "-").compactMap { Int($0) } ?? []
            if parts.count == 3 { selected = (parts[0], parts[1]) }
        }
    }
    private func coordinate(_ parsed: InspectorPointText, _ contour: Int, _ row: Int, _ axis: Int) -> some View {
        TextField(axis == 0 ? "X" : "Y", text: Binding(get: { parsed.coordinate(contour, row, axis) }, set: {
            guard var updated = InspectorPointText(text) else { return }
            updated.set($0, contour: contour, row: row, axis: axis, unit: unit, locale: locale); text = updated.text
        })).textFieldStyle(.plain).autocorrectionDisabled().numericKeyboard().padding(.horizontal, 8).frame(maxWidth: .infinity)
            .focused($focusedCell, equals: "\(contour)-\(row)-\(axis)")
            .accessibilityLabel("\(key) point \(row + 1) \(axis == 0 ? "X" : "Y")")
            .accessibilityIdentifier("library-point-\(key)-\(contour)-\(row)-\(axis == 0 ? "X" : "Y")")
    }
}
