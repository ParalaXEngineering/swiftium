import Foundation
import CoreGraphics
import SwiftiumModel

/// RS-274X commands in millimetres, absolute 4.6 coordinates. Aperture macros keep rotation local to the flash.
struct GerberWriter {
    let function: String
    let negative: Bool
    let origin: ScenePoint
    private var definitions = ""
    private var commands = ""
    private var apertures: [String: Int] = [:]

    init(function: String, negative: Bool = false, origin: ScenePoint) {
        self.function = function; self.negative = negative; self.origin = origin
    }

    static func number(_ mm: Double) throws -> String {
        guard mm.isFinite, abs(mm) < 10_000 else { throw CommandError.invalidArgument("Fabrication coordinate exceeds millimetre format 4.6") }
        return String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), mm == 0 ? 0 : mm)
    }
    static func length(_ ticks: Double) throws -> String { try number(ticks * 0.00000254) }
    func coordinate(_ p: ScenePoint, padded: Bool = false) throws -> String {
        func value(_ v: Double) throws -> String {
            guard v.isFinite, abs(v) < 9_999.9999995 else { throw CommandError.invalidArgument("Fabrication coordinate exceeds millimetre format 4.6") }
            let n = Int64((v * 1_000_000).rounded())
            return padded ? (n < 0 ? "-" : "") + String(format: "%010lld", abs(n)) : String(n)
        }
        return try "X" + value((p.x-origin.x)*0.00000254) + "Y" + value((p.y-origin.y)*0.00000254)
    }
    private mutating func aperture(_ definition: String, function: String, macro: Bool = false) -> Int {
        let key = function + ":" + definition
        if let id = apertures[key] { return id }
        let id = apertures.count + 10
        apertures[key] = id
        definitions += "%TA.AperFunction,\(function)*%\n"
        if macro { definitions += "%AMSW\(id)*\(definition)%\n%ADD\(id)SW\(id)*%\n" }
        else { definitions += "%ADD\(id)\(definition)*%\n" }
        definitions += "%TD*%\n"
        return id
    }
    private mutating func circle(_ width: Double, function: String) throws -> Int {
        guard width.isFinite, width * 0.00000254 >= 0.0000005 else { throw CommandError.invalidArgument("Non-positive fabrication stroke") }
        return aperture("C," + (try Self.length(width)), function: function)
    }
    mutating func track(_ a: ScenePoint, _ b: ScenePoint, width: Double, function: String) throws {
        let id = try circle(width, function: function)
        commands += try "D\(id)*\nG01*\n" + coordinate(a) + "D02*\n" + coordinate(b) + "D01*\n"
    }
    mutating func arc(center: ScenePoint, radius: Double, start: Double, end: Double, width: Double, function: String, clockwise: Bool = false) throws {
        guard radius.isFinite, radius > 0, let angles = SceneAngle.arc(start: start, end: end) else { throw CommandError.invalidArgument("Invalid fabrication arc") }
        let id = try circle(width, function: function)
        let a = angles.start * .pi/180, b = angles.end * .pi/180
        let first = ScenePoint(x: center.x+radius*cos(clockwise ? b : a), y: center.y+radius*sin(clockwise ? b : a))
        let last = ScenePoint(x: center.x+radius*cos(clockwise ? a : b), y: center.y+radius*sin(clockwise ? a : b))
        let sweep = angles.end - angles.start
        // Chords below half the output grid's sagitta avoid rounding a short arc into a G75 full circle.
        if sweep <= 180, radius * (1-cos((b-a)/2)) * 2.54 <= 0.5 {
            try track(first, last, width: width, function: function)
            return
        }
        if sweep > 180, sweep < 360 {
            let middle = (angles.start + angles.end)/2
            let segments = clockwise ? [(middle, angles.end), (angles.start, middle)] : [(angles.start, middle), (middle, angles.end)]
            for (start, end) in segments {
                try arc(center: center, radius: radius, start: start, end: end, width: width, function: function, clockwise: clockwise)
            }
            return
        }
        _ = try coordinate(first); _ = try coordinate(last); _ = try Self.length(radius)
        // I/J use the same rounded start as the coordinate command, avoiding a radius mismatch at 1 nm precision.
        let x = ((first.x-origin.x)*2.54).rounded(), y = ((first.y-origin.y)*2.54).rounded()
        let i = ((center.x-origin.x)*2.54).rounded()-x, j = ((center.y-origin.y)*2.54).rounded()-y
        commands += try "D\(id)*\n" + coordinate(first) + "D02*\n\(clockwise ? "G02" : "G03")*\n" + coordinate(last)
            + "I\(Int64(i))J\(Int64(j))D01*\nG01*\n"
    }
    mutating func pad(center: ScenePoint, size: ScenePoint, rotation: Double, shape: UInt8, corner: Double, function: String) throws {
        guard size.x > 0, size.y > 0, let angle = SceneAngle.rotation(rotation), corner.isFinite else { throw CommandError.invalidArgument("Invalid fabrication pad") }
        let x = try Self.length(size.x), y = try Self.length(size.y)
        let id: Int
        if shape == 1, size.x == size.y { id = try circle(size.x, function: function) }
        else if angle == 0, shape == 1 { id = aperture("O,\(x)X\(y)", function: function) }
        else if angle == 0, shape == 2 { id = aperture("R,\(x)X\(y)", function: function) }
        else {
            let a = try Self.number(angle), r: Double
            var macro = ""
            switch shape {
            case 1: r = min(size.x, size.y)/2
            case 2: r = 0
            case 9: r = max(0, min(corner, min(size.x, size.y)/2))
            case 3:
                guard let ring = PCBManufacturingConnectivity.pad(.init(x: 0, y: 0), size, 0, shape, corner) else { throw CommandError.invalidArgument("Invalid octagonal pad") }
                macro = "4,1,\(ring.count)," + (try (ring + [ring[0]]).map { try Self.length($0.x) + "," + Self.length($0.y) }.joined(separator: ",")) + ",\(a)*"
                r = 0
            default: throw CommandError.invalidArgument("Unsupported fabrication pad shape \(shape)")
            }
            if shape != 3 {
                let w = size.x-2*r, h = size.y-2*r
                if r == 0 { macro = "21,1,\(x),\(y),0,0,\(a)*" }
                else {
                    if w > 0 { macro += "21,1,\(try Self.length(w)),\(y),0,0,\(a)*" }
                    if h > 0 { macro += "21,1,\(x),\(try Self.length(h)),0,0,\(a)*" }
                }
                if r > 0 {
                    let centers: [ScenePoint] = [.init(x: w/2, y: h/2), .init(x: -w/2, y: h/2), .init(x: w/2, y: -h/2), .init(x: -w/2, y: -h/2)]
                    for p in Set(centers).sorted(by: { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }) {
                        let t = angle * .pi/180
                        macro += "1,1,\(try Self.length(2*r)),\(try Self.length(p.x*cos(t)-p.y*sin(t))),\(try Self.length(p.x*sin(t)+p.y*cos(t)))*"
                    }
                }
            }
            id = aperture(macro, function: function, macro: true)
        }
        commands += try "D\(id)*\n" + coordinate(center) + "D03*\n"
    }
    mutating func region(_ contours: [[ScenePoint]], function: String, mesh: SceneMesh? = nil) throws {
        guard !contours.isEmpty else { return }
        let polygons = try mesh ?? SceneTriangulation.triangulate(contours)
        // Gerber clear polarity would erase unrelated copper under this polygon's holes. Emit dark triangles instead.
        if contours.count > 1 {
            // The mesh passed its coverage check as a whole; re-triangulating a near-collinear sliver alone can fail.
            for i in stride(from: 0, to: polygons.indices.count, by: 3) {
                try Task.checkCancellation()
                try region([Array(polygons.indices[i..<i+3]).map { polygons.vertices[Int($0)] }], function: function, mesh: polygons)
            }
            return
        }
        let ring = contours[0]
        guard let first = ring.first, ring.count >= 3 else { throw CommandError.invalidArgument("Invalid fabrication region") }
        commands += "%TA.AperFunction,\(function)*%\nG36*\nG01*\n" + (try coordinate(first)) + "D02*\n"
        for point in ring.dropFirst() { commands += try coordinate(point) + "D01*\n" }
        commands += try coordinate(first) + "D01*\nG37*\n%TD*%\n"
    }
    /// Native Altium text ink is clear, with dark counters; union first so overlapping rectangles/glyphs cannot refill one another.
    mutating func knockout(_ glyphs: [[[ScenePoint]]], function: String) throws {
        guard !glyphs.isEmpty else { return }
        guard let ink = PolygonBoolean.run(.union,glyphs.flatMap(PolygonBoolean.wound)) else {
            throw CommandError.invalidArgument("Unresolved inverted PCB text outlines")
        }
        for polygon in ink {
            commands += "%LPC*%\n"
            try region([polygon[0]],function:function)
            commands += "%LPD*%\n"
            for counter in polygon.dropFirst() { try region([counter],function:function) }
        }
    }
    mutating func draw(_ geometry: SceneGeometry, function: String) throws {
        switch geometry {
        case let .track(a, b, width): try track(a, b, width: width, function: function)
        case let .arc(c, r, start, end, width): try arc(center: c, radius: r, start: start, end: end, width: width, function: function)
        case let .pad(c, size, rotation, shape, radius): try pad(center: c, size: size, rotation: rotation, shape: shape, corner: radius, function: function)
        case let .polygon(contours, mesh):
            if mesh.isCoverageFallback {
                guard let polygons = PolygonBoolean.run(.union, contours, evenOdd: true) else { throw CommandError.invalidArgument("Unresolved fabrication contours") }
                for polygon in polygons { try region(polygon, function: function) }
            } else { try region(contours, function: function, mesh: mesh) }
        case let .text(text):
            // Zero-height source text is omitted with a warning by the shared scene builder.
            guard text.height > 0, text.height.isFinite else { throw CommandError.invalidArgument("Invalid PCB text height") }
            let glyphs = text.outlineGlyphs(offset: .zero, flatness: max(2000, text.height/100))
            guard glyphs.complete else { throw CommandError.invalidArgument("PCB text has no complete vector outline") }
            // PCB stroke text arrives as round-pen tracks; this path is TrueType text (and stroke text outside the PCB builder).
            for polygon in glyphs.polygons {
                do { try region(polygon, function: function) } catch is SceneTriangulationError {
                    // Edge-touching glyph contours are grouped as outer + hole; their even-odd union is the same ink.
                    guard let parts = PolygonBoolean.run(.union, polygon, evenOdd: true) else { throw CommandError.invalidArgument("Unresolved PCB text outline: \(text.text)") }
                    for part in parts { try region(part, function: function) }
                }
            }
        case .image: throw CommandError.invalidArgument("PCB image fabrication is unsupported")
        }
    }
    var data: Data {
        Data(("G04 Swiftium fabrication output*\n%FSLAX46Y46*%\n%MOMM*%\n%TF.GenerationSoftware,Swiftium,Swiftium,1*%\n%TF.Part,Single*%\n%TF.SameCoordinates*%\n%TF.FileFunction,\(function)*%\n%TF.FilePolarity,\(negative ? "Negative" : "Positive")*%\n"
              + definitions + "G75*\nG01*\n%LPD*%\n" + commands + "M02*\n").utf8)
    }
}
