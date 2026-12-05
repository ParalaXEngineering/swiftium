import SwiftUI
import SwiftiumEditorWorkspace
import SwiftiumSession

/// The "+ Fab profile" picker (plan project-template-workflow step 9) of the Stackups and Rules pages: the fab's profiles with their
/// main limits, Layers and Thickness, and Add (`ProjectTemplateViewModel.addFabProfile`: stackup, rule file and via, once).
struct FabProfilePicker: View {
    @Bindable var model: ProjectTemplateViewModel
    /// The page the picker opened from: a refusal shows there.
    var onRules = false
    @Environment(\.dismiss) private var dismiss
    @State private var fab = FabProfile.Fab.eurocircuits
    @State private var selected = 0
    @State private var layers = 4
    @State private var thickness = 1.55
    @State private var buildUp: String?

    private var rows: [FabProfile] { FabProfile.all.filter { $0.fab == fab && $0.stackups.contains { $0.layers == layers } } }
    private var profile: FabProfile? { rows.indices.contains(selected) ? rows[selected] : rows.first }
    private var thicknesses: [Double] { profile?.thicknesses(layers: layers) ?? [] }
    private var chosen: Double { thicknesses.contains { abs($0 - thickness) < 0.001 } ? thickness : thicknesses.first ?? thickness }
    /// The build-ups of the chosen thickness (several only for JLCPCB); `chosenBuildUp` nil = the default.
    private var buildUps: [FabProfile.Stackup] { (try? profile?.stackups(layers: layers, thickness: chosen)) ?? [] }
    private var chosenBuildUp: String? { buildUps.contains { $0.name == buildUp } ? buildUp : nil }
    /// A value in the template's unit, without the unit (the column titles name it).
    private func mm(_ value: Double) -> String { ProjectTemplateViewModel.number(value, model.unit) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Add a fab profile").font(.system(size: 14, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Picker("Fab", selection: $fab) { ForEach(FabProfile.Fab.allCases, id: \.self) { Text($0.display).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().fixedSize().accessibilityIdentifier("template-fab-picker-fab")
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                GridRow {
                    let unit = " (\(model.unit.rawValue))"
                    ForEach(["Profile", "Track / clearance" + unit, "Via drill / pad" + unit, "Min hole" + unit, "Max thickness" + unit, "Added"], id: \.self) {
                        Text($0).font(.system(size: 11, weight: .semibold)).foregroundStyle(Inspector.label)
                    }
                }
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    let added = model.isFabProfileAdded(row, layers: layers, thickness: chosen, buildUp: index == selected ? chosenBuildUp : nil), r = row.rules
                    GridRow {
                        Text(row.display)
                        Text("\(mm(r.trackMin)) / \(mm(r.clearance))\(row.assumed.contains("trackMin") ? " assumed" : "")")
                        Text("\(mm(r.viaDrill)) / \(mm(r.viaPad))")
                        Text(mm(r.pthDrillMin))
                        Text(mm(r.maxThickness))
                        if added { Image(systemName: "checkmark").accessibilityLabel("Added") } else { Color.clear.frame(width: 1, height: 1) }
                    }
                    .font(.system(size: 12)).padding(.vertical, 3).contentShape(Rectangle())
                    .background(index == selected ? Inspector.tint : Color.clear, in: RoundedRectangle(cornerRadius: 4))
                    .onTapGesture { selected = index }
                    .accessibilityElement(children: .combine).accessibilityAddTraits(index == selected ? .isSelected : [])
                    .accessibilityIdentifier("template-fab-picker-row-\(row.tag)")
                }
            }
            HStack {
                let counts = FabProfile.layerCounts(fab)
                Picker("Layers", selection: $layers) { ForEach(counts, id: \.self) { Text("\($0)").tag($0) } }
                    .layerCountStyle(counts.count).fixedSize().accessibilityIdentifier("template-fab-picker-layers")
                Picker("Thickness", selection: Binding { chosen } set: { thickness = $0 }) {
                    ForEach(thicknesses, id: \.self) { Text(ProjectTemplateViewModel.length($0, model.unit)).tag($0) }
                }
                .fixedSize().accessibilityIdentifier("template-fab-picker-thickness")
                if buildUps.count > 1 {
                    Picker("Build-up", selection: Binding { chosenBuildUp ?? buildUps[0].name } set: { buildUp = $0 }) {
                        ForEach(buildUps, id: \.name) { Text(buildUpLabel($0, model.unit)).tag($0.name) }
                    }
                    .fixedSize().accessibilityIdentifier("template-fab-picker-buildup")
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.accessibilityIdentifier("template-fab-picker-cancel")
                Button("Add") {
                    guard let profile else { return }
                    let layers = layers, thickness = chosen, buildUp = chosenBuildUp
                    Task { await model.addFabProfile(profile, layers: layers, thickness: thickness, buildUp: buildUp, onRules: onRules) }
                    dismiss()
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(model.stackupBusy || profile.map { model.isFabProfileAdded($0, layers: layers, thickness: chosen, buildUp: chosenBuildUp) } ?? true)
                .accessibilityIdentifier("template-fab-picker-add")
            }
            if let profile, let stack = try? profile.stackup(layers: layers, thickness: chosen, buildUp: chosenBuildUp) {
                Text(label(profile, stack)).font(.system(size: 11)).foregroundStyle(profile.assumed.isEmpty && stack.provenance != .derived ? Inspector.label : Color.orange)
                    .accessibilityIdentifier("template-fab-picker-label")
            }
            Text("Values from the fab's published tables; keep a margin above them.").font(.system(size: 11)).foregroundStyle(Inspector.label)
        }
        .padding(16).frame(minWidth: 560)
        .onChange(of: fab) { selected = 0; if !FabProfile.layerCounts(fab).contains(layers) { layers = 4 } }
        .onChange(of: layers) { selected = 0 }
    }

    /// The value label of the selected row: sourced, derived or assumed (plan 4.2).
    private func label(_ profile: FabProfile, _ stack: FabProfile.Stackup) -> String {
        var parts = [profile.assumed.isEmpty ? "Other rules sourced from the fab's tables." : "Assumed: \(profile.assumed.sorted().joined(separator: ", ")) (not captured from the fab's page)."]
        let altium = profile.values.filter { $0.provenance == .altiumDefault }.map(\.key)
        if !altium.isEmpty { parts.append("Default values: \(altium.joined(separator: ", ")) (the fab publishes no value).") }
        if stack.provenance == .derived { parts.append("Build-up derived, confirm in the Eurocircuits Buildup Editor.") }
        if profile.tag == "eurocircuits-6C" { let l = { (v: Double) in ProjectTemplateViewModel.length(v, model.unit) }; parts.append("Via pad \(l(0.60)) = drill + \(l(0.35)); a tighter \(l(0.25)) / \(l(0.50)) is also used.") }
        return parts.joined(separator: " ")
    }
}

/// A Build-up picker row: name, copper weight when the fab names it, total thickness and provenance.
func buildUpLabel(_ stack: FabProfile.Stackup, _ unit: LengthUnit) -> String {
    ([stack.name] + (stack.copperWeight.map { [$0] } ?? []) + [ProjectTemplateViewModel.length((stack.total * 1000).rounded() / 1000, unit), stack.provenance.rawValue])
        .joined(separator: " · ")
}

extension View {
    /// A Layers picker: segmented for at most three counts, a menu otherwise (JLCPCB 2 to 32).
    @ViewBuilder func layerCountStyle(_ count: Int) -> some View {
        if count <= 3 { pickerStyle(.segmented) } else { pickerStyle(.menu) }
    }
}
