import Foundation
import SwiftiumDerived

// Opaque single primitives can paint directly; layer unions and translucent coverage stay masked.
func metalUsesDirectPainting(_ object: PCBSceneObject) -> Bool {
    if case .image = object.geometry { return object.layer == .schematic }
    guard object.layer == .schematic, (object.color?.alpha ?? 1) == 1 else { return false }
    if case .polygon(_,let mesh) = object.geometry { return !mesh.isCoverageFallback }
    return true
}

struct MetalPaintingPass: Equatable {
    let indices: Range<Int>
    let direct: Bool
}
func metalPaintingPlan(_ objects: [PCBSceneObject]) -> [MetalPaintingPass] {
    metalPaintingPlan(direct:objects.map(metalUsesDirectPainting))
}
func metalPaintingPlan(direct flags: [Bool]) -> [MetalPaintingPass] {
    var result: [MetalPaintingPass] = []
    for index in flags.indices {
        let direct = flags[index]
        if direct, let last = result.last, last.direct {
            result[result.count-1] = .init(indices:last.indices.lowerBound..<(index+1),direct:true)
        } else { result.append(.init(indices:index..<(index+1),direct:direct)) }
    }
    return result
}

func validateMetalObject(_ object: PCBSceneObject) throws {
    func point(_ p: ScenePoint) -> Bool { p.x.isFinite && p.y.isFinite && Float(p.x).isFinite && Float(p.y).isFinite }
    func scalar(_ n: Double) -> Bool { n.isFinite && n >= 0 && Float(n).isFinite }
    var valid: Bool
    switch object.geometry {
    case let .track(a,b,w): valid = point(a) && point(b) && scalar(w)
    case let .arc(c,r,_,_,w): valid = point(c) && scalar(r) && scalar(w)
    case let .pad(c,size,_,_,corner): valid = point(c) && point(size) && scalar(size.x) && scalar(size.y) && scalar(corner)
    case let .polygon(contours,mesh): valid = contours.joined().allSatisfy(point) && mesh.vertices.allSatisfy(point)
    case let .image(i): valid = point(i.center) && point(i.size) && i.size.x > 0 && i.size.y > 0 && i.rotation.isFinite
    case let .text(t): valid = point(t.anchor) && scalar(t.height) && t.height > 0
    }
    valid = valid && object.holes.allSatisfy { point($0.center) && point($0.size) && scalar($0.size.x) && scalar($0.size.y) }
    if let c = object.color { valid = valid && [c.red,c.green,c.blue,c.alpha].allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 } }
    guard valid else { throw PCBRenderError("Metal geometry and appearance must be finite and within their valid ranges.") }
}

extension SceneBounds {
    mutating func include(_ b: SceneBounds) {
        guard !b.isEmpty else { return }
        include(.init(x:b.minX,y:b.minY)); include(.init(x:b.maxX,y:b.maxY))
    }
}
func metalObjectBounds(_ object: PCBSceneObject) -> SceneBounds {
    var bounds = SceneBounds.empty
    func box(_ center: ScenePoint,_ halfX: Double,_ halfY: Double) -> SceneBounds {
        .init(minX:center.x-halfX,minY:center.y-halfY,maxX:center.x+halfX,maxY:center.y+halfY)
    }
    switch object.geometry {
    case let .track(a,b,w): bounds.include(box(a,w/2,w/2)); bounds.include(box(b,w/2,w/2))
    case let .arc(c,r,_,_,w): bounds = box(c,r+w/2,r+w/2)
    case let .pad(c,size,rotation,_,_):
        let angle = rotation * .pi/180
        bounds = box(c,(abs(cos(angle))*size.x+abs(sin(angle))*size.y)/2,(abs(sin(angle))*size.x+abs(cos(angle))*size.y)/2)
    case let .polygon(contours,mesh):
        for p in contours.joined() { bounds.include(p) }
        for p in mesh.vertices { bounds.include(p) }
    case let .image(i): for p in i.corners { bounds.include(p) }
    case .text:
        // The retained glyph quad supplies exact bounds after rasterization.
        break
    }
    return bounds
}
struct MetalScissor: Equatable {
    let x, y, width, height: Int
}
func metalScissor(_ bounds: SceneBounds,view: PCBViewState,width: Int,height: Int) -> MetalScissor? {
    guard !bounds.isEmpty else { return nil }
    let a = view.screenPoint(at:.init(x:bounds.minX,y:bounds.minY),width:Double(width),height:Double(height))
    let b = view.screenPoint(at:.init(x:bounds.maxX,y:bounds.maxY),width:Double(width),height:Double(height))
    // Include analytic one-pixel minimum width and antialiasing fringe.
    let x = max(0,min(Double(width),floor(min(a.x,b.x)-2)))
    let y = max(0,min(Double(height),floor(min(a.y,b.y)-2)))
    let right = max(0,min(Double(width),ceil(max(a.x,b.x)+2)))
    let bottom = max(0,min(Double(height),ceil(max(a.y,b.y)+2)))
    guard right > x, bottom > y else { return nil }
    return .init(x:Int(x),y:Int(y),width:Int(right-x),height:Int(bottom-y))
}

func validateMetalStyle(_ style: PCBRenderStyle) throws {
    guard style.opacity.isFinite, style.opacity >= 0, style.opacity <= 1,
          [style.background.x,style.background.y,style.background.z,style.background.w].allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) else {
        throw PCBRenderError("Metal style opacity and background must be finite colors in 0...1.")
    }
}
