// SPDX-License-Identifier: MIT
#include "../NativeAdrenoMetalV2/UkeFramePacing.h"
#include <cassert>
#include <cstdio>
#include <limits>

int main() {
    using uke_frame_pacing::nextWakeup;
    using uke_frame_pacing::supported;
    assert(supported("d16@0:8", "v28@0:8^v16B24"));
    assert(!supported("d16@0:8", "Q32@0:8^v16Q24"));
    assert(!supported("f16@0:8", "v28@0:8^v16B24"));
    assert(!supported(nullptr, "v28@0:8^v16B24"));
    constexpr double hz = 1.0 / 120;
    assert(nextWakeup(100.0167, 100.002, 100, hz) < 100.009);
    assert(nextWakeup(100.006, 100.002, 100, hz) == 100.006);
    assert(nextWakeup(100.025, 100.014, 100, hz) == 100.014);
    assert(nextWakeup(100.025, 100.014, 100.013, hz) > 100.020);
    assert(nextWakeup(102, 101.1, 100, hz) == 102);
    assert(nextWakeup(101, 100, 0, hz) == 101);
    assert(nextWakeup(101, 100, 100, std::numeric_limits<double>::quiet_NaN()) == 101);
    std::puts("PASS: 24A446 pacing ABI, separate display timing and idle fallback");
}
