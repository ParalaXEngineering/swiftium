import Foundation
import SwiftiumEditorPCB
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftUI

/// The design's Test results card: tested pairs or objects, violations and the status chip, the reasons of a partial or
/// unchecked result in a disclosure, Cancel while running.
struct RuleCheckBlock: View {
    let state: RuleCheckState
    /// Why the result no longer describes the draft on the board shown (`RuleCheckState.stale`); nil when current.
    let stale: String?
    /// Names of the pours that need a repour (`RuleCheckFacts.repourLine`).
    let repour: [String]
    let cancel: () -> Void
    /// Open by default: a partial or unchecked result is read with its reasons.
    @State private var reasonsOpen = true

    var body: some View {
        switch state {
        case .idle: EmptyView()
        case .running:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Checking the board…").font(.system(size: 12)).foregroundStyle(Inspector.label)
                Spacer()
                Button("Cancel", action: cancel).font(.system(size: 12)).buttonStyle(.borderless).accessibilityIdentifier("rule-test-cancel")
            }
            .padding(12).background(Inspector.field, in: RoundedRectangle(cornerRadius: 12))
            .accessibilityIdentifier("rule-test-running")
        case .done(let result, _, _):
            let facts = RuleCheckFacts(result, repour: repour)
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    stat(facts.testedLabel, facts.tested, color: Inspector.text)
                    stat("Violations", facts.violations, color: result.violationCount > 0 ? .red : Inspector.text)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Status").font(.system(size: 11)).foregroundStyle(Inspector.label)
                        Text(facts.status).font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(facts.ok == nil ? Color.orange : .green)
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background((facts.ok == nil ? Color.orange : .green).opacity(0.15), in: Capsule())
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !facts.reasons.isEmpty {
                    DisclosureGroup(isExpanded: $reasonsOpen) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(facts.reasons.enumerated()), id: \.offset) { _, reason in
                                Text("• " + reason).font(.system(size: 11)).foregroundStyle(Inspector.label).fixedSize(horizontal: false, vertical: true)
                            }
                        }.padding(.top, 4)
                    } label: {
                        Text(facts.status == "Partial" ? "Why partial" : "Why not checked").font(.system(size: 11))
                    }
                    .tint(Inspector.label).accessibilityIdentifier("rule-test-reasons")
                }
                if let stale { Text(stale).font(.system(size: 11)).foregroundStyle(.orange).accessibilityIdentifier("rule-test-stale") }
                if let line = facts.repourLine { Text(line).font(.system(size: 11)).foregroundStyle(.orange).accessibilityIdentifier("rule-test-repour") }
                Text("Swiftium's own check; agreement with other DRC engines is not verified.").font(.system(size: 10.5)).foregroundStyle(Inspector.label)
            }
            .padding(12).background(Inspector.field, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Inspector.fieldBorder, lineWidth: 0.5))
            .opacity(stale == nil ? 1 : 0.6)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("rule-test-results")
        }
    }

    private func stat(_ label: String, _ value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.system(size: 11)).foregroundStyle(Inspector.label)
            Text(value).font(.system(size: 12, weight: .semibold)).foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
