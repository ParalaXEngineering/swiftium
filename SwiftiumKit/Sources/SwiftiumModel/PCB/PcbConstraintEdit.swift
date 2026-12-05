import Foundation

/// One edit of a binary PcbDoc's saved constraints, applied by `PcbDocument.applying(_:)` (AltiumFormats) to the native
/// records: Rules6, and the Board6 layer stack and impedance profiles, where every saved
/// representation of a field is written. Values are native text (`12mil`, `TRUE`, `50.000`, `0.035mm`); a stale reference
/// or an unsafe write is refused.
public enum PcbConstraintEdit: Sendable, Equatable {
    /// A rule as last decoded: its Rules6 record index, `RULEKIND`, `NAME` and, when known, `UNIQUEID`, all checked before the
    /// edit applies.
    public struct RuleRef: Sendable, Equatable, Hashable, Codable {
        public var index: Int, kind: String, name: String
        /// The record's `UNIQUEID` as saved; nil skips the check (a reference built from index, kind and name only).
        public var uniqueID: String?
        public init(index: Int, kind: String, name: String, uniqueID: String? = nil) {
            self.index = index; self.kind = kind; self.name = name; self.uniqueID = uniqueID
        }
        public init(_ rule: PcbRules.Rule) {
            self.init(index: rule.index, kind: rule.kind, name: rule.name,
                      uniqueID: rule.native.first { $0.key.uppercased() == "UNIQUEID" }?.value)
        }
    }

    /// A physical stack row as last decoded: its `V9_STACK_LAYER<i>_ID` GUID (braces and case ignored), V7 `LAYERID` and
    /// `NAME`, all checked before the edit applies.
    public struct LayerRef: Sendable, Equatable, Hashable, Codable {
        public var guid: String, layerID: UInt32, name: String
        public init(guid: String, layerID: UInt32, name: String) { self.guid = guid; self.layerID = layerID; self.name = name }
        /// Nil for a row without `ID` or `LAYERID`.
        public init?(_ layer: PcbLayerStack.Layer) {
            guard let guid = layer.guid, let id = layer.layerID else { return nil }
            self.init(guid: guid, layerID: id, name: layer.name)
        }
    }
    /// A V9 impedance profile as last decoded: its `V9_IMPEDANCEPROFILE<i>` row, `ID` GUID and `NAME` (empty when unnamed).
    public struct ProfileRef: Sendable, Equatable, Hashable, Codable {
        public var index: Int, id: String, name: String
        public init(index: Int, id: String, name: String) { self.index = index; self.id = id; self.name = name }
        public init?(_ profile: PcbLayerStack.ImpedanceProfile) {
            guard let row = profile.row, let id = profile.id else { return nil }
            self.init(index: row, id: id, name: profile.name ?? "")
        }
    }

    /// Replaces a kind-specific value the record has, in place (a missing key is refused), for a field `PcbRuleSchema` marks
    /// editable. Choice fields take their documented spellings; limits stay ordered min ≤ preferred ≤ max. A field's twin keys
    /// (`GAP`, `GENERICCLEARANCE`) are written together, and a family key (`<CU>_MINWIDTH`) writes every saved key of the family.
    case ruleValue(rule: RuleRef, key: String, value: String)
    /// Sets the saved `OBJECTCLEARANCES` cell `first`-`second` (object words as saved, `Track`, `SMDPad`; that order) of a
    /// Clearance or BoardOutlineClearance rule to a length (`8mil`) or 1/10000 mil integer. A cell not saved is refused.
    case ruleClearance(rule: RuleRef, first: String, second: String, value: String)
    case ruleEnabled(RuleRef, Bool)
    /// Names are unique per file, case-insensitively.
    case ruleName(RuleRef, String)
    case ruleComment(RuleRef, String)
    /// Query-language text kept verbatim; nil leaves that scope unchanged.
    case ruleScopes(RuleRef, scope1: String?, scope2: String?)
    /// Appends a copy with this name, a fresh `UNIQUEID` and the lowest priority of its kind.
    case ruleDuplicate(from: RuleRef, name: String)
    /// Removes the record; later priorities of its kind close the gap. The last rule of a kind is not deleted.
    case ruleDelete(RuleRef)
    /// Moves the rule to priority `to` (1 = highest) among rules of its kind, shifting the ones between.
    case rulePriority(RuleRef, to: Int)
    /// Import Rules: removes the `removing` rules (no RoomDefinition), then appends each record text (`|KEY=VALUE…` as Rules6
    /// saves it, without kind prefix and NUL) with its kind's ordinal. Every touched kind is renumbered 1..n: imported rules
    /// first in list order, then the board's remaining ones in their old order. An imported `UNIQUEID` another rule has is
    /// replaced by a fresh one and `DEFINEDBYLOGICALDOCUMENT=TRUE` becomes `FALSE`. Refused: an unknown kind, a RoomDefinition,
    /// a record without `NAME`, `PRIORITY` or `UNIQUEID`, a name another resulting rule has (ignoring case), a scope the query
    /// parser rejects, and a profile-driven rule whose `IMPEDANCEPROFILEID` the board's stack lacks.
    case ruleImport(records: [Data], removing: [RuleRef])

