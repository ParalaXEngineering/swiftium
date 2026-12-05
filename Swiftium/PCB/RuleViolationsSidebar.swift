import SwiftUI
import ParalaXSwiftUI
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// drc-view U1 sizes: Mac rows 26 pt (violations 40), iPad rows 40 pt and actions 48 pt.
private enum DrcLayout {
    #if os(macOS)
    static let row: CGFloat = 26, violation: CGFloat = 40, action: CGFloat = 26
    #else
    static let row: CGFloat = 40, violation: CGFloat = 48, action: CGFloat = 48
    #endif
    static func color(_ kind: String) -> Color {
        let c = ViolationMarker.Family(kind: kind).color
        return Color(red: Double(c.red), green: Double(c.green), blue: Double(c.blue))
    }
}

extension PcbViewer {
    /// The pasteboard writer of Copy Report, installed at launch.
    static func installCopyText() {
        copyText = { text in
            #if os(macOS)
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
            #else
            UIPasteboard.general.string = text
            #endif
        }
    }
}

/// The Rule Violations sidebar at the leading edge of the board tab's 2D canvas (View > Rule Violations, the status bar's count
/// capsule): search and filter chips, Run DRC and the checked time, the rules with their counts expanding to their violations
/// (Up/Down move the focus in navigation order), the open total and the waived count. Laid out like the Place Part sidebar.
/// drc-final W1: the saved waivers' violations are listed only through the "+ Filter" Show menu, struck through and dimmed.
struct RuleViolationsSidebar: View {
    @Bindable var pcb: PcbViewer
    @State private var open: Set<Int> = []
    @FocusState private var listFocused: Bool

