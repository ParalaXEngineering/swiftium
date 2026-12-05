#ifndef SWIFTIUM_OCCT_H
#define SWIFTIUM_OCCT_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

/* Contiguous triangle-index range; negative RGB means the body's fallback colour. RGB is sRGB. */
typedef struct SwiftiumOCCTMaterialRange {
    uint32_t firstIndex, indexCount;
    float red, green, blue, alpha;
} SwiftiumOCCTMaterialRange;
typedef struct SwiftiumOCCTMesh SwiftiumOCCTMesh;
typedef struct SwiftiumOCCTCancellation SwiftiumOCCTCancellation;
SwiftiumOCCTCancellation *swiftium_occt_cancellation_create(void);
int swiftium_occt_is_cancelled(const SwiftiumOCCTCancellation *token);
void swiftium_occt_cancel(SwiftiumOCCTCancellation *token);
void swiftium_occt_cancellation_free(SwiftiumOCCTCancellation *token);
/* All coordinates are millimetres. Returned buffers live until mesh_free. */
SwiftiumOCCTMesh *swiftium_occt_read_step(const uint8_t *bytes, size_t length,
    double deflection_mm, size_t maximum_triangles, SwiftiumOCCTCancellation *token,
    char *error, size_t error_capacity);
const double *swiftium_occt_positions(const SwiftiumOCCTMesh *mesh);
const double *swiftium_occt_normals(const SwiftiumOCCTMesh *mesh);
const uint32_t *swiftium_occt_indices(const SwiftiumOCCTMesh *mesh);
size_t swiftium_occt_vertex_count(const SwiftiumOCCTMesh *mesh);
size_t swiftium_occt_index_count(const SwiftiumOCCTMesh *mesh);
size_t swiftium_occt_missing_face_count(const SwiftiumOCCTMesh *mesh);
size_t swiftium_occt_degenerate_face_count(const SwiftiumOCCTMesh *mesh);
size_t swiftium_occt_invalid_face_count(const SwiftiumOCCTMesh *mesh);
size_t swiftium_occt_repaired_face_count(const SwiftiumOCCTMesh *mesh);
double swiftium_occt_missing_face_area(const SwiftiumOCCTMesh *mesh);
const SwiftiumOCCTMaterialRange *swiftium_occt_materials(const SwiftiumOCCTMesh *mesh);
size_t swiftium_occt_material_count(const SwiftiumOCCTMesh *mesh);
size_t swiftium_occt_unsupported_style_count(const SwiftiumOCCTMesh *mesh);
void swiftium_occt_mesh_free(SwiftiumOCCTMesh *mesh);

/* Whole-board STEP writing (millimetres). A prism is its rings' points (x, y pairs back to back) extruded from low to high Z;
   the first ring is the outline, every further ring a hole through it. Rings are counter-clockwise. */
typedef struct SwiftiumOCCTPrism {
    const double *points;
    const size_t *ring_sizes;
    size_t ring_count;
    double low, high;
} SwiftiumOCCTPrism;
typedef struct SwiftiumOCCTModel { const uint8_t *bytes; size_t length; } SwiftiumOCCTModel;
/* One placed component body: `model` indexes the models (-1: none), placed with `transform` (row-major 3x4: rotation and
   millimetre translation); `envelope` (ring_count 0: none) is used when there is no model or it cannot be read. */
typedef struct SwiftiumOCCTPart {
    const char *name;
    long model;
    double transform[12];
    SwiftiumOCCTPrism envelope;
    float red, green, blue;
} SwiftiumOCCTPart;
/* An AP214 STEP file: one assembly named `board_name` holding the board (`board` minus `holes`, each x1, y1, x2, y2,
   diameter: a round hole when both ends coincide, else a slot) and the parts. `status[i]` receives 1 (model placed),
   2 (envelope extruded) or 0 (skipped). Returns malloc'd bytes (free with swiftium_occt_free) or NULL with `error`. */
uint8_t *swiftium_occt_write_board_step(const char *board_name, SwiftiumOCCTPrism board, float board_red, float board_green,
    float board_blue, const double *holes, size_t hole_count, const SwiftiumOCCTModel *models, size_t model_count,
    const SwiftiumOCCTPart *parts, size_t part_count, uint8_t *status, size_t *length, SwiftiumOCCTCancellation *token,
    char *error, size_t error_capacity);
void swiftium_occt_free(void *pointer);
/* The located top-level parts of a STEP file (the components of each free assembly, else each free shape): writes up to
   `capacity` boxes (minX, minY, minZ, maxX, maxY, maxZ in millimetres) and returns the part count, or -1 with `error`. */
long swiftium_occt_step_part_boxes(const uint8_t *bytes, size_t length, double *boxes, size_t capacity,
    char *error, size_t error_capacity);
#ifdef __cplusplus
}
#endif
#endif
