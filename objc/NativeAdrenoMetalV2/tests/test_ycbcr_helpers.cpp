// SPDX-License-Identifier: MIT
// Host unit tests for two-plane YCbCr format lookup, backing selection, coefficients, and bounds validation.
#include "../nm_v2_ycbcr_helpers.h"

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <initializer_list>

namespace {

constexpr uint32_t kFourCC_420v = 0x34323076u;
constexpr uint32_t kFourCC_420f = 0x34323066u;
constexpr uint32_t kFourCC_x420 = 0x78343230u;
constexpr uint32_t kFourCC_xf20 = 0x78663230u;
constexpr uint32_t kFourCC_BGRA = 0x42475241u;

void test_format_lookup_and_rejections() {
    NMV2YCbCrFormatSpec spec{};

    // Invalid (0) inferred only for plane=0 on 2-plane 420v/420f/x420/xf20
    assert(nm_v2_lookup_ycbcr_format(0ULL, kFourCC_420v, 2, 0, &spec));
    assert(spec.bits == 8 && spec.subsampling == 0 && spec.outputMode == 0 && !spec.packed10);
    assert(nm_v2_lookup_ycbcr_format(0ULL, kFourCC_420f, 2, 0, &spec));
    assert(spec.bits == 8 && spec.subsampling == 0 && spec.outputMode == 0 && !spec.packed10);
    assert(nm_v2_lookup_ycbcr_format(0ULL, kFourCC_x420, 2, 0, &spec));
    assert(spec.bits == 10 && spec.subsampling == 0 && spec.outputMode == 0 && !spec.packed10);
    assert(nm_v2_lookup_ycbcr_format(0ULL, kFourCC_xf20, 2, 0, &spec));
    assert(spec.bits == 10 && spec.subsampling == 0 && spec.outputMode == 0 && !spec.packed10);

    // Invalid (0) on non-420 YCbCr IOSurfaces or non-zero plane/planeCount != 2 rejected
    assert(!nm_v2_lookup_ycbcr_format(0ULL, kFourCC_BGRA, 2, 0, &spec));
    assert(!nm_v2_lookup_ycbcr_format(0ULL, kFourCC_420v, 2, 1, &spec));
    assert(!nm_v2_lookup_ycbcr_format(0ULL, kFourCC_420v, 1, 0, &spec));
    assert(!nm_v2_lookup_ycbcr_format(0ULL, kFourCC_420v, 0, 0, &spec));

    // Single-plane QuartzCore shader-fallback formats MUST NOT be intercepted
    for (uint64_t fmt : {10ULL, 20ULL, 30ULL, 60ULL, 70ULL, 80ULL, 115ULL}) {
        assert(!nm_v2_lookup_ycbcr_format(fmt, kFourCC_420v, 2, 0, &spec));
        assert(!nm_v2_lookup_ycbcr_format(fmt, kFourCC_420v, 2, 1, &spec));
    }

    // 1-plane YCbCr formats (501, 504, 521, 524, 560, 562, 563, 590) and 12-bit formats rejected
    for (uint64_t fmt : {501ULL, 504ULL, 521ULL, 524ULL, 560ULL, 562ULL, 563ULL, 590ULL,
                         570ULL, 576ULL, 580ULL, 585ULL, 597ULL, 602ULL, 615ULL, 620ULL}) {
        assert(!nm_v2_lookup_ycbcr_format(fmt, kFourCC_420v, 2, 0, &spec));
    }

    // All valid 2-plane Apple private YCbCr / RGB*_2P formats (500..613)
    struct Expected {
        uint64_t mtlFmt;
        uint8_t bits;
        uint8_t sub;
        uint8_t mode;
        bool packed;
        uint64_t backingFmt;
    };
    const Expected cases[] = {
        {500, 8, 0, 0, false, 70}, {502, 8, 1, 0, false, 70}, {503, 8, 2, 0, false, 70},
        {505, 10, 0, 0, false, 90}, {506, 10, 1, 0, false, 90}, {507, 10, 2, 0, false, 90},
        {508, 10, 0, 0, true, 90}, {509, 10, 1, 0, true, 90}, {510, 10, 2, 0, true, 90},
        {520, 8, 0, 1, false, 90}, {522, 8, 1, 1, false, 90}, {523, 8, 2, 1, false, 90},
        {525, 10, 0, 1, false, 90}, {526, 10, 1, 1, false, 90}, {527, 10, 2, 1, false, 90},
        {528, 10, 0, 1, true, 90}, {529, 10, 1, 1, true, 90}, {530, 10, 2, 1, true, 90},
        {540, 8, 0, 2, false, 70}, {541, 8, 1, 2, false, 70}, {542, 8, 2, 2, false, 70},
        {543, 10, 0, 2, false, 90}, {544, 10, 1, 2, false, 90}, {545, 10, 2, 2, false, 90},
        {546, 10, 0, 2, true, 90}, {547, 10, 1, 2, true, 90}, {548, 10, 2, 2, true, 90},
        {564, 10, 0, 4, false, 115}, {565, 10, 1, 4, false, 115}, {566, 10, 2, 4, false, 115},
        {567, 10, 0, 4, true, 115}, {568, 10, 1, 4, true, 115}, {569, 10, 2, 4, true, 115},
        {591, 10, 0, 3, false, 115}, {592, 10, 1, 3, false, 115}, {593, 10, 2, 3, false, 115},
        {594, 10, 0, 3, true, 115}, {595, 10, 1, 3, true, 115}, {596, 10, 2, 3, true, 115},
        {608, 10, 0, 5, false, 115}, {609, 10, 1, 5, false, 115}, {610, 10, 2, 5, false, 115},
        {611, 10, 0, 5, true, 115}, {612, 10, 1, 5, true, 115}, {613, 10, 2, 5, true, 115},
    };
    for (const auto &c : cases) {
        assert(nm_v2_lookup_ycbcr_format(c.mtlFmt, kFourCC_420v, 2, 0, &spec));
        assert(spec.bits == c.bits && spec.subsampling == c.sub &&
               spec.outputMode == c.mode && spec.packed10 == c.packed);
        assert(nm_v2_ycbcr_backing_mtl_format(spec) == c.backingFmt);
        assert(!nm_v2_lookup_ycbcr_format(c.mtlFmt, kFourCC_420v, 2, 1, &spec));
        assert(!nm_v2_lookup_ycbcr_format(c.mtlFmt, kFourCC_420v, 1, 0, &spec));
    }
    std::printf("[PASS] YCbCr format lookup (45 2-plane formats + rejections + backing selection)\n");
}

void test_coefficients_and_ranges() {
    assert(!nm_v2_ycbcr_is_full_range(kFourCC_420v));
    assert(!nm_v2_ycbcr_is_full_range(kFourCC_x420));
    assert(nm_v2_ycbcr_is_full_range(kFourCC_420f));
    assert(nm_v2_ycbcr_is_full_range(kFourCC_xf20));
    assert(nm_v2_ycbcr_is_full_range(0x70663230u /* 'pf20' */));
    assert(nm_v2_ycbcr_is_full_range(0x26663434u /* '&f44' */));

    int32_t c[6]{};
    const int32_t expected[6][6] = {
        {-9, 13123, -3218, -6686, 16591, 9},   // Video BT601
        {-1, 14743, -1753, -4383, 17373, 1},   // Video BT709
        {0, 13806, -1540, -5349, 17614, -1},   // Video BT2020
        {-8, 11483, -2816, -5850, 14518, 8},   // Full BT601
        {-1, 12900, -1534, -3835, 15201, 1},   // Full BT709
        {0, 12080, -1348, -4680, 15412, -1},   // Full BT2020
    };
    const NMV2YCbCrMatrix mats[3] = {
        NM_YCBCR_MATRIX_BT601, NM_YCBCR_MATRIX_BT709, NM_YCBCR_MATRIX_BT2020};
    for (int full = 0; full <= 1; ++full) {
        for (int mi = 0; mi < 3; ++mi) {
            nm_v2_ycbcr_coefficients(full != 0, mats[mi], c);
            assert(std::memcmp(c, expected[full * 3 + mi], sizeof(c)) == 0);
        }
    }
    std::printf("[PASS] YCbCr ranges and BT.601/709/2020 fixed-point coefficients\n");
}

void test_param_builder_and_bounds() {
    NMV2YCbCrFormatSpec spec{};
    assert(nm_v2_lookup_ycbcr_format(540ULL, kFourCC_420v, 2, 0, &spec));

    // Unaligned 32B stride 1920x1080 4:2:0 8-bit frame with 64-byte head slack
    NMV2YCbCrParams p{};
    const uint64_t lumaOff = 64;
    const uint64_t lumaRow = 1920; // Not 64B-aligned only if tested with e.g. 1952 (multiple of 32)
    const uint64_t chromaOff = lumaOff + lumaRow * 1080ULL;
    const uint64_t bufLen = chromaOff + 1920ULL * 540ULL;
    assert(nm_v2_ycbcr_build_params(spec, 1920, 1080, lumaOff, lumaRow,
                                    chromaOff, 1920, bufLen, false, NM_YCBCR_MATRIX_BT709, &p));
    assert(p.width == 1920u && p.height == 1080u);
    assert(p.chroma_w == 960u && p.chroma_h == 540u);
    assert(p.flags == (0u | (0u << 2u) | (0u << 4u) | (2u << 5u)));
    assert(p.kb_r == -1 && p.kr_r == 14743 && p.kb_b == 17373 && p.kr_b == 1);

    // Odd width/height & unaligned 32B row stride (e.g. 17x15 8-bit 420 -> chroma 9x8, row=32)
    assert(nm_v2_ycbcr_build_params(spec, 17, 15, 3, 32, 3 + 32 * 15, 32,
                                    4 + 32 * 15 + 32 * 7 + 18 + 3, true, NM_YCBCR_MATRIX_BT601, &p));
    assert(p.chroma_w == 9u && p.chroma_h == 8u);
    assert((p.flags & 0x10u) == 0x10u);

    // 1 byte short after 4B ceil rounding on last row must be rejected!
    assert(!nm_v2_ycbcr_build_params(spec, 17, 15, 3, 32, 3 + 32 * 15, 32,
                                     (3 + 32 * 15 + 32 * 7 + 18) - 1, true, NM_YCBCR_MATRIX_BT601, &p));

    // Overflow / undersized row stride must be rejected
    assert(!nm_v2_ycbcr_build_params(spec, 1920, 1080, 0, 1919, 1920 * 1080, 1920,
                                     1920 * 1080 * 2, false, NM_YCBCR_MATRIX_BT709, &p));
    assert(!nm_v2_ycbcr_build_params(spec, 1920, 1080, 0, 1920, UINT64_MAX - 10, 1920,
                                     UINT64_MAX, false, NM_YCBCR_MATRIX_BT709, &p));

    // 10-bit packed row bytes check: width=5 -> ceil(5/3)*4 = 8 bytes
    NMV2YCbCrFormatSpec packedSpec{};
    assert(nm_v2_lookup_ycbcr_format(567ULL, kFourCC_420v, 2, 0, &packedSpec));
    assert(nm_v2_ycbcr_build_params(packedSpec, 5, 4, 0, 8, 32, 8,
                                    32 + 16, false, NM_YCBCR_MATRIX_BT2020, &p));
    assert((p.flags & 3u) == 2u && ((p.flags >> 5u) & 7u) == 4u);
    assert(!nm_v2_ycbcr_build_params(packedSpec, 5, 4, 0, 7, 32, 8,
                                     32 + 16, false, NM_YCBCR_MATRIX_BT2020, &p));

    std::printf("[PASS] YCbCr params builder and strict bounds/overflow checks\n");
}

} // namespace

int main() {
    test_format_lookup_and_rejections();
    test_coefficients_and_ranges();
    test_param_builder_and_bounds();
    std::printf("test_ycbcr_helpers: all passed\n");
    return 0;
}
