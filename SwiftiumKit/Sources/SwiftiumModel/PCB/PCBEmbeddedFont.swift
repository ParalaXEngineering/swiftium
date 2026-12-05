import Foundation

/// One document-local face from EmbeddedFonts6. Identity keeps scene/cache keys independent
/// of names shared by different documents, without hashing megabytes for every glyph.
public final class PCBEmbeddedFont: Hashable, Sendable {
    public let face, family, style: String
    public let bold, italic: Bool
    public let data: Data
    public init(face: String, family: String, style: String, bold: Bool, italic: Bool, data: Data) {
        self.face = face; self.family = family; self.style = style
        self.bold = bold; self.italic = italic; self.data = data
    }
    public func matches(_ name: String) -> Bool {
        [face, family].contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }
    public static func == (lhs: PCBEmbeddedFont, rhs: PCBEmbeddedFont) -> Bool { lhs === rhs }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}
