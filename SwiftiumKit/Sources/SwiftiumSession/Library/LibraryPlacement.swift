import Foundation
import SwiftiumModel
import SwiftiumDerived

/// Pure library placement values shared by the app and command-line scripts.
public enum LibraryPlacement {
    public static let topLayer = PcbLayer(0x0100_0001)
    public static let followView = Int.min
    /// Retains whole cubic segments: four points, then three per extra segment.
    public static func wholeSegments(_ points: [SchematicPoint]) -> [SchematicPoint] {
        guard !points.isEmpty else { return [] }
        return Array(points.prefix(1 + (points.count - 1) / 3 * 3))
    }
    public static func nextDesignator(in item: EditableLibraryItem?, remembered: String? = nil) -> String {
        if let remembered { return remembered }
        let values: [String]
        if let sheet = item?.schematic { values = sheet.all(SchematicPin.init).map(\.designator) }
        else { values = item?.board.map { board in board.pads.ids.compactMap { board.pads[$0]?.designator } } ?? [] }
        return PlacementSequence.first(after: values)
    }
    public static func rememberedTemplate(_ value: LibraryPrimitive, part: Int, displayMode: Int) -> LibraryPrimitive {
        guard case var .node(node) = value else { return value }
        if node.part == part { node.part = followView }
        if node.displayMode == displayMode { node.displayMode = followView }
        return .node(node)
    }
    public static func transformedTemplate(_ value: LibraryPrimitive, quarterTurns: Int = 0, flip: Bool = false) -> LibraryPrimitive {
        let quarterTurns = (quarterTurns % 4 + 4) % 4
        func angle(_ a: Double) -> Double { let r = (a+Double(quarterTurns)*90).truncatingRemainder(dividingBy:360); return r < 0 ? r+360 : r+0 }
        switch value {
        case var .pad(pad): pad.rotation = angle(flip ? -pad.rotation : pad.rotation); return .pad(pad)
        case var .text(text): if flip { text.mirrored.toggle() }; text.rotation = angle(flip ? -text.rotation : text.rotation); return .text(text)
        case var .node(node):
            if case let .pin(length,conglomerate,name,designator) = node.content {
                var o = conglomerate & 3; if flip,o % 2 == 0 { o = 2-o }
                node.content = .pin(length:length,conglomerate:(conglomerate & ~3) | (o+quarterTurns) % 4,name:name,designator:designator)
            } else {
                // Symbol text stays readable (`SchematicScene`): X mirrors its justification along the text's line when it is
                // horizontal, across it when vertical; Y also turns it half (the justification turned back: the other axis).
                if flip,(0...8).contains(node.justification) { let (row,column) = (node.justification/3,node.justification%3); node.justification = node.orientation % 2 == 0 ? row*3+2-column : (2-row)*3+column }
                node.orientation = (node.orientation+quarterTurns) % 4
            }
            return .node(node)
        default: return value
        }
    }
    /// A footprint object's layer as placing sets it (a pad with a hole stays on Multi-Layer).
    public static func layer(of value: LibraryPrimitive) -> PcbLayer? {
        switch value {
        case let .pad(pad): pad.holeSize == 0 ? pad.header.layer : nil
        case let .track(row): row.header.layer
        case let .arc(row): row.header.layer
        case let .fill(row): row.header.layer
        case let .text(row): row.header.layer
        case let .region(header,_,_,_): header.layer
        default: nil
        }
    }
    public static func designator(of value: LibraryPrimitive) -> String? {
        switch value {
        case let .pad(pad): pad.designator
        case let .node(node): if case let .pin(_,_,_,designator) = node.content { designator } else { nil }
        default: nil
        }
    }
    public static func defaultPrimitive(_ tool: PlacementTool, schematic: Bool) -> LibraryPrimitive {
        let header = PrimitiveHeader(layer:Self.topLayer),width: Int64 = 60_000
        if schematic {
            let record: SchematicRecord = switch tool {
            case .image: .image
            case .pin: .pin
            case .line: .polyline
            case .polygon: .polygon
            case .bezier: .bezier
            case .rectangle: .rectangle
            case .roundRectangle: .roundRectangle
            case .textFrame: .textFrame
            case .arc: .arc
            case .pie: .pie
            case .ellipticalArc: .ellipticalArc
            case .ellipse: .ellipse
            case .parameter: .parameter
            default: .label
            }
            var node = SchematicNode.altiumDefault(record)
            node.part = followView; node.displayMode = followView
            return .node(node)
        }
        switch tool {
        case .pad:
            let shape = PadShape(shape:2,sizeX:600_000,sizeY:1_100_000)
            return .pad(.init(header:header,designator:"1",x:0,y:0,top:shape,middle:shape,bottom:shape,holeSize:0,rotation:0,plated:true,stackMode:0))
        case .track: return .track(.init(header:header,startX:0,startY:0,endX:0,endY:0,width:width))
        case .arc,.arcEdge,.circle: return .arc(.init(header:header,centerX:0,centerY:0,radius:1,startAngle:0,endAngle:90,width:width))
        case .fill: return .fill(.init(header:header,x1:0,y1:0,x2:0,y2:0,rotation:0))
        case .region: return .region(header:header,kind:0,outline:[],holes:[])
        case .via: return .via(.altiumDefault())
        default: return .text(.init(header:header,x:0,y:0,height:500_000,strokeWidth:width,rotation:0,mirrored:false,kind:1,font:"Arial",text:"Text"))
        }
    }
    public static func primitives(_ tool: PlacementTool, points: [SchematicPoint], schematic: Bool, template: LibraryPrimitive? = nil, typed: LibraryPrimitive? = nil, part: Int = 1, displayMode: Int = 0, layer currentLayer: PcbLayer? = nil, designator: String = "1", image: SheetImage? = nil) throws -> [LibraryPrimitive] {
        guard let a = points.first else { return [] }
        let value = typed ?? template ?? defaultPrimitive(tool, schematic: schematic)
        switch (value, defaultPrimitive(tool, schematic: schematic)) {
        case let (.node(node), .node(expected)):
            guard node.record == expected.record else { throw CommandError.invalidArgument("Placement template does not match tool") }
        case (.pad, .pad), (.via, .via), (.track, .track), (.arc, .arc), (.fill, .fill), (.region, .region), (.text, .text): break
        default: throw CommandError.invalidArgument("Placement template does not match tool")
        }
        let b = points.count > 1 ? points[1] : a
        // New footprint objects go on the current layer; a pad (no hole: surface mount) on it when it is a signal layer, else Top.
        let layer = typed.flatMap(Self.layer) ?? currentLayer ?? Self.topLayer
        func next() -> String { typed.flatMap(Self.designator) ?? designator }
        func angle(_ p: SchematicPoint,from c: (x: Double,y: Double)? = nil) -> Double {
            let c = c ?? (Double(a.x),Double(a.y)),degrees = (atan2(Double(p.y)-c.y,Double(p.x)-c.x)*180 / .pi*1000).rounded()/1000
            return degrees < 0 ? degrees+360 : degrees+0
        }
        func length(_ value: Double) throws -> Int64 {
            guard value.rounded() < 1e15 else { throw CommandError.invalidArgument("Drawing extent overflow") }
            return max(1,Int64(value.rounded()))
        }
        func arc() throws -> (radius: Int64,start: Double,end: Double) {
            let start = angle(b)
            return (try length(hypot(Double(b.x)-Double(a.x),Double(b.y)-Double(a.y))),start,points.count > 2 ? angle(points[2]) : start+360)
        }
        func segments(_ track: Track) -> [LibraryPrimitive] {
            zip(points,points.dropFirst()).filter { $0 != $1 }.map { p,q in var t = track; (t.startX,t.startY,t.endX,t.endY) = (p.x,p.y,q.x,q.y); return .track(t) }
        }
        switch value {
        case var .node(node):
            if node.part == Self.followView { node.part = part }; if node.displayMode == Self.followView { node.displayMode = displayMode }
            if tool == .image {
                guard let image else { throw CommandError.invalidArgument("Choose an image file first") }
                node = try image.placed(node, through: points)
            } else { try node.place(through:points) }
            if case let .pin(length,conglomerate,name,_) = node.content { node.content = .pin(length:length,conglomerate:conglomerate,name:name,designator:next()) }
            return [.node(node)]
        case var .pad(pad):
            // Without a hole: the current (or typed) signal layer or Multi-Layer (editor-ux I5), else Top.
            if pad.holeSize == 0 { pad.header.layer = layer.rawValue >> 16 == 0x0100 || layer == PcbLayer(0x0103_000F) ? layer : Self.topLayer }
            pad.x = a.x; pad.y = a.y; pad.designator = next(); return [.pad(pad)]
        case var .via(via): via.x = a.x; via.y = a.y; return [.via(via)]
        case var .track(track): track.header.layer = layer; return segments(track)
        case var .arc(row):
            row.header.layer = layer
            switch tool {
            case .arcEdge:
                // The centre on the left of start to end at half the chord, so the arc turns 90 degrees counterclockwise.
                let (dx,dy) = (Double(b.x)-Double(a.x),Double(b.y)-Double(a.y)),c = ((Double(a.x)+Double(b.x)-dy)/2,(Double(a.y)+Double(b.y)+dx)/2)
                guard abs(c.0) < 9e18,abs(c.1) < 9e18 else { throw CommandError.invalidArgument("Drawing extent overflow") }
                let start = angle(a,from:c)
                row.centerX = Int64(c.0.rounded()); row.centerY = Int64(c.1.rounded()); row.radius = try length(hypot(dx,dy)/2.squareRoot())
                row.startAngle = start; row.endAngle = (start+90).truncatingRemainder(dividingBy:360)
            case .circle:
                row.centerX = a.x; row.centerY = a.y; row.radius = try length(hypot(Double(b.x)-Double(a.x),Double(b.y)-Double(a.y))); row.startAngle = 0; row.endAngle = 360
            default:
                let (r,start,end) = try arc()
                row.centerX = a.x; row.centerY = a.y; row.radius = r; row.startAngle = start; row.endAngle = end
            }
            return [.arc(row)]
        case var .fill(fill): fill.header.layer = layer; (fill.x1,fill.y1,fill.x2,fill.y2) = (a.x,a.y,b.x,b.y); return [.fill(fill)]
        case .region(var header,let kind,_,_):
            header.layer = layer
            return points.count >= 3 ? [.region(header:header,kind:kind,outline:points,holes:[])] : segments(.init(header:header,startX:0,startY:0,endX:0,endY:0,width:60_000))
        case var .text(text): text.header.layer = layer; text.x = a.x; text.y = a.y; return [.text(text)]
        }
    }
}
