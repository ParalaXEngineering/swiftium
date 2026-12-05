#ifndef SWIFTIUM_CLIPPER_H
#define SWIFTIUM_CLIPPER_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
// op: 0 intersection, 1 union, 2 difference, 3 xor. fill: 0 even-odd, 1 non-zero.
// Rings are flat x,y Int64 pairs with per-ring point counts; returns 0 when a coordinate is outside Clipper2's range
// (|v| > INT64_MAX >> 2) or the operation fails. On success returns 1 and allocates the result
// (free all three with swiftium_clipper_free), the PolyTree flattened: each outer ring is followed by its holes, then
// the islands inside those holes as outers again, recursively; hole flags are 1 for holes. fill | 2: Clipper's flat
// output instead of the PolyTree (outers positive, holes negative, in Clipper's order; hole flags still set).
int swiftium_clipper_boolean(int op, int fill,
                             const int64_t *subject_xy, const uint32_t *subject_counts, size_t subject_rings,
                             const int64_t *clip_xy, const uint32_t *clip_counts, size_t clip_rings,
                             int64_t **out_xy, uint32_t **out_counts, uint8_t **out_holes, size_t *out_rings);
// Offsets by delta ticks with round joins. end: 0 closed polygons, 1 open paths with round ends, 2 open paths with
// butt ends. arc_tolerance: Clipper2's max chord deviation in ticks (0 or less: its default, |delta| / 500).
// Same range check and allocation as swiftium_clipper_boolean (free both with swiftium_clipper_free); 0 also when end
// is out of range or delta is not finite. Output rings are oriented (read them non-zero); no hole flags.
int swiftium_clipper_offset(int end, double delta, double arc_tolerance,
                            const int64_t *xy, const uint32_t *counts, size_t rings,
                            int64_t **out_xy, uint32_t **out_counts, size_t *out_rings);
void swiftium_clipper_free(void *pointer);
#ifdef __cplusplus
}
#endif
#endif
