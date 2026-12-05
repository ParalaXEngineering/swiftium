import Foundation

public struct FootprintProperties: Sendable, Codable, Equatable {
    public var name, description: String
    public var height: Int64
    public init(name: String, description: String = "", height: Int64 = 0) {
        self.name = name; self.description = description; self.height = height
    }
}
public struct FootprintBodyPlacement: Sendable, Codable, Equatable {
    public var x, y, standoff: Int64
    public var rotation, rotationX, rotationY, rotationZ: Double
    public init(x: Int64 = 0, y: Int64 = 0, standoff: Int64 = 0, rotation: Double = 0,
                rotationX: Double = 0, rotationY: Double = 0, rotationZ: Double = 0) {
        self.x = x; self.y = y; self.standoff = standoff; self.rotation = rotation
        self.rotationX = rotationX; self.rotationY = rotationY; self.rotationZ = rotationZ
    }
    public func validate() throws(CommandError) {
        guard [x,y,standoff].allSatisfy({ Int64(Int32.min)...Int64(Int32.max) ~= $0 }),
              [rotation,rotationX,rotationY,rotationZ].allSatisfy({ $0.isFinite && abs($0) <= 360_000 }) else {
            throw .invalidArgument("Invalid STEP body position or rotation")
        }
    }
}
/// Imported payloads stay lazy in the archive; newly linked models own their STEP bytes through undo and save.
public struct FootprintSTEPBody: Sendable, Codable, Equatable {
    public var modelID, name: String
    public var placement: FootprintBodyPlacement
    public var step: Data?
    /// The model's footprint rectangle [minX, minY, maxX, maxY] in body-local ticks (measured from its mesh by the STEP target);
    /// nil keeps the 100 mil square.
    public var outlineRect: [Int64]?
    public init(modelID: String, name: String, placement: FootprintBodyPlacement = .init(), step: Data? = nil, outlineRect: [Int64]? = nil) {
        self.modelID = modelID; self.name = name; self.placement = placement; self.step = step; self.outlineRect = outlineRect
    }
}
extension FootprintBodyPlacement {
    /// The outline contour `index` of `board` carried from this placement to `new`: undo the old Z turn about the body origin, apply the new one, then move.
    func moved(_ index: UInt32, in board: Board, to new: FootprintBodyPlacement) throws(CommandError) -> [ContourPoint] {
        let range = Int64(Int32.min)...Int64(Int32.max)
        let a = (rotation + rotationZ) * .pi / 180, b = (new.rotation + new.rotationZ) * .pi / 180
        let c = cos(b - a), s = sin(b - a)
        let points = board.contours[index].map { point -> (Int64,Int64) in
            let dx = point.x.doubleValue - Double(x), dy = point.y.doubleValue - Double(y)
            return (new.x + Int64((dx*c - dy*s).rounded()), new.y + Int64((dx*s + dy*c).rounded()))
        }
        guard points.allSatisfy({ range ~= $0.0 && range ~= $0.1 }) else { throw .invalidArgument("STEP body outline exceeds coordinate range") }
        return points.map { ContourPoint(x:$0.0,y:$0.1) }
    }
}
extension FootprintSTEPBody {
    /// The 2D outline at the body's placement: its body-local rectangle (a 100 mil square when none was measured) turned by the
    /// 2D rotation plus the Z rotation, as the 3D view does (the X/Y tilt is already in the measured rectangle), then moved to x/y.
    func placedOutline() throws(CommandError) -> [ContourPoint] {
        let half: Int64 = 500_000, range = Int64(Int32.min)...Int64(Int32.max), p = placement
        var local: [(Int64,Int64)] = [(-half,-half),(half,-half),(half,half),(-half,half)]
        if let r = outlineRect, r.count == 4, r.allSatisfy({ range ~= $0 }), r[0] < r[2], r[1] < r[3] { local = [(r[0],r[1]),(r[2],r[1]),(r[2],r[3]),(r[0],r[3])] }
        let angle = (p.rotation + p.rotationZ) * .pi / 180, c = cos(angle), s = sin(angle)
        let points = local.map { (p.x + Int64((Double($0.0)*c - Double($0.1)*s).rounded()), p.y + Int64((Double($0.0)*s + Double($0.1)*c).rounded())) }
        guard range ~= p.x, range ~= p.y, points.allSatisfy({ range ~= $0.0 && range ~= $0.1 }) else { throw .invalidArgument("STEP body outline exceeds coordinate range") }
        return points.map { ContourPoint(x:$0.0,y:$0.1) }
    }
}
extension FootprintEdit {
    /// The body slot of `item` whose X/Y tilt this placement edit changes without a re-measured outline, else nil.
    public func retilts(_ item: EditableLibraryItem) -> UInt32? {
        guard case let .placement(slot,p,nil) = self, let old = item.stepBodies[slot]?.placement,
              p.rotationX != old.rotationX || p.rotationY != old.rotationY else { return nil }
        return slot
    }
}
public enum FootprintEdit: Sendable {
    case properties(FootprintProperties)
    case linkSTEP(FootprintSTEPBody)
    /// A body's new placement; `outlineRect` is its model re-measured at the new X/Y tilt (`STEPModelLoader.outlining`), which
    /// replaces the 2D contour. Without it the contour follows the move and the Z turn only.
    case placement(UInt32, FootprintBodyPlacement, outlineRect: [Int64]? = nil)
    case removeBody(UInt32)

