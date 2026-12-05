import Foundation

/// The app asset for the well-known suppliers: a stylised, symbol-sized drawing of the supplier's site icon in its colours
/// (owner 2026-11-13, replacing the D/M/F/L letters); the name always stays as text beside it.
public enum SupplierIcon {
    /// Case-insensitive, ignoring spaces and hyphens; nil for any other supplier (the caller shows the generic `sw.supplier` asset).
    public static func asset(for supplier: String) -> String? {
        switch supplier.lowercased().filter({ $0 != " " && $0 != "-" }) {
        case "digikey": "sw.supplier.digikey"
        case "mouser": "sw.supplier.mouser"
        case "lcsc": "sw.supplier.lcsc"
        // Chip1Stop's site now redirects to Arrow; Allied Electronics' to RS.
        case "arrow", "arrowelectronics", "chip1stop": "sw.supplier.arrow"
        case "tti", "ttiinc": "sw.supplier.tti"
        case "avnet", "avnetabacus": "sw.supplier.avnet"
        case "rs", "rscomponents", "rsonline", "rsamericas", "allied", "alliedelec", "alliedelectronics": "sw.supplier.rs"
        case "newark", "newarkelement14", "farnell", "element14", "farnellelement14": "sw.supplier.newark"
        case "future", "futureelectronics": "sw.supplier.future"
        case "tme", "transfermultisort": "sw.supplier.tme"
        case "rutronik": "sw.supplier.rutronik"
        case "rochester", "rochesterelectronics", "rocelec": "sw.supplier.rochester"
        case "conrad", "conradelectronic": "sw.supplier.conrad"
        case "sager", "sagerelectronics": "sw.supplier.sager"
        case "heilind", "heilindelectronics": "sw.supplier.heilind"
        // TI sells direct at ti.com; also a manufacturer name.
        case "ti", "ti.com", "texasinstruments", "texasinstrumentsinc", "texasinstrumentsinc.": "sw.supplier.ti"
        default: nil
        }
    }
    /// The supplier's search for a part number (owner 2026-11-15: a Suppliers cell entry opens it); nil for a supplier without a known search.
    /// ponytail: DigiKey and Mouser only; add a case per supplier when asked.
    public static func productURL(supplier: String, part: String) -> URL? {
        let part = part.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !part.isEmpty, let query = part.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&+=#?/"))) else { return nil }
        switch asset(for: supplier) {
        case "sw.supplier.digikey": return URL(string: "https://www.digikey.com/en/products/result?keywords=" + query)
        case "sw.supplier.mouser": return URL(string: "https://www.mouser.com/c/?q=" + query)
        default: return nil
        }
    }
}
