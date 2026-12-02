// SPDX-License-Identifier: MIT
#include "../NativeAdrenoMetalV2/UkeWallpaperPixels.h"

#include <cassert>

int main() {
    constexpr size_t width = 8, height = 6, stride = 48;
    uint8_t image[height * stride]{};
    for (size_t y = 0; y < height; ++y) {
        for (size_t x = 0; x < width; ++x) {
            image[y * stride + 4 * x] = uint8_t(16 * (x / 2 + y / 2));
        }
    }
    auto phases = uke_wallpaper::measure_bgra(image, width, height, stride);
    assert(phases.x[0] == 15 && phases.x[1] == 0);
    assert(phases.y[0] == 14 && phases.y[1] == 0);

    for (size_t y = 0; y < height; ++y) {
        for (size_t x = 0; x < width; ++x) {
            image[y * stride + 4 * x] = uint8_t(16 * (x + y));
        }
    }
    phases = uke_wallpaper::measure_bgra(image, width, height, stride);
    assert(phases.x[0] == 15 && phases.x[1] == 20);
    assert(phases.y[0] == 14 && phases.y[1] == 21);
}