    var body: some View {
        let groups = pcb.shownViolations, filter = pcb.violationFilter
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Rule Violations").font(.headline)
                Spacer()
                Button { pcb.leaveViolationMode() } label: { Image(systemName: "xmark.circle").frame(minWidth: DrcLayout.action, minHeight: DrcLayout.action) }
                    .buttonStyle(.plain).help("Exit Rule Violations (Esc in this list, Shift-Cmd-E)").accessibilityLabel("Exit Rule Violations")
                    .accessibilityIdentifier("drc-exit")
            }
            .padding(.horizontal, 10).padding(.top, 6)
            InlineFilterBar(prompt: "Search nets, designators, rules", text: $pcb.violationFilter.query, identifier: "drc-search")
            chips.padding(.horizontal, 10)
            HStack(spacing: 8) {
                Button { pcb.runDesignRuleCheck() } label: { Label("Run DRC", systemImage: "arrow.clockwise").frame(minHeight: DrcLayout.action) }
                    .disabled(pcb.liveCheck == .checking).accessibilityIdentifier("drc-run")
                Group {
                    if pcb.liveCheck == .checking { Text("Checking rules...") }
                    else if let at = pcb.checkedAt { Text("Checked \(at, style: .relative) ago") }
                }
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 10)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Text("Rules").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                            .padding(.horizontal, 10).frame(height: 22, alignment: .center)
                        let starts = groups.reduce(into: [0]) { $0.append($0.last! + $1.rows.count) }
                        ForEach(Array(groups.enumerated()), id: \.element.id) { g, group in
                            groupRow(group)
                            if open.contains(group.rule) || !filter.query.isEmpty {
                                ForEach(Array(group.rows.enumerated()), id: \.element.id) { i, row in violationRow(row, number: starts[g] + i).id(row.id) }
                            }
                        }
                        if groups.isEmpty {
                            Text(pcb.violationList.total == 0 ? "No rule violations." : "No violation matches the search and filters.")
                                .font(.system(size: 12)).foregroundStyle(.secondary).padding(10)
                        }
                    }
                }
                .onChange(of: pcb.focusedViolation) { _, key in
                    guard let key, let group = pcb.violationList.group(of: key) else { return }
                    open.insert(group.rule); proxy.scrollTo(key)
                }
            }
            .focusable().focused($listFocused)
            .onKeyPress(.downArrow) { pcb.stepViolation(1); return .handled }
            .onKeyPress(.upArrow) { pcb.stepViolation(-1); return .handled }
            .onKeyPress(.escape) { pcb.leaveViolationMode(); return .handled }
            Divider()
            HStack(spacing: 8) {
                Text("\(pcb.violationList.total.formatted()) open").accessibilityIdentifier("drc-total")
                Text("\(pcb.violationList.waivedCount.formatted()) waived").accessibilityIdentifier("drc-waived")
            }
            .font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.bottom, 6)
        }
        .frame(width: 260)
        .background(.background.secondary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("drc-sidebar")
    }

    /// A chip per active filter (with its remove x; Show: "With waived" or "Waived only"), then "+ Filter": a menu of nets,
    /// layers, object kinds and Show (open only, open and waived, waived only).
    private var chips: some View {
        let f = pcb.violationFilter, list = pcb.violationList
        let active: [(String, () -> Void)] = [
            f.net.map { n in ("Net: " + n, { pcb.violationFilter.net = nil }) }, f.layer.map { n in ("Layer: " + n, { pcb.violationFilter.layer = nil }) },
            f.objectKind.map { n in ("Object: " + n, { pcb.violationFilter.objectKind = nil }) },
            f.show == .open ? nil : (f.show == .all ? "With waived" : "Waived only", { pcb.violationFilter.show = .open }),
        ].compactMap { $0 }
        return FlowRow {
            ForEach(active, id: \.0) { title, clear in
                Button { clear() } label: {
                    HStack(spacing: 4) { Text(title).lineLimit(1); Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                        .font(.system(size: 11)).padding(.horizontal, 8).frame(height: 22).background(Capsule().fill(ParalaXTheme.accentFill.opacity(0.2)))
                }
                .buttonStyle(.plain).accessibilityLabel("Remove filter " + title)
            }
            Menu {
                Menu("Net") { ForEach(list.nets, id: \.self) { n in Button(n) { pcb.violationFilter.net = n } } }
                Menu("Layer") { ForEach(list.layers, id: \.self) { n in Button(n) { pcb.violationFilter.layer = n } } }
                Menu("Object Kind") { ForEach(list.objectKinds, id: \.self) { n in Button(n) { pcb.violationFilter.objectKind = n } } }
                Picker("Show", selection: $pcb.violationFilter.show) {
                    ForEach(RuleViolationList.Filter.Show.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.menu)
            } label: {
                Text("+ Filter").font(.system(size: 11)).padding(.horizontal, 8).frame(height: 22)
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).accessibilityIdentifier("drc-filter-add")
        }
    }

    private func groupRow(_ group: RuleViolationList.Group) -> some View {
        let expanded = open.contains(group.rule) || !pcb.violationFilter.query.isEmpty
        return Button { if open.contains(group.rule) { open.remove(group.rule) } else { open.insert(group.rule) } } label: {
            HStack(spacing: 6) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).frame(width: 10)
                RoundedRectangle(cornerRadius: 2).fill(DrcLayout.color(group.kind)).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 0) {
                    Text(group.name).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
                    if group.kindTitle != group.name { Text(group.kindTitle).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer(minLength: 0)
                Text(group.rows.count.formatted()).font(.system(size: 12)).foregroundStyle(Color.primary.opacity(0.48))
            }
            .padding(.horizontal, 10).frame(minHeight: DrcLayout.row).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityIdentifier("drc-group-\(group.rule)").accessibilityAddTraits(expanded ? .isSelected : [])
    }

    private func violationRow(_ row: RuleViolationList.Row, number: Int) -> some View {
        let selected = pcb.focusedViolation == row.id
        return Button { pcb.focusViolation(row.id); listFocused = true } label: {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    // A waived row (Show filter): struck through and dimmed, as the mockup's `.row.waived`.
                    Text(row.objectsLine).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                        .strikethrough(row.violation.waived).opacity(row.violation.waived ? 0.6 : 1)
                    Spacer(minLength: 4)
                    Text(row.value(pcb.editor.unit)).font(.system(size: 11, design: .monospaced)).lineLimit(1)
                }
                Text(row.subLine).font(.system(size: 10)).lineLimit(1).foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
            }
            .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .padding(.leading, 30).padding(.trailing, 10).frame(minHeight: DrcLayout.violation).contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 7).fill(selected ? ParalaXTheme.accentFill : .clear).padding(.horizontal, 4))
        }
        .buttonStyle(.plain).accessibilityIdentifier("drc-row-\(number)").accessibilityAddTraits(selected ? .isSelected : [])
        // drc-final W2: Waive / Unwaive as the strip's action (disabled on a read-only board or before the check).
        .contextMenu {
            Button(row.violation.waived ? "Unwaive" : "Waive", systemImage: row.violation.waived ? "shield.slash" : "checkmark.shield") { pcb.toggleWaiver(row.id) }
                .disabled(!pcb.canEditWaivers)
        }
    }
}

