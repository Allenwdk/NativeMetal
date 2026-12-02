// SPDX-License-Identifier: MIT
#pragma once

#include <cstddef>
#include <cstdint>

namespace uke_wallpaper {

struct PixelPhases {
    uint64_t x[2]{};
    uint64_t y[2]{};
};

inline bool changed(const uint8_t *a, const uint8_t *b) {
    for (unsigned channel = 0; channel < 3; ++channel) {
        const int delta = int(a[channel]) - int(b[channel]);
        if (delta < -3 || delta > 3) return true;
    }
    return false;
}

inline PixelPhases measure_bgra(const uint8_t *pixels, size_t width, size_t height, size_t stride) {
    PixelPhases result;
    for (size_t y = 1; y < height; ++y) {
        const uint8_t *row = pixels + y * stride;
        const uint8_t *above = row - stride;
        for (size_t x = 1; x < width; ++x) {
            const uint8_t *pixel = row + x * 4;
            result.x[x & 1u] += changed(pixel, pixel - 4);
            result.y[y & 1u] += changed(pixel, above + x * 4);
        }
    }
    return result;
}

} // namespace uke_wallpaper
