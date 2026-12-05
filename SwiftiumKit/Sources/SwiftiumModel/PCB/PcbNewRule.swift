import Foundation

/// A new rule of a kind from Altium's default record (Constraint Manager Add, B1794): the kinds a user creates from blank,
/// each with the `NETSCOPE`, `SCOPE1EXPRESSION` and kind keys Altium 26.1.1 saves for its default rule. Sources: the 35 stock
/// rules of a re-saved board (FanoutControl as `Fanout_Default`),
/// Creepage as Altium re-saves it (`CHECKDISTANCE=10mil`, no option key: Ignore Internal Layers on, Apply To Polygon
/// Pour off), and Default columns for Clearance, Width, HoleSize (Altium's new-rule values, not the board generator's), Length, MatchedLengths, MinimumAnnularRing, AcuteAngle and ViasUnderSMD.
/// Not SilkToBoardRegionClearance: Altium 26.1.1 has no such rule (DF-1718).
public enum PcbNewRule {
    public static let defaults: [String: (netScope: String, scope1: String, keys: String)] = [
        "Clearance": ("DifferentNets", "All", "GAP=10mil|GENERICCLEARANCE=10mil|IGNOREPADTOPADCLEARANCEINFOOTPRINT=FALSE|OBJECTCLEARANCES="),
        "ShortCircuit": ("AnyNet", "All", "ALLOWED=FALSE"),
        "UnRoutedNet": ("AnyNet", "All", ""),
        "UnpouredPolygon": ("AnyNet", "All", ""),
        "Creepage": ("AnyNet", "All", "CHECKDISTANCE=10mil"),
        "Width": ("AnyNet", "All", "MAXLIMIT=10mil|MINLIMIT=10mil|PREFEREDWIDTH=10mil"),
        "RoutingTopology": ("AnyNet", "All", "TOPOLOGY=Shortest"),
        "RoutingPriority": ("AnyNet", "All", "ROUTINGPRIORITY=0"),
        "RoutingLayers": ("AnyNet", "All", (["TOP LAYER"] + (1...30).map { "MID LAYER \($0)" } + ["BOTTOM LAYER"]).map { "\($0)_V5=TRUE" }.joined(separator: "|")),
        "RoutingCorners": ("AnyNet", "All", "CORNERSTYLE=45-Degree|MINSETBACK=100mil|MAXSETBACK=100mil"),
        "RoutingVias": ("AnyNet", "All", "HOLEWIDTH=28mil|WIDTH=50mil|VIASTYLE=Through Hole|MINHOLEWIDTH=28mil|MINWIDTH=50mil|MAXHOLEWIDTH=28mil|MAXWIDTH=50mil"),
        "FanoutControl": ("AnyNet", "All", "BGADIR=Out|BGAVIAMODE=Centered|FANOUTSTYLE=Auto|FANOUTDIRECTION=Alternating|VIAGRID=1mil"),
        "DiffPairsRouting": ("AnyNet", "All", "MAXLIMIT=10mil|MINLIMIT=10mil|MOSTFREQGAP=10mil|"
            + (["TOPLAYER"] + (1...30).map { "MIDLAYER\($0)" } + ["BOTTOMLAYER"]).map { l in ["MIN", "MAX", "PREF"].map { "\(l)_\($0)WIDTH=15mil" }.joined(separator: "|") }.joined(separator: "|")
            + "|MAXUNCOUPLEDLENGTH=500mil"),
        "SolderMaskExpansion": ("AnyNet", "All", "EXPANSION=4mil|ISTENTINGTOP=FALSE"),
        "PasteMaskExpansion": ("AnyNet", "All", "EXPANSION=0mil"),
        "PlaneConnect": ("AnyNet", "All", "PLANECONNECTSTYLE=Relief|RELIEFEXPANSION=20mil|RELIEFENTRIES=4|RELIEFCONDUCTORWIDTH=10mil|RELIEFAIRGAP=10mil"),
        "PlaneClearance": ("AnyNet", "All", "CLEARANCE=20mil"),
        "PolygonConnect": ("AnyNet", "All", "CONNECTSTYLE=Relief|RELIEFCONDUCTORWIDTH=10mil|RELIEFENTRIES=4|POLYGONRELIEFANGLE=90 Angle|AIRGAPWIDTH=10mil"),
        "AssemblyTestpoint": ("AnyNet", "All", "TESTPOINTUNDERCOMPONENT=TRUE|MINSIZE=40mil|MAXSIZE=100mil|PREFEREDSIZE=60mil|MINHOLESIZE=0mil|MAXHOLESIZE=40mil"
            + "|PREFEREDHOLESIZE=32mil|TESTPOINTGRID=1mil|USEGRID=TRUE|GRIDTOLERANCE=0.01mil|ALLOWSIDETOP=TRUE|ALLOWSIDEBOTTOM=TRUE"),
        "AssemblyTestPointUsage": ("AnyNet", "All", ""),
        "FabricationTestpoint": ("AnyNet", "All", "SIDE=3|TESTPOINTUNDERCOMPONENT=TRUE|MINSIZE=40mil|MAXSIZE=100mil|PREFEREDSIZE=60mil|MINHOLESIZE=0mil|MAXHOLESIZE=40mil"
            + "|PREFEREDHOLESIZE=32mil|TESTPOINTGRID=1mil|ALLOWSIDETOP=TRUE|ALLOWSIDEBOTTOM=TRUE|USEGRID=TRUE|GRIDTOLERANCE=0.01mil"),
        "FabricationTestPointUsage": ("AnyNet", "All", "VALID=0|ALLOWMULTIPLE=FALSE"),
        "HoleSize": ("AnyNet", "All", "ABSOLUTEVALUES=TRUE|MAXLIMIT=100mil|MINLIMIT=1mil|MAXPERCENT=80.000|MINPERCENT=20.000"),
        "HoleToHoleClearance": ("AnyNet", "All", "GAP=10mil|ALLOWSTACKEDMICROVIAS=TRUE"),
        "MinimumSolderMaskSliver": ("AnyNet", "All", "MINSOLDERMASKWIDTH=10mil"),
        "SilkToSolderMaskClearance": ("AnyNet", "IsPad", "MINSILKSCREENTOMASKGAP=10mil|CLEARANCETOEXPOSEDCOPPER=TRUE"),
        "SilkToSilkClearance": ("AnyNet", "All", "SILKTOSILKCLEARANCE=10mil"),
        "NetAntennae": ("AnyNet", "All", "NETANTENNAETOLERANCE=0mil"),
        "LayerPairs": ("AnyNet", "All", "ENFORCE=TRUE"),
        "BoardOutlineClearance": ("AnyNet", "All", "GAP=10mil|GENERICCLEARANCE=10mil|IGNOREPADTOPADCLEARANCEINFOOTPRINT=FALSE|OBJECTCLEARANCES="),
        "MinimumAnnularRing": ("AnyNet", "All", "MINIMUMRING=10mil"),
        "AcuteAngle": ("AnyNet", "All", "MINIMUM= 9.00000000000000E+0001|CHECKTRACKSONLY=FALSE"),
        "Height": ("AnyNet", "All", "MINHEIGHT=0mil|MAXHEIGHT=1000mil|PREFHEIGHT=500mil"),
        "ComponentClearance": ("AnyNet", "All", "GAP=10mil|COLLISIONCHECKMODE=3|VERTICALGAP=10mil|SHOWDISTANCES=FALSE"),
        "Length": ("AnyNet", "All", "MAXLIMIT=100000mil|MINLIMIT=0mil"),
        "MatchedLengths": ("DifferentNets", "All", "TOLERANCE=1000mil|CHECKNETSINDIFFPAIR=FALSE|CHECKDIFFPAIRVSDIFFPAIR=TRUE|CHECKXSIGNALS=TRUE|CHECKOTHERS=TRUE"),
        "ViasUnderSMD": ("AnyNet", "All", "ALLOWED=FALSE"),
    ]

