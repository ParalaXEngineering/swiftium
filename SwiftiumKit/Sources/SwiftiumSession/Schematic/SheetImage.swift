import Foundation
import SwiftiumModel
import SwiftiumDerived

/// The same template and two-corner placement for SchDoc, SchLib and both scripts.
extension SheetImage {
    /// `uniqueName` gives a linked image a fresh file name (`stem-8hex.ext`) so no other sheet can share the file the save publishes
    /// beside the sheet (the session deletes it again once unused); embedded images and existing linked files keep their names.
    /// Whether `url` has the unique name `template(uniqueName:)` gives (`stem-8hex.ext`): the only linked files a session deletes.
    static func hasUniqueName(_ url: URL) -> Bool {
        let stem = url.deletingPathExtension().lastPathComponent
        return stem.count > 9 && stem.dropFirst(stem.count - 9).first == "-" && stem.suffix(8).allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }
    public func template(embedded: Bool = true, keepAspect: Bool = true, uniqueName: Bool = false) -> SchematicNode {
        var node = SchematicNode.altiumDefault(.image)
        var filename = filename
        if uniqueName && !embedded {
            let name = filename as NSString, tag = UUID().uuidString.prefix(8).lowercased()
            filename = name.pathExtension.isEmpty ? "\(filename)-\(tag)" : "\(name.deletingPathExtension)-\(tag).\(name.pathExtension)"
        }
        node.properties = ["FILENAME": filename, "EMBEDIMAGE": embedded ? "T" : "F", "KEEPASPECT": keepAspect ? "T" : "F"]
        return node
    }
    public func placed(_ template: SchematicNode? = nil, through points: [SchematicPoint]) throws(CommandError) -> SchematicNode {
        guard points.count >= 2, points.allSatisfy({ abs(Double($0.x)) < 1e15 && abs(Double($0.y)) < 1e15 }) else { throw .invalidArgument("Image needs two finite corners") }
        var node = template ?? self.template()
        guard node.record == .image else { throw .invalidArgument("Not an image template") }
        let a = points[0], b = points[1]
        var w = abs(Double(b.x) - Double(a.x)), h = abs(Double(b.y) - Double(a.y))
        guard w > 0, h > 0 else { throw .invalidArgument("Image width and height must be positive") }
        if ["T", "TRUE"].contains(node.properties["KEEPASPECT"]?.uppercased() ?? "") {
            let scale = min(w / Double(data.width), h / Double(data.height))
            w = Double(data.width) * scale; h = Double(data.height) * scale
        }
        node.location = .init(x: min(a.x, b.x), y: min(a.y, b.y))
        node.content = .image(corner: .init(x: node.location.x + Int64(w.rounded()), y: node.location.y + Int64(h.rounded())))
        return node
    }
    public func fragment(_ node: SchematicNode) -> Schematic {
        var fragment = Schematic(); fragment.drawingOrder = [fragment.nodes.append(node)]
        fragment.imageAssets[node.properties["FILENAME"] ?? filename] = bytes(for: node)
        return fragment
    }
}
