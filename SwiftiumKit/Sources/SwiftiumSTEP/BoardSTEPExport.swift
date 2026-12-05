import Foundation
import simd
import SwiftiumDerived
import SwiftiumModel
import SwiftiumOCCT

/// A whole-board STEP file (AP214, millimetres) and what went into it.
public struct BoardSTEPExport: Sendable {
    public let data: Data
    /// Bodies placed from their STEP model, and bodies written as their extruded envelope.
    public let models, envelopes: Int
    public let holes: Int
    /// Components with no body in the file (none drawn in 3D, or a model that could not be read and no envelope).
    public let skipped: [String]
    public let issues: [String]
}

extension STEPModelLoader {
    /// One assembly: the board body (`PCB3DScene.exportPlan`) and each body's STEP model at its 3D placement, else its envelope.
    public static func writeBoard(_ input: PCB3DInput, boardName: String, options: PCB3DExportPlan.Options = .init(),
                                  cancellation: STEPCancellation? = nil) throws -> BoardSTEPExport {
        let plan = try PCB3DScene.exportPlan(board: input.board, parameters: input.parameters, options: options)
        var issues = plan.issues
        // Each model's bytes once; a model whose bytes cannot be read falls back to its envelope.
        var modelIndex: [String: Int] = [:], payloads: [Data] = []
        for id in Set(plan.parts.compactMap(\.modelID)).sorted() {
            do { modelIndex[id] = payloads.count; payloads.append(try input.stepPayload.get()(id)) }
            catch { modelIndex[id] = nil; issues.append("Model \(id): \(error); envelope written when the 3D view has one.") }
        }
        // Flat buffers the C structs point into, kept alive for the one native call.
        var points: [Double] = [], sizes: [Int] = []
        func append(_ prism: PCB3DExportPlan.Prism) -> (point: Int, size: Int, count: Int) {
            let start = (points.count, sizes.count)
            for ring in prism.rings { sizes.append(ring.count); for p in ring { points += [p.x, p.y] } }
            return (start.0, start.1, prism.rings.count)
        }
        let boardRange = append(plan.board)
        let envelopeRanges = plan.parts.map { $0.envelope.map(append) }
        var bytes: [UInt8] = [], byteOffsets: [Int] = []
        for payload in payloads { byteOffsets.append(bytes.count); bytes += payload }
        var names: [CChar] = [], nameOffsets: [Int] = []
        for part in plan.parts { nameOffsets.append(names.count); names += part.name.utf8CString }
        nameOffsets.append(names.count); names += boardName.utf8CString
        let holes = plan.holes.flatMap { [$0.start.x, $0.start.y, $0.end.x, $0.end.y, $0.diameter] }
        var status = [UInt8](repeating: 0, count: plan.parts.count), length = 0
        var error = [CChar](repeating: 0, count: 1024)
        let result: UnsafeMutablePointer<UInt8>? = points.withUnsafeBufferPointer { p in sizes.withUnsafeBufferPointer { s in
            bytes.withUnsafeBufferPointer { b in names.withUnsafeBufferPointer { n in
                func prism(_ range: (point: Int, size: Int, count: Int)?, low: Double, high: Double) -> SwiftiumOCCTPrism {
                    guard let range else { return SwiftiumOCCTPrism(points: nil, ring_sizes: nil, ring_count: 0, low: 0, high: 0) }
                    return SwiftiumOCCTPrism(points: p.baseAddress! + range.point, ring_sizes: s.baseAddress! + range.size, ring_count: range.count, low: low, high: high)
                }
                let models = payloads.indices.map { SwiftiumOCCTModel(bytes: b.baseAddress! + byteOffsets[$0], length: payloads[$0].count) }
                let parts = plan.parts.indices.map { i in
                    let part = plan.parts[i], t = part.transform
                    var native = SwiftiumOCCTPart(name: n.baseAddress! + nameOffsets[i], model: part.modelID.flatMap { modelIndex[$0] } ?? -1,
                        transform: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0), envelope: prism(envelopeRanges[i], low: part.envelope?.low ?? 0, high: part.envelope?.high ?? 0),
                        red: part.color.red, green: part.color.green, blue: part.color.blue)
                    // Row-major 3x4 from the column-major 4x4.
                    let rows = (0..<3).flatMap { r in (0..<4).map { c in t[c][r] } }
                    withUnsafeMutableBytes(of: &native.transform) { _ = $0.bindMemory(to: Double.self).update(fromContentsOf: rows) }
                    return native
                }
                return holes.withUnsafeBufferPointer { h in models.withUnsafeBufferPointer { m in parts.withUnsafeBufferPointer { q in
                    swiftium_occt_write_board_step(n.baseAddress! + nameOffsets.last!, prism(boardRange, low: plan.board.low, high: plan.board.high),
                        0.1, 0.45, 0.2, h.baseAddress, plan.holes.count, m.baseAddress, models.count, q.baseAddress, parts.count,
                        &status, &length, cancellation?.pointer, &error, error.count)
                } } }
            } }
        } }
        guard let result else { throw STEPError(String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)) }
        defer { swiftium_occt_free(result) }
        let data = Data(bytes: result, count: length)
        var skipped = plan.skipped
        for (i, part) in plan.parts.enumerated() where status[i] != 1 && part.modelID != nil {
            issues.append(status[i] == 2 ? "\(part.name): STEP model unreadable; envelope written." : "\(part.name): STEP model unreadable and no envelope; omitted.")
        }
        for (i, part) in plan.parts.enumerated() where status[i] == 0 && part.modelID == nil && part.envelope != nil {
            issues.append("\(part.name): OCCT rejected the body envelope; omitted.")
        }
        // A component is skipped only when none of its bodies was written.
        let written = Set(plan.parts.indices.filter { status[$0] != 0 }.map { plan.parts[$0].name })
        skipped += Set(plan.parts.map(\.name)).subtracting(written).sorted()
        return BoardSTEPExport(data: data, models: status.filter { $0 == 1 }.count, envelopes: status.filter { $0 == 2 }.count,
                               holes: plan.holes.count, skipped: skipped, issues: issues)
    }

    /// The OutJob runner's STEP writer (`OutputJobRun.STEPWriter`): `writeBoard` off the caller, cancelled with the calling
    /// task; notes = the export's issues and its skipped components.
    public static func boardFile(_ input: PCB3DInput, boardName: String, options: PCB3DExportPlan.Options) async throws -> (data: Data, notes: [String]) {
        let cancellation = try STEPCancellation()
        let export = try await withTaskCancellationHandler {
            try await Task.detached { try writeBoard(input, boardName: boardName, options: options, cancellation: cancellation) }.value
        } onCancel: { cancellation.cancel() }
        return (export.data, export.issues + (export.skipped.isEmpty ? [] : ["\(boardName): no 3D body for \(export.skipped.joined(separator: ", "))"]))
    }

    /// The bounding boxes (millimetres) of a STEP file's located top-level parts: an assembly's components, else each free shape.
    public static func partBounds(_ step: Data) throws -> [(min: SIMD3<Double>, max: SIMD3<Double>)] {
        var error = [CChar](repeating: 0, count: 1024)
        func call(_ capacity: Int) throws -> (Int, [Double]) {
            var boxes = [Double](repeating: 0, count: max(1, capacity) * 6)
            let count = step.withUnsafeBytes { swiftium_occt_step_part_boxes($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &boxes, capacity, &error, error.count) }
            guard count >= 0 else { throw STEPError(String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)) }
            return (count, boxes)
        }
        var (count, boxes) = try call(256)
        if count > 256 { (count, boxes) = try call(count) }
        return (0..<count).map { i in (SIMD3(boxes[6*i], boxes[6*i+1], boxes[6*i+2]), SIMD3(boxes[6*i+3], boxes[6*i+4], boxes[6*i+5])) }
    }
}
