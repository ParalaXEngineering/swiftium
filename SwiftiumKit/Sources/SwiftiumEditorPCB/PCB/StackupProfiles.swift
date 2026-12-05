import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// Add Profile (its sheet) or Remove Profile (its confirmation) on the Impedances page, for a board or a `.stackup` file alike.
public enum StackupProfileRequest: Identifiable {
    case add(UUID)
    /// The profile by saved identity, confirmed against whatever version is shown then.
    case remove(UUID, profile: PcbConstraintEdit.ProfileRef, message: String)
    public var id: UUID { switch self { case .add(let id), .remove(let id, _, _): id } }
}

/// Add Profile and Remove Profile: one transaction on a board (one undo step), one write on a `.stackup` file.
extension StackupEditing {
    public func addProfileRefusal(_ stack: PcbLayerStack, readOnly: String? = nil) -> String? {
        readOnly ?? stackRefusal ?? (stack.layers.contains { $0.kind == .signal } ? nil : "The stack has no signal layer for a profile.")
    }

    public func removeProfileRefusal(_ stack: PcbLayerStack, profile: Int?, readOnly: String? = nil) -> String? {
        if let reason = readOnly ?? stackRefusal { return reason }
        guard let profile, stack.impedanceProfiles.indices.contains(profile) else { return "No impedance profile is selected." }
        return PcbConstraintEdit.ProfileRef(stack.impedanceProfiles[profile]) == nil ? "The profile has no saved identity to edit." : nil
    }

    /// Opens the confirmation for `stack`'s profile `index`; `undo` says whether Undo restores it (a board) or the file is
    /// written at once.
    public func requestRemoveProfile(_ stack: PcbLayerStack, profile index: Int, undo: Bool) {
        guard removeProfileRefusal(stack, profile: index) == nil else { return }
        let p = stack.impedanceProfiles[index], lines = p.solutions.count
        profileRequest = .remove(UUID(), profile: PcbConstraintEdit.ProfileRef(p)!, message: "Remove the impedance profile \(PcbStackFacts.profileName(p))"
                                 + (lines == 0 ? "" : " and its \(lines) line\(lines == 1 ? "" : "s")") + (undo ? "? Undo restores it." : "? The file is written at once."))
    }

    /// The sheet's Add: each line's width solved off the main actor at the target (`PcbImpedanceDetail.newProfile`), then one
    /// "Add Profile" edit. False when refused (the reason in `error`).
    public func addProfile(_ stack: PcbLayerStack, differential: Bool, target: Double, tolerance: Double, gap: Int64?,
                           lines: [(layer: UInt32, top: UInt32?, bottom: UInt32?)]) async -> Bool {
        do {
            let edit = try await Task.detached(priority: .userInitiated) {
                try PcbImpedanceDetail.newProfile(stack, differential: differential, target: target, tolerance: tolerance, gap: gap, lines: lines)
            }.value
            return await apply([edit], label: "Add Profile")
        } catch {
            self.error = (error as? PcbImpedanceDetail.Refusal)?.reason ?? String(describing: error)
            return false
        }
    }

    public func confirmRemoveProfile(_ profile: PcbConstraintEdit.ProfileRef) async -> Bool {
        await apply([.removeImpedanceProfile(profile)], label: "Remove Profile")
    }
}