    /// Altium's name for a new rule: the kind, else `<kind>_1`, `<kind>_2`... (the first free, ignoring case).
    public static func name(_ kind: String, taken: [String]) -> String {
        let used = Set(taken.map { $0.lowercased() })
        guard used.contains(kind.lowercased()) else { return kind }
        return (1...).lazy.map { "\(kind)_\($0)" }.first { !used.contains($0.lowercased()) }!
    }

    /// The `.RUL`-form record text (`|KEY=VALUE…`, as `PcbConstraintEdit.ruleImport` takes it) of a new enabled rule of `kind`
    /// named `name`, common keys in Altium's order; nil for a kind not in `defaults`. Its `UNIQUEID` is a placeholder the
    /// import replaces with a fresh one.
    public static func record(_ kind: String, name: String) -> Data? {
        guard let d = defaults[kind] else { return nil }
        return Data(("|SELECTION=FALSE|LAYER=UNKNOWN|LOCKED=FALSE|POLYGONOUTLINE=FALSE|USERROUTED=TRUE|KEEPOUT=FALSE|UNIONINDEX=0"
            + "|RULEKIND=\(kind)|NETSCOPE=\(d.netScope)|LAYERKIND=SameLayer|SCOPE1EXPRESSION=\(d.scope1)|SCOPE2EXPRESSION=All|NAME=\(name)"
            + "|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=NEW|DEFINEDBYLOGICALDOCUMENT=FALSE" + (d.keys.isEmpty ? "" : "|" + d.keys)).utf8)
    }
}
