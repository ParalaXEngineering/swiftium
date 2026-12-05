// eco-place E3 (eco-sync-plan "Placement from a PcbLib"): the rows of a placed component, owned by it.
import SwiftiumModel

extension BoardDelta {
    /// `row` with `header.component` = `owner` (a schematic node is returned as it is).
    static func owned(_ row: LibraryPrimitive, by owner: ComponentID) -> LibraryPrimitive {
        switch row {
        case var .track(r): r.header.component = owner; return .track(r)
        case var .arc(r): r.header.component = owner; return .arc(r)
        case var .pad(r): r.header.component = owner; return .pad(r)
        case var .via(r): r.header.component = owner; return .via(r)
        case var .fill(r): r.header.component = owner; return .fill(r)
        case var .text(r): r.header.component = owner; return .text(r)
        case var .region(header, kind, outline, holes): header.component = owner; return .region(header: header, kind: kind, outline: outline, holes: holes)
        case .node: return row
        }
    }
}
