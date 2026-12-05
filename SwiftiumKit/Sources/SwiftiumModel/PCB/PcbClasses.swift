/// Saved Classes6 and DifferentialPairs6 values. Inspection only; no inferred membership.
public struct PcbClasses: Sendable, Codable, Equatable {
    public struct Class: Sendable, Codable, Equatable {
        public var name: String
        public var members: [String]
        public var uniqueID: String?
        public var builtIn: Bool

        public init(name: String, members: [String], uniqueID: String? = nil, builtIn: Bool = false) {
            self.name = name; self.members = members; self.uniqueID = uniqueID; self.builtIn = builtIn
        }
    }

    public struct Pair: Sendable, Codable, Equatable {
        public var name: String
        public var positiveNet: String
        public var negativeNet: String
        public var uniqueID: String?

        public init(name: String, positiveNet: String, negativeNet: String, uniqueID: String? = nil) {
            self.name = name; self.positiveNet = positiveNet; self.negativeNet = negativeNet; self.uniqueID = uniqueID
        }
    }

    public var netClasses: [Class] = []
    public var differentialPairClasses: [Class] = []
    public var componentClasses: [Class] = []
    public var differentialPairs: [Pair] = []

    /// An xSignal (Board6 `PINPAIRNAME<i>` and `PINPAIRPINS<i>`, `PINPAIRCOUNT` of them; DM3370 saves 36, `PinPairsSection`
    /// stays empty): its `designator-pad` pins in path order, the start pin, the pins of each series part it passes, the end pin.
    public struct XSignal: Sendable, Codable, Equatable {
        public var name: String
        public var pins: [String]
        public init(name: String, pins: [String]) { self.name = name; self.pins = pins }
    }
    public var xSignals: [XSignal] = []
    /// SignalClasses records (KIND 10): members are xSignal names.
    public var xSignalClasses: [Class] = []
    public var issues: [String] = []
    /// Typed completeness (the evaluator reads these, not `issues`): a skipped or damaged class record, or a stream problem,
    /// clears `classesComplete`; the same for pair records and `pairsComplete`. Uninterpreted KIND records change neither.
    public var classesIncomplete = false
    public var pairsIncomplete = false

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case netClasses, differentialPairClasses, componentClasses, differentialPairs, xSignals, xSignalClasses, issues, classesIncomplete, pairsIncomplete
    }
    /// Data encoded before the flags existed derives them from the issue texts, as the evaluator then read them.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        netClasses = try c.decodeIfPresent([Class].self, forKey: .netClasses) ?? []
        differentialPairClasses = try c.decodeIfPresent([Class].self, forKey: .differentialPairClasses) ?? []
        componentClasses = try c.decodeIfPresent([Class].self, forKey: .componentClasses) ?? []
        differentialPairs = try c.decodeIfPresent([Pair].self, forKey: .differentialPairs) ?? []
        xSignals = try c.decodeIfPresent([XSignal].self, forKey: .xSignals) ?? []
        xSignalClasses = try c.decodeIfPresent([Class].self, forKey: .xSignalClasses) ?? []
        issues = try c.decodeIfPresent([String].self, forKey: .issues) ?? []
        let relevant = issues.filter { !$0.hasPrefix("Uninterpreted Classes6 KIND records") }
        classesIncomplete = try c.decodeIfPresent(Bool.self, forKey: .classesIncomplete) ?? relevant.contains { !$0.hasPrefix("Differential pair record") }
        pairsIncomplete = try c.decodeIfPresent(Bool.self, forKey: .pairsIncomplete) ?? relevant.contains { !$0.hasPrefix("Class record") }
    }

    /// The UNIQUEID of a class added by an edit (ECO E2): 8 letters from the FNV-1a hash of its kind (a Classes6 `KIND`: "0" net,
    /// "1" component, "6" pair) and name, rehashed past any id of `existing`, so a commit check, the save and its reopen agree.
    /// ponytail: Altium's own are random; Altium accepts this form.
    public static func uniqueID(forNewClass name: String, kind: String, avoiding existing: Set<String> = []) -> String {
        var salt = 0
        while true {
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            for byte in "\(kind):\(salt):\(name)".utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
            let id = String((0..<8).map { Character(UnicodeScalar(UInt8(65 + (hash >> (8 * UInt64($0))) % 26))) })
            if !existing.contains(id) { return id }
            salt += 1
        }
    }

    /// Compatibility view: user net classes only; the last record with a name wins.
    public var userNetClasses: [String: [String]] {
        netClasses.reduce(into: [:]) { result, row in
            if !row.builtIn { result[row.name] = row.members }
        }
    }
}
