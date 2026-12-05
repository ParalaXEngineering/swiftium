#include "SwiftiumClipper.h"
#include "clipper2/clipper.engine.h"
#include "clipper2/clipper.offset.h"
#include <cmath>
#include <cstdlib>
#include <cstring>
using namespace Clipper2Lib;

// False when a coordinate is outside Clipper2's supported range (MIN_COORD...MAX_COORD).
static bool paths(const int64_t *xy, const uint32_t *counts, size_t rings, Paths64 &result) {
    result.reserve(rings);
    size_t offset = 0;
    for (size_t r = 0; r < rings; ++r) {
        Path64 path;
        path.reserve(counts[r]);
        for (uint32_t i = 0; i < counts[r]; ++i, ++offset) {
            const int64_t x = xy[2 * offset], y = xy[2 * offset + 1];
            if (x < MIN_COORD || x > MAX_COORD || y < MIN_COORD || y > MAX_COORD) return false;
            path.emplace_back(x, y);
        }
        result.push_back(std::move(path));
    }
    return true;
}

// Each outer, then its holes, then the islands inside those holes.
static void emit(const PolyPath64 &outer, std::vector<const Path64 *> &rings, std::vector<uint8_t> &holes) {
    rings.push_back(&outer.Polygon()); holes.push_back(0);
    for (const auto &hole : outer) { rings.push_back(&hole->Polygon()); holes.push_back(1); }
    for (const auto &hole : outer) for (const auto &island : *hole) emit(*island, rings, holes);
}

// Copies rings (and hole flags when out_holes is set) into malloc'd arrays; 0 when an allocation fails.
static int pack(const std::vector<const Path64 *> &rings, const std::vector<uint8_t> *holes,
                int64_t **out_xy, uint32_t **out_counts, uint8_t **out_holes, size_t *out_rings) {
    size_t points = 0;
    for (auto ring : rings) points += ring->size();
    auto xy = static_cast<int64_t *>(std::malloc(std::max<size_t>(1, points * 2 * sizeof(int64_t))));
    auto counts = static_cast<uint32_t *>(std::malloc(std::max<size_t>(1, rings.size() * sizeof(uint32_t))));
    uint8_t *flags = out_holes ? static_cast<uint8_t *>(std::malloc(std::max<size_t>(1, rings.size()))) : nullptr;
    if (!xy || !counts || (out_holes && !flags)) { std::free(xy); std::free(counts); std::free(flags); return 0; }
    size_t offset = 0;
    for (size_t r = 0; r < rings.size(); ++r) {
        counts[r] = static_cast<uint32_t>(rings[r]->size());
        if (flags) flags[r] = (*holes)[r];
        for (const auto &p : *rings[r]) { xy[offset++] = p.x; xy[offset++] = p.y; }
    }
    *out_xy = xy; *out_counts = counts; if (out_holes) *out_holes = flags; *out_rings = rings.size();
    return 1;
}

extern "C" int swiftium_clipper_boolean(int op, int fill,
                                        const int64_t *subject_xy, const uint32_t *subject_counts, size_t subject_rings,
                                        const int64_t *clip_xy, const uint32_t *clip_counts, size_t clip_rings,
                                        int64_t **out_xy, uint32_t **out_counts, uint8_t **out_holes, size_t *out_rings) {
    *out_xy = nullptr; *out_counts = nullptr; *out_holes = nullptr; *out_rings = 0;
    if (op < 0 || op > 3) return 0;
    try {
        Paths64 subject, clip;
        if (!paths(subject_xy, subject_counts, subject_rings, subject) || !paths(clip_xy, clip_counts, clip_rings, clip)) return 0;
        Clipper64 clipper;
        clipper.AddSubject(subject);
        if (!clip.empty()) clipper.AddClip(clip);
        const ClipType types[] = {ClipType::Intersection, ClipType::Union, ClipType::Difference, ClipType::Xor};
        const FillRule rule = (fill & 1) == 0 ? FillRule::EvenOdd : FillRule::NonZero;
        std::vector<const Path64 *> rings;
        std::vector<uint8_t> holes;
        if (fill & 2) {
            // Flat output, no PolyTree: outers positive, holes negative, holes not placed after their outers.
            Paths64 solution;
            if (!clipper.Execute(types[op], rule, solution)) return 0;
            for (const auto &p : solution) { rings.push_back(&p); holes.push_back(IsPositive(p) ? 0 : 1); }
            return pack(rings, &holes, out_xy, out_counts, out_holes, out_rings);
        }
        PolyTree64 tree;
        if (!clipper.Execute(types[op], rule, tree)) return 0;
        for (const auto &outer : tree) emit(*outer, rings, holes);
        return pack(rings, &holes, out_xy, out_counts, out_holes, out_rings);
    } catch (...) { return 0; }
}

extern "C" int swiftium_clipper_offset(int end, double delta, double arc_tolerance,
                                       const int64_t *xy, const uint32_t *counts, size_t rings,
                                       int64_t **out_xy, uint32_t **out_counts, size_t *out_rings) {
    *out_xy = nullptr; *out_counts = nullptr; *out_rings = 0;
    if (end < 0 || end > 2 || !std::isfinite(delta) || !std::isfinite(arc_tolerance) || std::fabs(delta) > MAX_COORD) return 0;
    try {
        Paths64 input;
        if (!paths(xy, counts, rings, input)) return 0;
        // A tolerance far below |delta| makes Clipper's steps per turn overflow (clipper.offset.cpp DoRound); 0 keeps its default.
        if (arc_tolerance > 0) arc_tolerance = std::max(arc_tolerance, std::fabs(delta) * 1e-6);
        ClipperOffset offset(2.0, arc_tolerance);
        const EndType ends[] = {EndType::Polygon, EndType::Round, EndType::Butt};
        offset.AddPaths(input, JoinType::Round, ends[end]);
        Paths64 solution;
        offset.Execute(delta, solution);
        if (offset.ErrorCode()) return 0;
        std::vector<const Path64 *> out;
        out.reserve(solution.size());
        for (const auto &p : solution) out.push_back(&p);
        return pack(out, nullptr, out_xy, out_counts, nullptr, out_rings);
    } catch (...) { return 0; }
}
extern "C" void swiftium_clipper_free(void *pointer) { std::free(pointer); }
