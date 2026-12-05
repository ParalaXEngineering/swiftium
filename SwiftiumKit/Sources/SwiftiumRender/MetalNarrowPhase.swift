// The GPU narrow phase of the full DRC pass (pcb-drc.md#gpu-drc-design, items 3 to 5): `SoftNarrowPhase`'s certify rule as a
// Metal compute kernel, one thread per pair, compiled at run time from a source string (SwiftPM compiles no `.metal` files).
// The kernel repeats the soft rule operation for operation in IEEE Float32 (math mode safe, contraction off, precise square
// root, correctly rounded division), so it answers what the soft phase answers (0 clear, 2 touching, 1 the CPU); a tree walk
// deeper than its stack certifies nothing (1), more conservative, never less.
import Foundation
import Metal
import SwiftiumDerived

/// Certifies a `PcbNarrowBatch` on the system GPU. Nil from `certify` on any Metal failure or a cancelled task: the pass then
/// runs on the CPU with equal results.
public final class MetalNarrowPhase: PcbNarrowPhase, @unchecked Sendable {
    // ponytail: @unchecked: MTLDevice, MTLCommandQueue and MTLComputePipelineState are thread-safe (Metal's contract); every
    // `certify` makes its own buffers and command buffers.
    let device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLComputePipelineState

    /// Pairs per command buffer (iPad command-buffer time limits).
    static let chunk = 1 << 20

