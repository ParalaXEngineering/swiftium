#ifndef SWIFTIUM_EARCUT_H
#define SWIFTIUM_EARCUT_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
// Returns allocated indices (caller frees), or NULL on failure.
uint32_t *swiftium_earcut(const double *xy, const uint32_t *counts, size_t ring_count, size_t *index_count);
void swiftium_earcut_free(uint32_t *indices);
#ifdef __cplusplus
}
#endif
#endif
