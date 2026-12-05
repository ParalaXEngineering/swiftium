import Foundation

/// Native RECORD=30 field order and omitted defaults, shared by SchDoc and SchLib creation.
func schematicImageRecord(_ properties: [String: String], keeping explicit: [String: String] = [:]) throws -> Data {
    var p = properties
    let defaults = ["OWNERPARTDISPLAYMODE": "0", "COLOR": "0", "AREACOLOR": "0", "LINEWIDTH": "1", "LINESTYLE": "0",
        "ORIENTATION": "0", "JUSTIFICATION": "0", "FONTID": "1", "ISHIDDEN": "F", "ISSOLID": "F", "TRANSPARENT": "F", "ISMIRRORED": "F",
        "KEEPASPECT": "F", "EMBEDIMAGE": "F", "SHOWBORDER": "F"]
    for (key, value) in p where defaults[key] == value && explicit[key] == nil || key.hasSuffix("_FRAC") && value == "0" { p[key] = nil }
    let order = ["RECORD", "OWNERINDEX", "INDEXINSHEET", "OWNERPARTID", "OWNERPARTDISPLAYMODE", "LOCATION.X", "LOCATION.X_FRAC", "LOCATION.Y", "LOCATION.Y_FRAC",
        "CORNER.X", "CORNER.X_FRAC", "CORNER.Y", "CORNER.Y_FRAC", "COLOR", "AREACOLOR", "LINEWIDTH", "LINESTYLE", "ORIENTATION", "KEEPASPECT", "EMBEDIMAGE", "SHOWBORDER", "FILENAME", "UNIQUEID"]
    var payload = Data([0])
    for key in order + p.keys.filter({ !order.contains($0) }).sorted() {
        if let value = p[key] { payload = try libraryPropertyEdits(payload, [key: value]) }
    }
    return try libraryBlock(payload)
}
