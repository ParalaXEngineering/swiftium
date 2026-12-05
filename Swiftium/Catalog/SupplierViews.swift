import SwiftUI
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumModel

/// A supplier name with its icon, as in the catalog records table (`SupplierIcon`, else the generic `sw.supplier` asset).
struct SupplierNameLabel: View {
    let name: String
    var body: some View {
        // A Label, not an HStack: macOS menu and segmented pickers only keep the icon of a Label.
        Label {
            Text(name)
        } icon: {
            Image(SupplierIcon.asset(for: name) ?? "sw.supplier").accessibilityHidden(true)
        }
    }
}

/// The state of one supplier value against the record's, as text and colour (never colour alone). Shared by the single-part panel and the batch sheet.
/// A suggested mapping (name rule, 3.3) whose value is open reads "Suggested": the user confirms it by ticking.
struct SupplierStatePill: View {
    let state: SupplierEnrichment.State
    var suggested = false
    var help = ""
    var body: some View {
        let (title, color): (String, Color) = switch state {
        case .new where suggested, .different where suggested: ("Suggested", .blue)
        case .same: ("Same", .secondary)
        case .different: ("Different", .orange)
        case .new: ("New", .green)
        case .notMapped: ("Not mapped", .secondary.opacity(0.7))
        case .kept: ("Kept", .secondary)
        case .unconvertible: ("Unconverted", .red)
        }
        Text(title).font(.caption2.weight(.semibold)).foregroundStyle(color).padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule()).lineLimit(1).help(help)
    }
}

// MARK: - Component AI (D4): the Check values caption and the two bands

/// "Same fact: <reason>" / "May differ: <reason>" (+ " (on-device model)"): text, not only color. It informs; it never changes a tick or a pick.
struct FindingCaption: View {
    let finding: SupplierValueFinding
    @Environment(\.colorScheme) private var scheme
    static func text(_ finding: SupplierValueFinding) -> String { (finding.same ? "Same fact: " : "May differ: ") + finding.reason + (finding.byModel ? " (on-device model)" : "") }
    var body: some View {
        Text(Self.text(finding)).font(.caption).foregroundStyle(finding.same ? Color.secondary : Color(red: scheme == .dark ? 0.80 : 0.40, green: scheme == .dark ? 0.65 : 0.16, blue: scheme == .dark ? 1.0 : 0.62))
            .accessibilityIdentifier("component-finding-\(finding.column)")
    }
}