/// The chips wrapped over as many lines as they need.
private struct FlowRow: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { place(proposal.width ?? 240, subviews, apply: nil) }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        _ = place(bounds.width, subviews) { view, p in view.place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), proposal: .unspecified) }
    }
    private func place(_ width: CGFloat, _ subviews: Subviews, apply: ((LayoutSubview, CGPoint) -> Void)?) -> CGSize {
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let s = view.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width { x = 0; y += line + 4; line = 0 }
            apply?(view, CGPoint(x: x, y: y)); x += s.width + 4; line = max(line, s.height); widest = max(widest, x)
        }
        return CGSize(width: min(widest, width), height: y + line)
    }
}

/// The board tab's bottom bar while a violation is focused (drc-view U1): its kind badge and title with "i of N listed", the
/// seven facts (rule, scope, measured / required with a meter, constraint, the two objects, location), then the cluster
/// (`EditorCommand.cluster`: Previous, Next, Zoom to It, Copy Report, Close).
struct ViolationStrip: View {
    var pcb: PcbViewer
    let row: RuleViolationList.Row
    let context: CommandContext

    var body: some View {
        let group = pcb.violationList.group(of: row.id), unit = pcb.editor.unit
        let listed = RuleViolationList.navigation(pcb.shownViolations), i = listed.firstIndex { $0.id == row.id }
        let v = row.violation, kind = group?.kind ?? row.kind
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(ViolationMarker.badge(kind: kind)).font(.system(size: 10, weight: .bold)).foregroundStyle(.black)
                        .padding(.horizontal, 5).frame(minWidth: 20, minHeight: 18).background(RoundedRectangle(cornerRadius: 4).fill(DrcLayout.color(kind)))
                    Text(group?.kindTitle ?? kind).font(.headline).lineLimit(2)
                }
                Text((i.map { "\(($0 + 1).formatted()) of \(listed.count.formatted()) listed" } ?? "not in the filtered list") + (v.waived ? " · waived" : ""))
                    .font(.caption).foregroundStyle(.secondary)
                if let note = pcb.violationNote { Text(note).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("drc-note") }
            }
            .frame(width: 190, alignment: .topLeading).padding(.horizontal, 12).padding(.vertical, 10)
            Divider()
            Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow {
                    cell("Rule", (group.map { "\($0.name)\($0.priority.map { " · priority \($0)" } ?? "")" } ?? v.rule))
                    cell("Scope", group?.scope ?? "", mono: true)
                    VStack(alignment: .leading, spacing: 2) {
                        cell("Measured / required", row.value(unit), mono: true)
                        if v.required > 0, kind.caseInsensitiveCompare("ShortCircuit") != .orderedSame {
                            ProgressView(value: min(1, max(0, v.measured / v.required))).frame(width: 90).tint(DrcLayout.color(kind)).accessibilityHidden(true)
                        }
                    }
                    cell("Constraint", group?.constraint ?? "")
                }
                GridRow {
                    cell("Object 1", row.objects.first?.text ?? "none")
                    cell("Object 2", row.objects.count > 1 ? row.objects[1].text : "none")
                    cell("Location", row.location(unit) + " · " + row.layer, mono: true)
                    cell("Waiver", pcb.waiverText(v))
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            CommandCluster(commands: EditorCommand.cluster(context), context: context, columns: 3, narrow: false).fixedSize()
                .padding(.top, 10).frame(maxHeight: .infinity, alignment: .top).padding(.horizontal, 12)
        }
        .font(.callout)
        .frame(maxWidth: .infinity).frame(height: SelectionBar.height)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("drc-strip")
    }

    private func cell(_ title: String, _ value: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value.isEmpty ? "—" : value).font(mono ? .system(size: 12, design: .monospaced) : .system(size: 12)).lineLimit(2).textSelection(.enabled).help(value)
        }
    }
}
