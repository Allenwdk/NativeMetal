// SPDX-License-Identifier: MIT
// Header-only helpers for two-plane YCbCr IOSurface format lookup and compute parameter packing.
#pragma once

#include <stddef.h>
#include <stdint.h>

enum NMV2YCbCrMatrix : uint8_t {
    NM_YCBCR_MATRIX_BT601 = 0u,
    NM_YCBCR_MATRIX_BT709 = 1u,
    NM_YCBCR_MATRIX_BT2020 = 2u,
};

struct NMV2YCbCrFormatSpec {
    uint8_t bits;        // 8 or 10
    uint8_t subsampling; // 0 = 4:2:0, 1 = 4:2:2, 2 = 4:4:4
    uint8_t outputMode;  // 0 = Converted, 1 = sRGB, 2 = Codes, 3 = XR, 4 = PQ, 5 = HLG
    bool packed10;
};

// Exact 64-byte constant buffer layout expected by shaders/ycbcr_convert.metal.
struct NMV2YCbCrParams {
    uint32_t width;
    uint32_t height;
    uint32_t luma_offset;
    uint32_t luma_row_bytes;
    uint32_t chroma_offset;
    uint32_t chroma_row_bytes;
    uint32_t chroma_w;
    uint32_t chroma_h;
    uint32_t flags;
    int32_t kb_r;
    int32_t kr_r;
    int32_t kb_g;
    int32_t kr_g;
    int32_t kb_b;
    int32_t kr_b;
    uint32_t _pad;
};
static_assert(sizeof(NMV2YCbCrParams) == 64u, "YCbCrParams must match 64-byte Metal struct");

static inline bool nm_v2_lookup_ycbcr_format(uint64_t rawMtlFmt,
                                             uint32_t surfFourCC,
                                             size_t planeCount,
                                             size_t plane,
                                             NMV2YCbCrFormatSpec *outSpec) {
    if (planeCount != 2u || plane != 0u) return false;
    NMV2YCbCrFormatSpec spec{};
    switch (rawMtlFmt) {
        case 0ULL: // MTLPixelFormatInvalid: infer only for standard 2-plane 420 YCbCr IOSurfaces
            if (surfFourCC == 0x34323076u /* '420v' */ || surfFourCC == 0x34323066u /* '420f' */) {
                spec = {8u, 0u, 0u, false};
                break;
            }
            if (surfFourCC == 0x78343230u /* 'x420' */ || surfFourCC == 0x78663230u /* 'xf20' */) {
                spec = {10u, 0u, 0u, false};
                break;
            }
            return false;

        // Converted 2-plane (500..510, excluding 1-plane 501, 504)
        case 500ULL: spec = {8u, 0u, 0u, false}; break;
        case 502ULL: spec = {8u, 1u, 0u, false}; break;
        case 503ULL: spec = {8u, 2u, 0u, false}; break;
        case 505ULL: spec = {10u, 0u, 0u, false}; break;
        case 506ULL: spec = {10u, 1u, 0u, false}; break;
        case 507ULL: spec = {10u, 2u, 0u, false}; break;
        case 508ULL: spec = {10u, 0u, 0u, true}; break;
        case 509ULL: spec = {10u, 1u, 0u, true}; break;
        case 510ULL: spec = {10u, 2u, 0u, true}; break;

        // sRGB 2-plane (520..530, excluding 1-plane 521, 524)
        case 520ULL: spec = {8u, 0u, 1u, false}; break;
        case 522ULL: spec = {8u, 1u, 1u, false}; break;
        case 523ULL: spec = {8u, 2u, 1u, false}; break;
        case 525ULL: spec = {10u, 0u, 1u, false}; break;
        case 526ULL: spec = {10u, 1u, 1u, false}; break;
        case 527ULL: spec = {10u, 2u, 1u, false}; break;
        case 528ULL: spec = {10u, 0u, 1u, true}; break;
        case 529ULL: spec = {10u, 1u, 1u, true}; break;
        case 530ULL: spec = {10u, 2u, 1u, true}; break;

        // Raw codes RGB*_2P (540..548)
        case 540ULL: spec = {8u, 0u, 2u, false}; break;
        case 541ULL: spec = {8u, 1u, 2u, false}; break;
        case 542ULL: spec = {8u, 2u, 2u, false}; break;
        case 543ULL: spec = {10u, 0u, 2u, false}; break;
        case 544ULL: spec = {10u, 1u, 2u, false}; break;
        case 545ULL: spec = {10u, 2u, 2u, false}; break;
        case 546ULL: spec = {10u, 0u, 2u, true}; break;
        case 547ULL: spec = {10u, 1u, 2u, true}; break;
        case 548ULL: spec = {10u, 2u, 2u, true}; break;

        // 10-bit PQ 2-plane (564..569)
        case 564ULL: spec = {10u, 0u, 4u, false}; break;
        case 565ULL: spec = {10u, 1u, 4u, false}; break;
        case 566ULL: spec = {10u, 2u, 4u, false}; break;
        case 567ULL: spec = {10u, 0u, 4u, true}; break;
        case 568ULL: spec = {10u, 1u, 4u, true}; break;
        case 569ULL: spec = {10u, 2u, 4u, true}; break;

        // 10-bit ExtendedRange 2-plane (591..596)
        case 591ULL: spec = {10u, 0u, 3u, false}; break;
        case 592ULL: spec = {10u, 1u, 3u, false}; break;
        case 593ULL: spec = {10u, 2u, 3u, false}; break;
        case 594ULL: spec = {10u, 0u, 3u, true}; break;
        case 595ULL: spec = {10u, 1u, 3u, true}; break;
        case 596ULL: spec = {10u, 2u, 3u, true}; break;

        // 10-bit HLG 2-plane (608..613)
        case 608ULL: spec = {10u, 0u, 5u, false}; break;
        case 609ULL: spec = {10u, 1u, 5u, false}; break;
        case 610ULL: spec = {10u, 2u, 5u, false}; break;
        case 611ULL: spec = {10u, 0u, 5u, true}; break;
        case 612ULL: spec = {10u, 1u, 5u, true}; break;
        case 613ULL: spec = {10u, 2u, 5u, true}; break;

        default:
            return false;
    }
    if (outSpec) *outSpec = spec;
    return true;
}

