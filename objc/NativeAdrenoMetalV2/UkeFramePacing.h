// SPDX-License-Identifier: MIT
#pragma once
#include <cmath>
#include <cstring>

namespace uke_frame_pacing {
// QuartzCore 24A446 method encodings, including the bool at byte 24.
inline bool supported(const char *wake, const char *begin) {
    return wake && begin && !std::strcmp(wake, "d16@0:8") &&
           !std::strcmp(begin, "v28@0:8^v16B24");
}

// Same scheduling rule as AdrenoMetal's FramePacing.h, in host seconds.
inline double nextWakeup(double grid, double now, double began, double refresh) {
    if (!std::isfinite(grid) || !std::isfinite(now) || !std::isfinite(began) ||
        !std::isfinite(refresh) || grid <= 0 || began <= 0 || refresh <= 0 ||
        now < began || now - began > 1.0) return grid;
    const double due = began + refresh - 0.0005;
    const double ahead = began + 1.25 * refresh + 0.001;
    if (now < due) return due < grid ? due : grid;
    return now > ahead ? now : ahead;
}
} // namespace uke_frame_pacing
