import Foundation
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession
import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorWorkspace

/// A saved rule with a conceptual drawing, inspect-only: the fallback for a read-only board or a rule decoded without its
/// record keys. Editing is `RuleEditor`.
struct RuleDialog: View {
    let entry: PcbConstraintView.RuleEntry
    let unit: LengthUnit
    @Environment(\.dismiss) private var dismiss
    @State private var savedFieldsOpen = false
    init(entry: PcbConstraintView.RuleEntry, unit: LengthUnit) {
        self.entry = entry; self.unit = unit
        _savedFieldsOpen = State(initialValue: entry.rule.constraints.isEmpty)
    }
    private var facts: RuleDialogFacts { .init(rule: entry.rule, unit: unit) }
    var body: some View {
        ModalShell(icon: "sw.design-rule", subtitle: ConstraintFacts.kindTitle(entry.rule.kind)) { Text("Design Rule") } trailing: {} content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.rule.name.isEmpty ? "Unnamed rule" : entry.rule.name).font(.title2.weight(.semibold)).textSelection(.enabled)
                            Text(ConstraintFacts.kindTitle(entry.rule.kind)).font(.subheadline).foregroundStyle(Inspector.label)
                        }
                        Spacer(minLength: 12)
                        Text(entry.rule.enabled ? "Enabled" : "Disabled").font(.caption.weight(.medium))
                            .padding(.horizontal, 10).padding(.vertical, 5).background(Inspector.track, in: Capsule())
                    }
                    if let filled = ConstraintIllustration.filled(entry.rule, unit: unit) {
                        VStack(alignment: .leading, spacing: 6) {
                            ConstraintIllustrationView(filled: filled).frame(maxWidth: .infinity, maxHeight: 280)
                            Text(filled.drawing.title).font(.caption.weight(.medium))
                            Text(filled.caption).font(.caption).foregroundStyle(Inspector.label)
                        }.padding(14).background(Inspector.field, in: RoundedRectangle(cornerRadius: 12))
                    }
                    section("Rule") {
                        field("Kind", entry.rule.kind)
                        field("Priority", entry.rule.priority.map(String.init) ?? "—")
                        field("Defined in", entry.definedIn)
                        field("Comment", entry.rule.comment)
                    }
                    section("Scopes") {
                        field("Scope 1", entry.rule.scope1, code: true)
                        field("Scope 2", entry.rule.scope2, code: true)
                    }
                    section("Settings") {
                        if facts.decoded.isEmpty { Text("No decoded settings for this saved rule.").font(.caption).foregroundStyle(Inspector.label) }
                        ForEach(Array(facts.decoded.enumerated()), id: \.offset) { _, row in field(row.key, row.value) }
                    }
                    if !facts.profile.isEmpty {
                        section("Impedance profile") {
                            ForEach(Array(facts.profile.enumerated()), id: \.offset) { _, row in field(row.key, row.value, code: row.key == "Profile ID") }
                        }
                    }
                    DisclosureGroup(isExpanded: $savedFieldsOpen) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Undecoded values are shown verbatim. Their units or meaning may be unknown.").font(.caption).foregroundStyle(Inspector.label)
                            ForEach(Array(entry.rule.raw.enumerated()), id: \.offset) { _, row in field(row.key, row.value, code: true, empty: "(empty)") }
                            if entry.rule.raw.isEmpty { Text("No remaining saved fields.").font(.caption).foregroundStyle(Inspector.label) }
                        }.padding(.top, 10)
                    } label: { Text("Saved fields (\(entry.rule.raw.count))").font(.headline) }
                    .accessibilityIdentifier("rule-saved-fields")
                }.padding(20)
            }.background(Inspector.panel)
        } footer: {
            Spacer(minLength: 8)
            Button("Close") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.cancelAction).accessibilityIdentifier("rule-close")
        }
        .foregroundStyle(Inspector.text).modalSizing(.form).accessibilityIdentifier("rule-dialog")
    }
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            content()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func field(_ name: String, _ value: String, code: Bool = false, empty: String = "—") -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(name).font(.system(size: 12)).foregroundStyle(Inspector.label).frame(width: 125, alignment: .leading)
            Text(value.isEmpty ? empty : value).font(.system(size: 12, design: code ? .monospaced : .default))
                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }.accessibilityElement(children: .combine)
    }
}