static inline uint64_t nm_v2_ycbcr_backing_mtl_format(const NMV2YCbCrFormatSpec &spec) {
    // 115 = MTLPixelFormatRGBA16Float, 90 = MTLPixelFormatRGB10A2Unorm, 70 = MTLPixelFormatRGBA8Unorm
    if (spec.outputMode >= 3u) return 115ULL;
    if (spec.outputMode == 1u || spec.bits > 8u) return 90ULL;
    return 70ULL;
}

static inline bool nm_v2_ycbcr_is_full_range(uint32_t surfFourCC) {
    switch (surfFourCC) {
        case 0x34323066u: // '420f'
        case 0x34323266u: // '422f'
        case 0x34343466u: // '444f'
        case 0x78663230u: // 'xf20'
        case 0x78663232u: // 'xf22'
        case 0x78663434u: // 'xf44'
        case 0x70663230u: // 'pf20'
        case 0x70663232u: // 'pf22'
        case 0x70663434u: // 'pf44'
        case 0x26663230u: // '&f20'
        case 0x26663232u: // '&f22'
        case 0x26663434u: // '&f44'
            return true;
        default:
            return false;
    }
}

static inline void nm_v2_ycbcr_coefficients(bool fullRange, NMV2YCbCrMatrix matrix, int32_t out[6]) {
    if (!out) return;
    if (!fullRange) {
        switch (matrix) {
            case NM_YCBCR_MATRIX_BT709:
                out[0] = -1; out[1] = 14743; out[2] = -1753; out[3] = -4383; out[4] = 17373; out[5] = 1;
                return;
            case NM_YCBCR_MATRIX_BT2020:
                out[0] = 0; out[1] = 13806; out[2] = -1540; out[3] = -5349; out[4] = 17614; out[5] = -1;
                return;
            case NM_YCBCR_MATRIX_BT601:
            default:
                out[0] = -9; out[1] = 13123; out[2] = -3218; out[3] = -6686; out[4] = 16591; out[5] = 9;
                return;
        }
    }
    switch (matrix) {
        case NM_YCBCR_MATRIX_BT709:
            out[0] = -1; out[1] = 12900; out[2] = -1534; out[3] = -3835; out[4] = 15201; out[5] = 1;
            return;
        case NM_YCBCR_MATRIX_BT2020:
            out[0] = 0; out[1] = 12080; out[2] = -1348; out[3] = -4680; out[4] = 15412; out[5] = -1;
            return;
        case NM_YCBCR_MATRIX_BT601:
        default:
            out[0] = -8; out[1] = 11483; out[2] = -2816; out[3] = -5850; out[4] = 14518; out[5] = 8;
            return;
    }
}

static inline bool nm_v2_ycbcr_row_used_bytes(uint64_t codes, uint32_t bitsMode, uint64_t *outBytes) {
    if (!outBytes) return false;
    switch (bitsMode) {
        case 0u:
            *outBytes = codes;
            return true;
        case 1u:
            if (codes > UINT64_MAX / 2ULL) return false;
            *outBytes = codes * 2ULL;
            return true;
        case 2u: {
            if (codes > UINT64_MAX - 2ULL) return false;
            const uint64_t words = (codes + 2ULL) / 3ULL;
            if (words > UINT64_MAX / 4ULL) return false;
            *outBytes = words * 4ULL;
            return true;
        }
        default:
            return false;
    }
}