    public func apply(to original: EditableLibraryItem) throws(CommandError) -> EditableLibraryItem {
        guard var board = original.board, original.schematic == nil else { throw .invalidArgument("A PcbLib footprint is required") }
        var item = original
        switch self {
        case let .properties(p):
            guard !p.name.isEmpty, p.height >= 0, p.height <= Int64(Int32.max) else { throw .invalidArgument("Footprint needs a name and a nonnegative height") }
            item.name = p.name; item.description = p.description; item.height = p.height
        case let .linkSTEP(body):
            try body.placement.validate()
            guard let step = body.step, step.count <= 16*1024*1024,
                  step.starts(with:Data("ISO-10303-21;".utf8)), step.range(of:Data("END-ISO-10303-21;".utf8)) != nil,
                  UUID(uuidString:body.modelID.trimmingCharacters(in:CharacterSet(charactersIn:"{}"))) != nil,
                  !body.name.isEmpty, !body.name.contains(where:{ "|\0\r\n".contains($0) }) else { throw .invalidArgument("A complete STEP exchange file and model identity are required") }
            let p = body.placement, outline = try body.placedOutline()
            let contours = board.contours.append(outline:outline,holes:[])
            let id = board.bodies.append(.init(header:.init(layer:PcbLayer(0x0102_0001)),contours:contours,standoffHeight:p.standoff,overallHeight:p.standoff))
            item.stepBodies[id.slot] = body
        case let .placement(slot,p,outlineRect):
            try p.validate()
            guard let id = ComponentBodyID(board.document,slot), var row = board.bodies[id], var body = item.stepBodies[slot] else { throw .invalidArgument("Missing STEP body") }
            let previous = body.placement; body.placement = p
            if let outlineRect { body.outlineRect = outlineRect }
            item.stepBodies[slot] = body
            // Every body's contour follows the placement (the writer rewrites a stored or copied record's points); a re-measured one is
            // placed afresh.
            if outlineRect != nil { row.contours = board.contours.append(outline:try body.placedOutline(),holes:[]) }
            else if row.contours.count > 0 { row.contours = board.contours.append(outline:try previous.moved(row.contours.lowerBound,in:board,to:p),holes:[]) }
            row.standoffHeight = p.standoff; row.overallHeight = max(p.standoff,row.overallHeight)
            try board.bodies.update(id,to:row)
        case let .removeBody(slot):
            guard let id = ComponentBodyID(board.document,slot), board.bodies[id] != nil else { throw .invalidArgument("Missing footprint body") }
            try board.bodies.remove(id); item.stepBodies[slot] = nil
        }
        item.board = board; return item
    }
}