    /// Layer stack fields. Names and materials are printable ASCII; unique names, ignoring case.
    case layerName(LayerRef, String)
    /// A length with its unit (`0.035mm`, `1.4mil`, `35um`): copper thickness or dielectric/solder mask height.
    case layerThickness(LayerRef, String)
    /// Dielectric or solder mask material text; a library material (XML `EntityReference`) is refused.
    case layerMaterial(LayerRef, String)
    /// Relative permittivity (`DIELCONST`), a decimal number.
    case layerDielectricConstant(LayerRef, String)
    /// `DIELLOSSTANGENT`, a decimal number.
    case layerLossTangent(LayerRef, String)
    /// Copper weight with its unit (`1oz`, `28.34952g`), saved only in the XML; the thickness is not changed.
    case copperWeight(LayerRef, String)
    /// A dielectric row's kind among `dielectricKinds` (`DIELTYPE` 0/1/2 and the XML `TypeId`); copper, solder mask and other
    /// rows keep theirs.
    case layerType(LayerRef, PcbLayerStack.Kind)
    /// Impedance profile target in ohm (a whole number: Altium names profiles by it, `S50`, `D100`) and tolerance in percent.
    case profileTarget(ProfileRef, String)
    case profileTolerance(ProfileRef, String)
    /// The saved width and differential gap of a profile on one copper layer, a length with its unit. Calculated impedance and
    /// other solver results stay as saved.
    case traceWidth(ProfileRef, layer: LayerRef, String)
    case traceGap(ProfileRef, layer: LayerRef, String)
    /// Enables or disables a profile's impedance lines on one copper layer, or (`layer` nil) every line of the profile, as
    /// Altium's profile toggle does. A board sets its V9 lines' `ENABLED` and its XML lists only
    /// enabled lines; a `.stackup` has no enabled flag: disabling removes the lines, enabling a layer without a line is refused.
    case profileEnabled(ProfileRef, layer: LayerRef?, Bool)
    /// One line of a new impedance profile: its signal layer, the reference copper above and below (nil: none) and the width and,
    /// for a pair, the gap as lengths with their unit (`5.2mil`), Swiftium's solve at the target (`PcbImpedanceDetail.newProfile`).
    public struct NewProfileLine: Sendable, Equatable, Hashable, Codable {
        public var layer: LayerRef, top: LayerRef?, bottom: LayerRef?
        public var width: String, gap: String?
        public init(layer: LayerRef, top: LayerRef?, bottom: LayerRef?, width: String, gap: String?) {
            self.layer = layer; self.top = top; self.bottom = bottom; self.width = width; self.gap = gap
        }
    }
    /// Adds an impedance profile after the saved ones: the automatic name (`S50`, `D100`), the whole target
    /// in ohm, the tolerance in percent and one enabled line per `lines` entry (a reference directly above or below the signal
    /// layer, no copper between), with no solver results, so Altium shows it not updated until its own update.
    case addImpedanceProfile(differential: Bool, target: String, tolerance: String, lines: [NewProfileLine])
    /// Removes the profile and all its lines; refused while a rule takes its widths from it.
    case removeImpedanceProfile(ProfileRef)
    /// Adds a copper layer (an internal plane when `plane`, else a signal layer) and a dielectric directly below it
    /// 12.3, as Altium 26.1.1 does): above the copper layer `of`, or (`below`) above the copper layer under `of`. The id is the
    /// lowest free Mid-Layer or Internal Plane; a signal layer's name defaults to the lowest free `Layer <n>`, a plane's to the
    /// board's saved name for that id; the copper is Altium's default 1 oz foil (`1.378mil`); the dielectric is Altium's default
    /// prepreg (`PP-006`, `2.8mil`, Dk 4.1, Df 0.02) named the lowest free `Dielectric <n>`; both rows get new GUIDs.
    case addLayer(of: LayerRef, below: Bool, plane: Bool, name: String?)
    /// Removes an inner copper layer and the dielectric directly below it; refused while anything uses the layer.
    case removeLayer(LayerRef)
    /// Move Up / Move Down: an inner copper layer swaps places with the next copper layer above
    /// (`up`) or below; every dielectric stays where it is and every row keeps its GUID, name and layer id. The top and bottom
    /// layers keep their places.
    case moveLayer(LayerRef, up: Bool)
    /// The stack's symmetry lock (`Stack@IsSymmetric`, `.stackup` `SYMMETRIC` keys). On is refused while the stack is not
    /// symmetric (`PcbLayerStack.asymmetry`); off is always allowed. Any other stack edit that leaves the stack asymmetric
    /// clears the flag in the same write.
    case stackSymmetric(Bool)

