import Foundation

/// New graphics use native record order (10 §§5.3–5.12), with zero coordinates and false flags omitted.
func schematicGraphicsRecord(_ properties: [String: String], keeping explicit: [String: String] = [:]) throws -> Data {
    var p = properties
    let kind = Int(p["RECORD"] ?? "") ?? 0
    let defaults = ["OWNERPARTDISPLAYMODE": "0", "COLOR": "0", "AREACOLOR": "0", "LINESTYLE": "0", "LINESTYLEEXT": "0",
                    "ORIENTATION": "0", "JUSTIFICATION": "0", "FONTID": "1", "ISHIDDEN": "F", "ISSOLID": "F", "TRANSPARENT": "F", "ISMIRRORED": "F", "EXTRALOCATIONCOUNT": "0"]
    for (key, value) in p where explicit[key] == nil && (defaults[key] == value || key.hasSuffix("_FRAC") && value == "0") { p[key] = nil }
    let prefix = ["RECORD", "OWNERINDEX", "OWNERINDEXADDITIONALLIST", "ISNOTACCESIBLE", "INDEXINSHEET", "OWNERPARTID", "OWNERPARTDISPLAYMODE"]
    func coordinates(_ keys: [String]) -> [String] { keys.flatMap { [$0, $0 + "_FRAC"] } }
    let location = coordinates(["LOCATION.X", "LOCATION.Y"])
    let appearance = ["LINEWIDTH", "LINESTYLE", "COLOR", "AREACOLOR", "ISSOLID", "TRANSPARENT"]
    let geometry: [String]
    switch kind {
    case 5...7:
        for key in location where p[key] == "0" { p[key] = nil }
        let count = (Int(p["LOCATIONCOUNT"] ?? "") ?? 0) + (Int(p["EXTRALOCATIONCOUNT"] ?? "") ?? 0)
        geometry = ["LINEWIDTH", "LINESTYLE", "STARTLINESHAPE", "ENDLINESHAPE", "LINESHAPESIZE", "COLOR", "AREACOLOR", "ISSOLID", "TRANSPARENT", "LOCATIONCOUNT", "EXTRALOCATIONCOUNT"] + (1...max(1, count)).flatMap { coordinates($0 <= 50 ? ["X\($0)", "Y\($0)"] : ["EX\($0)", "EY\($0)"]) }
            + ["LINESTYLEEXT"]
    case 8: geometry = location + coordinates(["RADIUS", "SECONDARYRADIUS"]) + appearance
    case 9, 11, 12: geometry = location + coordinates(["RADIUS", "SECONDARYRADIUS"]) + ["LINEWIDTH", "LINESTYLE", "STARTANGLE", "ENDANGLE", "COLOR", "AREACOLOR", "ISSOLID", "TRANSPARENT"]
    default: geometry = location + coordinates(["CORNER.X", "CORNER.Y", "CORNERXRADIUS", "CORNERYRADIUS"]) + appearance + ["LINESTYLEEXT"]
    }
    let order = prefix + geometry + ["UNIQUEID"]
    var payload = Data([0])
    for key in order + p.keys.filter({ !order.contains($0) }).sorted() {
        if let value = p[key] { payload = try libraryPropertyEdits(payload, [key: value]) }
    }
    return try libraryBlock(payload)
}