static inline bool nm_v2_ycbcr_check_plane_bounds(uint64_t offset,
                                                  uint64_t rowBytes,
                                                  uint64_t rows,
                                                  uint64_t usedRowBytes,
                                                  uint64_t bufferLen) {
    if (rows == 0ULL || usedRowBytes == 0ULL || rowBytes < usedRowBytes) return false;
    if ((rows - 1ULL) > UINT64_MAX / rowBytes) return false;
    const uint64_t prevRows = (rows - 1ULL) * rowBytes;
    if (prevRows > UINT64_MAX - usedRowBytes) return false;
    const uint64_t body = prevRows + usedRowBytes;
    if (offset > UINT64_MAX - body) return false;
    const uint64_t span = offset + body;
    if (span > UINT64_MAX - 3ULL) return false;
    // ycbcr_convert.metal loads aligned/straddling 32-bit uint words up to `ceil4(span)`.
    const uint64_t alignedEnd = (span + 3ULL) & ~3ULL;
    return alignedEnd <= bufferLen;
}

static inline bool nm_v2_ycbcr_build_params(const NMV2YCbCrFormatSpec &spec,
                                            uint64_t width,
                                            uint64_t height,
                                            uint64_t lumaOffset,
                                            uint64_t lumaRowBytes,
                                            uint64_t chromaOffset,
                                            uint64_t chromaRowBytes,
                                            uint64_t bufferLen,
                                            bool fullRange,
                                            NMV2YCbCrMatrix matrix,
                                            NMV2YCbCrParams *outParams) {
    if (!outParams || width == 0ULL || height == 0ULL ||
        width > UINT32_MAX || height > UINT32_MAX) {
        return false;
    }
    uint32_t bitsMode = 0u;
    if (spec.bits == 8u && !spec.packed10) bitsMode = 0u;
    else if (spec.bits == 10u && !spec.packed10) bitsMode = 1u;
    else if (spec.bits == 10u && spec.packed10) bitsMode = 2u;
    else return false;

    if (spec.subsampling > 2u || spec.outputMode > 5u) return false;
    const uint64_t chromaW = (spec.subsampling <= 1u) ? ((width + 1ULL) / 2ULL) : width;
    const uint64_t chromaH = (spec.subsampling == 0u) ? ((height + 1ULL) / 2ULL) : height;
    if (chromaW == 0ULL || chromaH == 0ULL || chromaW > UINT32_MAX || chromaH > UINT32_MAX) {
        return false;
    }

    uint64_t lumaUsed = 0ULL;
    uint64_t chromaUsed = 0ULL;
    if (!nm_v2_ycbcr_row_used_bytes(width, bitsMode, &lumaUsed)) return false;
    if (chromaW > UINT64_MAX / 2ULL) return false;
    if (!nm_v2_ycbcr_row_used_bytes(chromaW * 2ULL, bitsMode, &chromaUsed)) return false;

    if (!nm_v2_ycbcr_check_plane_bounds(lumaOffset, lumaRowBytes, height, lumaUsed, bufferLen)) {
        return false;
    }
    if (!nm_v2_ycbcr_check_plane_bounds(chromaOffset, chromaRowBytes, chromaH, chromaUsed, bufferLen)) {
        return false;
    }
    if (lumaOffset > UINT32_MAX || lumaRowBytes > UINT32_MAX ||
        chromaOffset > UINT32_MAX || chromaRowBytes > UINT32_MAX) {
        return false;
    }

    int32_t coeffs[6]{};
    nm_v2_ycbcr_coefficients(fullRange, matrix, coeffs);

    NMV2YCbCrParams p{};
    p.width = (uint32_t)width;
    p.height = (uint32_t)height;
    p.luma_offset = (uint32_t)lumaOffset;
    p.luma_row_bytes = (uint32_t)lumaRowBytes;
    p.chroma_offset = (uint32_t)chromaOffset;
    p.chroma_row_bytes = (uint32_t)chromaRowBytes;
    p.chroma_w = (uint32_t)chromaW;
    p.chroma_h = (uint32_t)chromaH;
    p.flags = bitsMode | ((uint32_t)spec.subsampling << 2u) |
              ((fullRange ? 1u : 0u) << 4u) | ((uint32_t)spec.outputMode << 5u);
    p.kb_r = coeffs[0];
    p.kr_r = coeffs[1];
    p.kb_g = coeffs[2];
    p.kr_g = coeffs[3];
    p.kb_b = coeffs[4];
    p.kr_b = coeffs[5];
    p._pad = 0u;
    *outParams = p;
    return true;
}