    /// drc-final W2: appends a `WaivedViolations` record after the saved ones, in Altium's field order:
    /// `RULEINDEX` (`rule`, a Rules6 position of the state after the edits before it), `PRIM<i>KIND`/`PRIM<i>INDEX` per object,
    /// `CREATEDAT`, `AUTHORID`, `AUTHORTITLE`, `SOURCE`, then `COMMENT` when not empty. `rule` and `objects` must be set.
    case waive(PCBWaivedViolation)
    /// Removes the first saved record of `rule` naming the same objects (either order, the times and authors aside); refused
    /// when none does.
    case unwaive(PCBWaivedViolation)

    /// The copper weights the writer saves (the gram texts seen in samples).
    public static let copperWeights = ["0.5oz", "1oz", "2oz"]
    /// The kinds a dielectric row may take.
    public static let dielectricKinds: [PcbLayerStack.Kind] = [.core, .prepreg, .dielectric]

    /// Whether the edit writes Board6 rather than Rules6 (a waiver edit writes neither).
    public var isStackEdit: Bool {
        switch self {
        case .ruleValue, .ruleClearance, .ruleEnabled, .ruleName, .ruleComment, .ruleScopes, .ruleDuplicate, .ruleDelete, .rulePriority, .ruleImport,
             .waive, .unwaive: false
        default: true
        }
    }
    /// Whether the edit writes `WaivedViolations` (`waive`, `unwaive`).
    public var isWaiverEdit: Bool {
        switch self {
        case .waive, .unwaive: true
        default: false
        }
    }
}

public enum PcbConstraintEditError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The referenced record is gone or no longer has the expected kind and name.
    case staleRule(PcbConstraintEdit.RuleRef)
    /// The stack row or impedance profile is gone or no longer has the expected identity and name.
    case staleLayer(PcbConstraintEdit.LayerRef)
    case staleProfile(PcbConstraintEdit.ProfileRef)
    case invalidValue(key: String, value: String, reason: String)
    case refused(String)

    public var description: String {
        switch self {
        case .staleRule(let rule): "Rule \(rule.index) is no longer the \(rule.kind) rule “\(rule.name)”."
        case .staleLayer(let layer): "Stack layer \(layer.guid) is no longer “\(layer.name)”."
        case .staleProfile(let profile): "Impedance profile \(profile.index) is no longer “\(profile.name)” (\(profile.id))."
        case .invalidValue(let key, let value, let reason): "\(key) cannot be set to “\(value)”: \(reason)."
        case .refused(let reason): reason
        }
    }
}