    private init?(device: MTLDevice) {
        guard let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.source, options: Self.options()),
              let function = library.makeFunction(name: "certify"),
              let pipeline = try? device.makeComputePipelineState(function: function) else { return nil }
        self.device = device; self.queue = queue; self.pipeline = pipeline
    }

    private static let shared = MTLCreateSystemDefaultDevice().flatMap { MetalNarrowPhase(device: $0) }

    /// The process's narrow phase on the default device, compiled once; nil without a device or when the kernel does not build.
    public static func make() -> MetalNarrowPhase? { shared }

    /// IEEE Float32 as the soft rule computes it: no unsafe optimizations, precise functions (the source also turns contraction off).
    static func options() -> MTLCompileOptions {
        let o = MTLCompileOptions()
        o.mathMode = .safe
        o.mathFloatingPointFunctions = .precise
        return o
    }

    public func certify(_ batch: PcbNarrowBatch) -> [UInt8]? {
        let n = batch.pairCount
        guard n > 0 else { return [] }
        func buffer(_ a: [Int32]) -> MTLBuffer? {
            a.isEmpty ? device.makeBuffer(length: 16, options: .storageModeShared)
                : a.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }
        }
        let filled = batch.filled.map { Int32(bitPattern: $0) }
        let inputs = [batch.edges, filled, batch.lands, batch.probes, batch.trees, batch.nodes, batch.leaves, batch.levels, batch.pairs].map(buffer)
        guard inputs.allSatisfy({ $0 != nil }), let out = device.makeBuffer(length: n, options: .storageModeShared) else { return nil }
        let width = pipeline.threadExecutionWidth
        var start = 0
        while start < n {
            guard !Task.isCancelled, let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return nil }
            var count = UInt32(min(Self.chunk, n - start))
            encoder.setComputePipelineState(pipeline)
            for (k, b) in inputs.enumerated() { encoder.setBuffer(b, offset: k == 8 ? 16 * start : 0, index: k) }
            encoder.setBuffer(out, offset: start, index: 9)
            encoder.setBytes(&count, length: 4, index: 10)
            encoder.dispatchThreadgroups(MTLSize(width: (Int(count) + width - 1) / width, height: 1, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
            encoder.endEncoding()
            commands.commit()
            commands.waitUntilCompleted()
            guard commands.status == .completed, commands.error == nil else { return nil }
            start += Int(count)
        }
        return Array(UnsafeBufferPointer(start: out.contents().assumingMemoryBound(to: UInt8.self), count: n))
    }

    /// Pragmas shared by the kernel and the tests' contraction probe.
    static let prelude = """
        #include <metal_stdlib>
        #pragma METAL fp math_mode(safe)
        #pragma METAL fp contract(off)
        using namespace metal;

        """

    /// `SoftNarrowPhase` line for line: the buffers are `PcbNarrowBatch`'s arrays (strides in its source), one thread per pair.
    static let source = prelude + """
        constant float U = 1.0f / 16777216.0f;  // 2^-24
        constant int L = 8, TREE_MINIMUM = 64, NODE_SIZE = 16;
        #define STACK 96

        struct Batch {
            device const int4 *edges; device const uint *filled; device const int *lands; device const int2 *probes;
            device const int4 *trees; device const int4 *nodes; device const int *leaves; device const int *levels;
        };

        // (a - o) x (b - o) when its sign is certain, else 0.
        float side(int ox, int oy, int ax, int ay, int bx, int by) {
            float l = float(ax - ox) * float(by - oy), r = float(ay - oy) * float(bx - ox), x = l - r;
            return fabs(x) > 8 * U * (fabs(l) + fabs(r)) ? x : 0;
        }

        float pointDistance(int x, int y, int ax, int ay, int bx, int by) {
            float vx = float(bx - ax), vy = float(by - ay), wx = float(x - ax), wy = float(y - ay);
            if (wx * vx + wy * vy <= 0) return precise::sqrt(wx * wx + wy * wy);
            float zx = float(x - bx), zy = float(y - by);
            if (zx * vx + zy * vy >= 0) return precise::sqrt(zx * zx + zy * zy);
            return fabs(vx * wy - vy * wx) / precise::sqrt(vx * vx + vy * vy);
        }

        bool clearEdges(int4 e, int4 f, int c) {
            int px = e.x, py = e.y, qx = e.z, qy = e.w, sx = f.x, sy = f.y, tx = f.z, ty = f.w;
            int gap = max(max(min(sx, tx) - max(px, qx), min(px, qx) - max(sx, tx)), max(min(sy, ty) - max(py, qy), min(py, qy) - max(sy, ty)));
            if (gap > c) return true;
            if (gap <= 0 && (px != qx || py != qy) && (sx != tx || sy != ty)) {
                float o1 = side(px, py, qx, qy, sx, sy), o2 = side(px, py, qx, qy, tx, ty);
                if (o1 == 0 || o2 == 0 || (o1 > 0) != (o2 > 0)) {
                    float o3 = side(sx, sy, tx, ty, px, py), o4 = side(sx, sy, tx, ty, qx, qy);
                    if (o3 == 0 || o4 == 0 || (o3 > 0) != (o4 > 0)) return false;
                }
            }
            int m = max(max(max(px, qx), max(sx, tx)) - min(min(px, qx), min(sx, tx)), max(max(py, qy), max(sy, ty)) - min(min(py, qy), min(sy, ty)));
            float d = min(min(pointDistance(px, py, sx, sy, tx, ty), pointDistance(qx, qy, sx, sy, tx, ty)),
                          min(pointDistance(sx, sy, px, py, qx, qy), pointDistance(tx, ty, px, py, qx, qy)));
            float limit = float(c), delta = 16 * U * max(float(m), limit) + 2;
            return d > limit + delta;
        }

        // Depth-first over tree t's leaves whose boxes pass v.test, until v.leaf answers false (or the stack overflows): false then.
        template <typename V> bool walk(int t, thread const Batch &b, thread V &v) {
            int4 tree = b.trees[t];
            int first = tree.x, levelStart = tree.y, top = tree.z - 1;
            uint stack[STACK];
            int depth = 0;
            for (int n = top == 0 ? 0 : b.levels[levelStart + top - 1]; n < b.levels[levelStart + top]; n++) {
                if (depth == STACK) return false;
                stack[depth++] = uint(n) << 4 | uint(top);
            }
            while (depth > 0) {
                uint entry = stack[--depth];
                int node = int(entry >> 4), level = int(entry & 15);
                int g = first + node;
                if (!v.test(b.nodes[g])) continue;
                if (level == 0) { if (!v.leaf(b.leaves[g])) return false; continue; }
                int below = level - 1 == 0 ? 0 : b.levels[levelStart + level - 2], here = b.levels[levelStart + level - 1];
                int child = below + (node - here) * NODE_SIZE, stop = min(child + NODE_SIZE, here);
                for (int k = child; k < stop; k++) {
                    if (depth == STACK) return false;
                    stack[depth++] = uint(k) << 4 | uint(level - 1);
                }
            }
            return true;
        }

        // Edge pairs of one small-outline edge against the big outline's edges near it.
        struct Near {
            Batch b; int4 e; int2 lo, hi; int c, bigStart;
            bool test(int4 box) { return max(max(box.x - hi.x, lo.x - box.z), max(box.y - hi.y, lo.y - box.w)) <= c; }
            bool leaf(int m) { return clearEdges(e, b.edges[bigStart + m], c); }
        };

        // The ray towards +x of probe (x, y) across land edges: toggles odd; false when a side test is too close to call.
        struct Ray {
            Batch b; int start, x, y; bool odd;
            bool test(int4 box) { return box.y <= y && box.w >= y && box.z >= x; }
            bool leaf(int m) {
                int e = start + m;
                if ((b.filled[e >> 5] & (1u << uint(e & 31))) == 0) return true;
                int4 g = b.edges[e];
                if ((g.y > y) == (g.w > y)) return true;
                float s = side(g.x, g.y, g.z, g.w, x, y);
                if (s == 0) return false;
                if ((s > 0) == (g.w > g.y)) odd = !odd;
                return true;
            }
        };

        // The ray of (x, y) across land a's filled edges: 1 odd, 0 even, -1 too close to call (or the stack overflowed).
        int parity(int a, int x, int y, thread const Batch &b) {
            int count = b.lands[a * L + 1], tree = b.lands[a * L + 6];
            Ray ray = { b, b.lands[a * L], x, y, false };
            if (tree >= 0 && count > TREE_MINIMUM) {
                if (!walk(tree, b, ray)) return -1;
            } else {
                for (int m = 0; m < count; m++) if (!ray.leaf(m)) return -1;
            }
            return ray.odd ? 1 : 0;
        }

        // A probe of land other may lie in land a's filled area.
        bool mayCover(int a, int other, thread const Batch &b) {
            if ((b.lands[a * L + 7] & 2) == 0) return false;
            int p0 = b.lands[other * L + 4], p1 = p0 + b.lands[other * L + 5];
            for (int p = p0; p < p1; p++) if (parity(a, b.probes[p].x, b.probes[p].y, b) != 0) return true;
            return false;
        }

        // Q2: an edge pair certainly within Band.overlap = o (relation answers overlap).
        bool overlapEdges(int4 e, int4 f, int o) {
            int px = e.x, py = e.y, qx = e.z, qy = e.w, sx = f.x, sy = f.y, tx = f.z, ty = f.w;
            int gap = max(max(min(sx, tx) - max(px, qx), min(px, qx) - max(sx, tx)), max(min(sy, ty) - max(py, qy), min(py, qy) - max(sy, ty)));
            if (gap > o) return false;
            if (gap <= 0 && (px != qx || py != qy) && (sx != tx || sy != ty)) {
                float o1 = side(px, py, qx, qy, sx, sy), o2 = side(px, py, qx, qy, tx, ty);
                if (o1 != 0 && o2 != 0 && (o1 > 0) != (o2 > 0)) {
                    float o3 = side(sx, sy, tx, ty, px, py), o4 = side(sx, sy, tx, ty, qx, qy);
                    if (o3 != 0 && o4 != 0 && (o3 > 0) != (o4 > 0)) return true;
                }
            }
            int m = max(max(max(px, qx), max(sx, tx)) - min(min(px, qx), min(sx, tx)), max(max(py, qy), max(sy, ty)) - min(min(py, qy), min(sy, ty)));
            float d = min(min(pointDistance(px, py, sx, sy, tx, ty), pointDistance(qx, qy, sx, sy, tx, ty)),
                          min(pointDistance(sx, sy, px, py, qx, qy), pointDistance(tx, ty, px, py, qx, qy)));
            float limit = float(o), delta = 16 * U * max(float(m), limit) + 2;
            return d + delta < limit;
        }

        // One small-outline edge against the big outline's edges near it, until one certainly overlaps (found).
        struct Overlap {
            Batch b; int4 e; int2 lo, hi; int o, bigStart; bool found;
            bool test(int4 box) { return max(max(box.x - hi.x, lo.x - box.z), max(box.y - hi.y, lo.y - box.w)) <= o; }
            bool leaf(int m) {
                if (overlapEdges(e, b.edges[bigStart + m], o)) { found = true; return false; }
                return true;
            }
        };

        // Land edges near probe (x, y): false for a filled edge within 16 U M + 4 ticks.
        struct Margin {
            Batch b; int start, x, y;
            bool test(int4 box) { return max(max(box.x - x, x - box.z), max(box.y - y, y - box.w)) <= 64; }
            bool leaf(int m) {
                int e = start + m;
                if ((b.filled[e >> 5] & (1u << uint(e & 31))) == 0) return true;
                int4 g = b.edges[e];
                int s = max(max(max(g.x, g.z), x) - min(min(g.x, g.z), x), max(max(g.y, g.w), y) - min(min(g.y, g.w), y));
                return pointDistance(x, y, g.x, g.y, g.z, g.w) > 16 * U * float(s) + 4;
            }
        };

        // A probe of land other lies certainly inside land a's filled area, off its boundary by the margin.
        bool surelyCovers(int a, int other, thread const Batch &b) {
            if ((b.lands[a * L + 7] & 2) == 0) return false;
            int count = b.lands[a * L + 1], tree = b.lands[a * L + 6];
            int p0 = b.lands[other * L + 4], p1 = p0 + b.lands[other * L + 5];
            for (int p = p0; p < p1; p++) {
                int x = b.probes[p].x, y = b.probes[p].y;
                if (parity(a, x, y, b) != 1) continue;
                Margin margin = { b, b.lands[a * L], x, y };
                if (tree >= 0 && count > TREE_MINIMUM) {
                    if (walk(tree, b, margin)) return true;
                } else {
                    int m = 0;
                    while (m < count && margin.leaf(m)) m++;
                    if (m == count) return true;
                }
            }
            return false;
        }

        bool touchPair(int4 pair, thread const Batch &b) {
            int a = pair.x, bb = pair.y;
            if (surelyCovers(a, bb, b) || surelyCovers(bb, a, b)) return true;
            int o = b.lands[a * L + 2] + b.lands[bb * L + 2] - (b.lands[a * L + 3] + b.lands[bb * L + 3]);
            if (o < 0) return false;
            int small = b.lands[a * L + 1] <= b.lands[bb * L + 1] ? a : bb, big = small == a ? bb : a;
            int smallStart = b.lands[small * L], smallCount = b.lands[small * L + 1];
            int bigStart = b.lands[big * L], bigCount = b.lands[big * L + 1], tree = b.lands[big * L + 6];
            for (int k = 0; k < smallCount; k++) {
                int4 e = b.edges[smallStart + k];
                Overlap scan = { b, e, int2(min(e.x, e.z), min(e.y, e.w)), int2(max(e.x, e.z), max(e.y, e.w)), o, bigStart, false };
                if (tree >= 0 && bigCount > TREE_MINIMUM) {
                    walk(tree, b, scan);
                } else {
                    for (int m = 0; m < bigCount; m++) if (!scan.leaf(m)) break;
                }
                if (scan.found) return true;
            }
            return false;
        }

        bool clearPair(int4 pair, thread const Batch &b) {
            int a = pair.x, bb = pair.y, c = pair.z;
            if (mayCover(a, bb, b) || mayCover(bb, a, b)) return false;
            int small = b.lands[a * L + 1] <= b.lands[bb * L + 1] ? a : bb, big = small == a ? bb : a;
            int smallStart = b.lands[small * L], smallCount = b.lands[small * L + 1];
            int bigStart = b.lands[big * L], bigCount = b.lands[big * L + 1], tree = b.lands[big * L + 6];
            for (int k = 0; k < smallCount; k++) {
                int4 e = b.edges[smallStart + k];
                Near scan = { b, e, int2(min(e.x, e.z), min(e.y, e.w)), int2(max(e.x, e.z), max(e.y, e.w)), c, bigStart };
                if (tree >= 0 && bigCount > TREE_MINIMUM) {
                    if (!walk(tree, b, scan)) return false;
                } else {
                    for (int m = 0; m < bigCount; m++) if (!scan.leaf(m)) return false;
                }
            }
            return true;
        }

        kernel void certify(device const int4 *edges [[buffer(0)]], device const uint *filled [[buffer(1)]],
                            device const int *lands [[buffer(2)]], device const int2 *probes [[buffer(3)]],
                            device const int4 *trees [[buffer(4)]], device const int4 *nodes [[buffer(5)]],
                            device const int *leaves [[buffer(6)]], device const int *levels [[buffer(7)]],
                            device const int4 *pairs [[buffer(8)]], device uchar *out [[buffer(9)]],
                            constant uint &count [[buffer(10)]], uint i [[thread_position_in_grid]]) {
            if (i >= count) return;
            Batch b = { edges, filled, lands, probes, trees, nodes, leaves, levels };
            int4 pair = pairs[i];
            out[i] = (pair.w & 2) != 0 && touchPair(pair, b) ? 2 : clearPair(pair, b) ? 0 : 1;
        }
        """
}
