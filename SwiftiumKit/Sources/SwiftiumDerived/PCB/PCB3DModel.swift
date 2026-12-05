import Foundation
import simd
import SwiftiumModel

/// A contiguous triangle-index range; nil preserves the placement's saved body colour.
public struct PCB3DModelMaterial: Sendable {
    public let indices: Range<Int>
    public let color: SceneColor?
    public init(indices: Range<Int>, color: SceneColor?) { self.indices = indices; self.color = color }
}

/// One immutable local-space mesh shared by every placement of an embedded asset.
public final class PCB3DModelGeometry: Sendable {
    public let vertices: [SIMD3<Double>]
    public let normals: [SIMD3<Double>]
    public let indices: [UInt32]
    public let materials: [PCB3DModelMaterial]
    public let unsupportedStyleCount: Int
    public let missingFaceCount: Int
    public let degenerateFaceCount, invalidFaceCount, repairedFaceCount: Int
    public let missingFaceArea: Double
    public let boundsCorners: [SIMD3<Double>]
    public init(vertices: [SIMD3<Double>], normals: [SIMD3<Double>], indices: [UInt32], materials: [PCB3DModelMaterial] = [], unsupportedStyleCount: Int = 0, missingFaceCount: Int = 0, degenerateFaceCount: Int = 0, invalidFaceCount: Int = 0, repairedFaceCount: Int = 0, missingFaceArea: Double = 0) {
        self.materials = materials; self.unsupportedStyleCount = unsupportedStyleCount
        self.vertices = vertices; self.normals = normals; self.indices = indices; self.missingFaceCount = missingFaceCount
        self.degenerateFaceCount = degenerateFaceCount; self.invalidFaceCount = invalidFaceCount
        self.repairedFaceCount = repairedFaceCount; self.missingFaceArea = missingFaceArea
        var low = SIMD3<Double>(repeating:.infinity), high = SIMD3<Double>(repeating:-.infinity)
        for vertex in vertices { for axis in 0..<3 { low[axis] = min(low[axis],vertex[axis]); high[axis] = max(high[axis],vertex[axis]) } }
        boundsCorners = vertices.isEmpty ? [] : (0..<8).map { i in SIMD3(i&1 == 0 ? low.x : high.x,i&2 == 0 ? low.y : high.y,i&4 == 0 ? low.z : high.z) }
    }
    public var byteCount: Int { vertices.count * MemoryLayout<SIMD3<Double>>.stride + normals.count * MemoryLayout<SIMD3<Double>>.stride + indices.count * 4 + materials.count * MemoryLayout<PCB3DModelMaterial>.stride }
}

public struct PCB3DModelInstance: Sendable {
    public let geometry: PCB3DModelGeometry
    public let transform: simd_double4x4
    public let color: SceneColor
    public let name: String
    public let overrideColor: Bool
    /// The component body placed by this instance.
    public let bodySlot: UInt32?
    /// Placed on the bottom side; explode moves it with the bottom row.
    public let bottom: Bool
    public init(geometry: PCB3DModelGeometry, transform: simd_double4x4, color: SceneColor, name: String, overrideColor: Bool = false, bodySlot: UInt32? = nil, bottom: Bool = false) {
        self.geometry = geometry; self.transform = transform; self.color = color; self.name = name; self.overrideColor = overrideColor; self.bodySlot = bodySlot; self.bottom = bottom
    }
    public func surfaceColor(_ imported: SceneColor?) -> SceneColor {
        guard !overrideColor, var imported else { return color }
        imported.alpha *= color.alpha
        return imported
    }
    public func position(_ point: SIMD3<Double>) -> SIMD3<Double> {
        let value = transform * SIMD4(point,1)
        return SIMD3(value.x,value.y,value.z)
    }
    public static func placement(_ p: PCB3DParameters.Body.Placement, bottom: Bool,
                                 origin: ScenePoint, thickness: Double) -> simd_double4x4 {
        func rotation(_ degrees: Double, _ axis: SIMD3<Double>) -> simd_double4x4 {
            simd_double4x4(simd_quatd(angle:degrees * .pi/180, axis:axis))
        }
        let x = SIMD3(1.0,0,0), y = SIMD3(0.0,1,0), z = SIMD3(0.0,0,1)
        let tilt = rotation(p.rotationZ,z) * rotation(p.rotationY,y) * rotation(p.rotationX,x)
        let side = bottom ? rotation(180,x) : matrix_identity_double4x4
        var transform = rotation(p.rotation,z) * side * tilt
        transform.columns.3 = SIMD4((Double(p.xTicks)-origin.x)*0.00000254,
                                   (Double(p.yTicks)-origin.y)*0.00000254,
                                   bottom ? -Double(p.zTicks)*0.00000254 : thickness+Double(p.zTicks)*0.00000254,1)
        return transform
    }
}
