import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// Facts of a Properties preview well (`PropertyScenePreview`).
public enum PropertyPreview {
    /// What the objects draw (text at the preview's advance), nil when they draw nothing.
    public static func bounds(_ objects: [PCBSceneObject]) -> SceneBounds? {
        var bounds = SceneBounds.empty
        for object in objects { for point in object.geometry.boundsCorners(textAdvance: 0.62) { bounds.include(point) } }
        return bounds.isEmpty ? nil : bounds
    }
}

/// A dimension sketch's facts (`PropertyDimensionDiagram`): the form's names and formatting; never source geometry.
public struct PropertyDimensionGuide {
    public var kind: String
    public var values: [String: String]
    public var angle = 0.0
    public var start = 15.0
    public var end = 140.0
    public var justification = 0
    public var shape: UInt8 = 2
    public var hole = false
    public var rounded = false
    public init(_ object: LibraryObject, _ context: LibraryPropertyContext) {
        kind = LibraryProperties.kind(object)
        values = Dictionary(uniqueKeysWithValues: LibraryProperties.fields(object, context).map { ($0.key, $0.value) })
        switch object.primitive {
        case let .pad(p):
            if p.stackMode != 0 {
                values["Size X"] = PropertyFormat.length(p.top.sizeX, context.unit, locale: context.locale)
                values["Size Y"] = PropertyFormat.length(p.top.sizeY, context.unit, locale: context.locale)
            }
            shape = object.topPadShape?.shape ?? p.top.shape
            hole = p.holeSize > 0; rounded = shape == 9
        case let .via(v): hole = v.holeSize > 0
        case let .arc(a): start = a.startAngle; end = a.endAngle
        case let .text(t): angle = t.rotation
        case let .node(n):
            angle = Double(n.orientation) * 90; justification = min(max(n.justification, 0), 8)
            if case let .arc(_, _, start, end) = n.content { self.start = start; self.end = end }
            rounded = n.record == .roundRectangle
        default: break
        }
    }
}
