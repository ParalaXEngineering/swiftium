/// What the Mac catalog grid (`CatalogGrid`, plan B) reloads after a model change: other rows, other columns or other cell content
/// (a new display table) reload everything once; a link-check result over the same rows reloads only the link-dependent columns of
/// the visible rows; anything else (a keystroke that leaves the rows as they were, a selection) reloads nothing.
public enum CatalogGridReload: Equatable, Sendable {
    case none, links, all
    public init<ID: Equatable>(old: [ID], new: [ID], content: Bool, links: Bool) {
        self = old != new || content ? .all : links ? .links : .none
    }
}
