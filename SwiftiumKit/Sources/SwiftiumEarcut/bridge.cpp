#include "SwiftiumEarcut.h"
#include "earcut.hpp"
#include <array>
#include <cstdlib>
#include <cstring>
#include <cmath>
extern "C" uint32_t *swiftium_earcut(const double *xy, const uint32_t *counts, size_t ring_count, size_t *index_count) {
    *index_count = 0;
    try {
        std::vector<std::vector<std::array<double, 2>>> rings;
        size_t offset = 0;
        for (size_t r = 0; r < ring_count; ++r) {
            if (counts[r] < 3) return nullptr;
            rings.emplace_back();
            rings.back().reserve(counts[r]);
            for (size_t i = 0; i < counts[r]; ++i, ++offset) {
                if (!std::isfinite(xy[2*offset]) || !std::isfinite(xy[2*offset+1])) return nullptr;
                rings.back().push_back({xy[2*offset], xy[2*offset+1]});
            }
        }
        auto indices = mapbox::earcut<uint32_t>(rings);
        if (indices.empty()) return nullptr;
        auto result = static_cast<uint32_t *>(std::malloc(indices.size() * sizeof(uint32_t)));
        if (!result) return nullptr;
        std::memcpy(result, indices.data(), indices.size() * sizeof(uint32_t));
        *index_count = indices.size();
        return result;
    } catch (...) { return nullptr; }
}
extern "C" void swiftium_earcut_free(uint32_t *indices) { std::free(indices); }
