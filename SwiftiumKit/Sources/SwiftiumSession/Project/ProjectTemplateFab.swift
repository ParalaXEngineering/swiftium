import Foundation

/// A fab profile added to a template (plan project-template-workflow 2.2 step 5, 4.2-4.4): its build-up as
/// `Stackups/<fab>-<layers>L-<thickness>.stackup` (`...-<thickness>-<build-up>` for a build-up other than the default), its rules as `Rules/<fab>-<profile>.RUL` (first priority) and its via in
/// the via library (`.PvLib`), each written once: an item the template already has (by `fab` / `profile` tags, its path or the via name) is
/// reported as existing and left alone.
extension ProjectTemplate {
    public struct FabItem: Sendable, Equatable, Codable {
        public enum Kind: String, Sendable, Codable { case stackup, rules, via }
        public enum State: String, Sendable, Codable {
            case new, exists
            /// The rule file exists but was not first: it is moved to first priority.
            case moved = "exists, moved first"
        }
        /// The manifest path (stackup, rules) or the via name.
        public var kind: Kind, path: String, state: State
    }

    /// What `addFabProfile` would write, nothing written: the Boards page's "Will write" summary and `--dry-run`.
    public static func fabProfilePlan(_ profile: FabProfile, layers: Int, thickness: Double? = nil, buildUp: String? = nil, in folder: URL) throws -> [FabItem] {
        let template = try load(from: folder), stack = try profile.stackup(layers: layers, thickness: thickness, buildUp: buildUp)
        let stackTag = profile.stackupTag(stack)
        func item(_ kind: FabItem.Kind, _ list: [Resource], path: String, tag: String) -> FabItem {
            let found = list.first { $0.fab == profile.fab.rawValue && $0.profile == tag } ?? list.first { $0.path.lowercased() == path.lowercased() }
            let state: FabItem.State = found == nil ? .new : kind == .rules && list.first?.path != found?.path ? .moved : .exists
            return FabItem(kind: kind, path: found?.path ?? path, state: state)
        }
        // A via exists by size (drill and pad, whatever its name or description) or by the generated name.
        let vias = readVias(template, issues: [], in: folder).vias.map(\.via)
        let viaExists = vias.contains {
            $0.name.lowercased() == profile.viaName.lowercased()
                || (abs($0.drill - profile.rules.viaDrill) < 1e-4 && abs($0.pad - profile.rules.viaPad) < 1e-4)
        }
        return [item(.stackup, template.stackups, path: "Stackups/\(profile.fab.rawValue)-\(stackTag).stackup", tag: stackTag),
                item(.rules, template.rules, path: "Rules/\(profile.tag).RUL", tag: profile.id),
                FabItem(kind: .via, path: profile.viaName, state: viaExists ? .exists : .new)]
    }

    /// Writes the plan's new items: the stackup included (the default when the template has none), the rule file included at
    /// the top of the list, the via (through, plated, tented both sides; the default when there is none). Returns the plan.
    /// ponytail: one manifest edit per item, not one transaction; a failure keeps the items written before it, which a second
    /// call then reports as existing.
    @discardableResult public static func addFabProfile(_ profile: FabProfile, layers: Int, thickness: Double? = nil, buildUp: String? = nil, to folder: URL) async throws -> [FabItem] {
        try checkWritable(in: folder)
        let plan = try fabProfilePlan(profile, layers: layers, thickness: thickness, buildUp: buildUp, in: folder)
        let stack = try profile.stackup(layers: layers, thickness: thickness, buildUp: buildUp)
        for item in plan where item.state == .moved { try moveRuleFile(item.path, to: 0, in: folder) }
        for item in plan where item.state == .new {
            let original = try manifestData(in: folder), template = try decode(original)
            switch item.kind {
            case .stackup:
                try await addStackupFile(stack.file(fab: profile.fab), path: item.path, original: original,
                                         tags: ["fab": profile.fab.rawValue, "profile": profile.stackupTag(stack)],
                                         makeDefault: !template.stackups.contains { $0.isDefault == true }, to: folder)
            case .rules:
                try await addRuleFile(RuleFile.fab(profile), path: item.path, original: original, tags: ["fab": profile.fab.rawValue, "profile": profile.id],
                                      first: true, to: folder)
            case .via:
                var via = ViaTemplate(name: profile.viaName, drill: profile.rules.viaDrill, pad: profile.rules.viaPad)
                via.tenting = .both
                via.isDefault = !readVias(template, issues: [], in: folder).vias.contains { $0.via.isDefault }
                try addVia(via, to: folder)
            }
        }
        return plan
    }
}
