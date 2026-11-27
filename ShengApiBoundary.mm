// ShengApiBoundary.mm - Comprehensive Metal API boundary, YCbCr IOSurface, ColorSpace/EDR,
// private SPI, and rejected/degraded feature exerciser with golden pixel readback.
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <IOSurface/IOSurface.h>
#import <CoreVideo/CoreVideo.h>
#import <ImageIO/ImageIO.h>
#import <CommonCrypto/CommonDigest.h>
#include <mach/mach_time.h>
#include <vector>
#include <math.h>
#include <stdio.h>
#include <string.h>

@protocol NMV2TelemetryDevice <NSObject>
@optional
- (NSDictionary<NSString *, NSNumber *> *)nmTelemetrySnapshot;
@end

static NSDictionary *queryDeviceTelemetry(id<MTLDevice> dev) {
    if (!dev || ![dev respondsToSelector:@selector(nmTelemetrySnapshot)]) return nil;
    id snap = [(id<NMV2TelemetryDevice>)dev nmTelemetrySnapshot];
    return [snap isKindOfClass:[NSDictionary class]] ? (NSDictionary *)snap : nil;
}

static double nowSec(void) {
    static mach_timebase_info_data_t tb = {0, 0};
    if (tb.denom == 0) mach_timebase_info(&tb);
    return (double)mach_continuous_time() * (double)tb.numer / (double)tb.denom / 1e9;
}

static NSString *sha256Hex(const void *data, size_t len) {
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data, (CC_LONG)len, digest);
    NSMutableString *s = [NSMutableString stringWithCapacity:64];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [s appendFormat:@"%02x", digest[i]];
    return s;
}

static NSDictionary *saveGoldenTexture(id<MTLTexture> tex, NSString *outDir, NSString *name, NSString *colorspaceName) {
    NSUInteger w = tex.width, h = tex.height;
    NSUInteger bpp = (tex.pixelFormat == MTLPixelFormatRGBA16Float) ? 8 : 4;
    NSUInteger bpr = w * bpp;
    std::vector<uint8_t> raw(bpr * h);
    [tex getBytes:raw.data() bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    NSString *hash = sha256Hex(raw.data(), raw.size());
    NSString *rawPath = [outDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.raw", name]];
    [[NSData dataWithBytes:raw.data() length:raw.size()] writeToFile:rawPath atomically:YES];

    // Also save 8-bit PNG preview for BGRA8/RGBA8
    NSString *pngPath = @"";
    if (bpp == 4) {
        std::vector<uint8_t> rgba(w * h * 4);
        bool isBgra = (tex.pixelFormat == MTLPixelFormatBGRA8Unorm || tex.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB);
        for (size_t i = 0; i < w * h; i++) {
            rgba[i * 4 + 0] = raw[i * 4 + (isBgra ? 2 : 0)];
            rgba[i * 4 + 1] = raw[i * 4 + 1];
            rgba[i * 4 + 2] = raw[i * 4 + (isBgra ? 0 : 2)];
            rgba[i * 4 + 3] = raw[i * 4 + 3];
        }
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(rgba.data(), w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedLast);
        CGImageRef img = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
        if (img) {
            pngPath = [outDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.png", name]];
            CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:pngPath], CFSTR("public.png"), 1, NULL);
            if (dst) {
                CGImageDestinationAddImage(dst, img, NULL);
                CGImageDestinationFinalize(dst);
                CFRelease(dst);
            }
            CGImageRelease(img);
        }
        if (ctx) CGContextRelease(ctx);
        if (cs) CGColorSpaceRelease(cs);
    }

    return @{
        @"name": name,
        @"width": @(w),
        @"height": @(h),
        @"pixel_format": @(tex.pixelFormat),
        @"bytes_per_row": @(bpr),
        @"bytes": @(raw.size()),
        @"colorspace": colorspaceName ?: @"sRGB",
        @"sha256": hash,
        @"raw_file": [rawPath lastPathComponent],
        @"png_file": [pngPath lastPathComponent],
    };
}

static NSArray<NSNumber *> *sampleBgraAsRgba(const std::vector<uint8_t> &raw, uint32_t w, uint32_t x, uint32_t y) {
    size_t i = ((size_t)y * (size_t)w + (size_t)x) * 4;
    return @[@(raw[i + 2]), @(raw[i + 1]), @(raw[i + 0]), @(raw[i + 3])]; // [R, G, B, A]
}

static NSDictionary *verifyMsaa4xAnalytical(id<MTLTexture> resTex, BOOL msaaCreated, BOOL dsCreated) {
    if (!resTex || resTex.width != 512 || resTex.height != 512) {
        return @{@"pass": @NO, @"reason": @"invalid_texture_dims"};
    }
    const uint32_t W = 512, H = 512;
    std::vector<uint8_t> raw((size_t)W * H * 4);
    [resTex getBytes:raw.data() bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];

    auto px = [&](uint32_t x, uint32_t y, int &r, int &g, int &b, int &a) {
        size_t i = ((size_t)y * W + x) * 4;
        b = raw[i + 0]; g = raw[i + 1]; r = raw[i + 2]; a = raw[i + 3];
    };
    int r, g, b, a;

    // 1. Exterior clear color (0.05, 0.08, 0.12, 1.0) -> RGBA ~(13, 20, 31, 255)
    bool bgOk = true;
    const uint32_t bgPts[3][2] = {{10, 10}, {500, 10}, {256, 490}};
    for (int k = 0; k < 3; ++k) {
        px(bgPts[k][0], bgPts[k][1], r, g, b, a);
        if (abs(r - 13) > 3 || abs(g - 20) > 3 || abs(b - 31) > 3 || a != 255) bgOk = false;
    }

    // 2. Interior center (256, 300): instance 0 wins depth (z=0.25 < 0.35), col=(0.5, 0.639, 0.7, 0.85) -> RGBA ~(128, 163, 179, 217)
    px(256, 300, r, g, b, a);
    bool centerOk = (abs(r - 128) <= 6 && abs(g - 163) <= 6 && abs(b - 179) <= 4 && abs(a - 217) <= 2);

    // 3. Left/Right gradient checks at y=400
    int lr, lg, lb, la, rr, rg, rb, ra;
    px(180, 400, lr, lg, lb, la);
    px(332, 400, rr, rg, rb, ra);
    bool gradOk = (lr < 110 && rr > 145 && lg > 200 && rg > 200 &&
                   abs(lb - 179) <= 4 && abs(rb - 179) <= 4 &&
                   abs(la - 217) <= 2 && abs(ra - 217) <= 2);

    // 4. Genuine 4x MSAA partial-coverage edge antialiasing proof (m2v forced 1x MSAA had 0 partial pixels!)
    uint32_t partialAaPixels = 0;
    uint32_t fullTriPixels = 0;
    bool distinctAaLevels[256] = {false};
    for (size_t i = 0; i < (size_t)W * H; ++i) {
        uint8_t av = raw[i * 4 + 3];
        if (av >= 218 && av <= 254) {
            partialAaPixels++;
            distinctAaLevels[av] = true;
        } else if (av >= 216 && av <= 217) {
            fullTriPixels++;
        }
    }
    int aaLevelCount = 0;
    for (int v = 218; v <= 254; ++v) if (distinctAaLevels[v]) aaLevelCount++;

    // Probe left diagonal edge around (140, 255)
    bool edge255HasPartial = false;
    int edge140Alpha = 0;
    for (uint32_t x = 136; x <= 146; ++x) {
        px(x, 255, r, g, b, a);
        if (x == 140) edge140Alpha = a;
        if (a >= 218 && a <= 254) edge255HasPartial = true;
    }

    bool msaaAaOk = (msaaCreated && dsCreated && partialAaPixels >= 200 && fullTriPixels >= 80000 &&
                     aaLevelCount >= 2 && edge255HasPartial);
    bool pass = (bgOk && centerOk && gradOk && msaaAaOk);

    NSMutableArray *reasons = [NSMutableArray array];
    if (!bgOk) [reasons addObject:@"bg_mismatch"];
    if (!centerOk) [reasons addObject:@"center_or_depth_mismatch"];
    if (!gradOk) [reasons addObject:@"gradient_mismatch"];
    if (!msaaAaOk) [reasons addObject:@"msaa4x_edge_aa_missing"];

    return @{
        @"pass": @(pass),
        @"method": @"analytical_msaa4x_edge_aa_and_depth",
        @"reason": reasons.count ? [reasons componentsJoinedByString:@","] : @"ok",
        @"bg_ok": @(bgOk),
        @"center_ok": @(centerOk),
        @"grad_ok": @(gradOk),
        @"msaa_aa_ok": @(msaaAaOk),
        @"partial_aa_pixels": @(partialAaPixels),
        @"full_tri_pixels": @(fullTriPixels),
        @"distinct_aa_alpha_levels": @(aaLevelCount),
        @"edge_140_255_alpha": @(edge140Alpha),
        @"edge_255_has_partial": @(edge255HasPartial),
        @"samples_rgba": @{
            @"bg_10_10": sampleBgraAsRgba(raw, W, 10, 10),
            @"center_256_300": sampleBgraAsRgba(raw, W, 256, 300),
            @"left_180_400": sampleBgraAsRgba(raw, W, 180, 400),
            @"right_332_400": sampleBgraAsRgba(raw, W, 332, 400),
            @"edge_140_255": sampleBgraAsRgba(raw, W, 140, 255),
        },
    };
}

static NSDictionary *verifySwizzleIndirectAnalytical(id<MTLTexture> outTex, id<MTLBuffer> compOut, BOOL heapOk) {
    if (!outTex || outTex.width != 256 || outTex.height != 256) {
        return @{@"pass": @NO, @"reason": @"invalid_texture_dims"};
    }
    const uint32_t W = 256, H = 256;
    std::vector<uint8_t> raw((size_t)W * H * 4);
    [outTex getBytes:raw.data() bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];

    auto px = [&](uint32_t x, uint32_t y, int &r, int &g, int &b, int &a) {
        size_t i = ((size_t)y * W + x) * 4;
        b = raw[i + 0]; g = raw[i + 1]; r = raw[i + 2]; a = raw[i + 3];
    };
    int r, g, b, a;

    // 1. Exterior background must be black (0, 0, 0, 255)
    bool bgOk = true;
    const uint32_t bgPts[3][2] = {{10, 10}, {245, 10}, {128, 245}};
    for (int k = 0; k < 3; ++k) {
        px(bgPts[k][0], bgPts[k][1], r, g, b, a);
        if (r != 0 || g != 0 || b != 0 || a != 255) bgOk = false;
    }

    // 2. Interior swizzle (B, 0, R, 1) over srcTex(B=x, G=y, R=255-x, A=255):
    //    -> out.R ~= u*255, out.G == 0, out.B ~= (1-u)*255, out.A == 255
    int cr, cg, cb_, ca;
    px(128, 150, cr, cg, cb_, ca);
    bool centerOk = (abs(cr - 128) <= 8 && cg <= 1 && abs(cb_ - 127) <= 8 && ca == 255);

    int lr, lg, lb, la, rr, rg, rb, ra;
    px(64, 200, lr, lg, lb, la);
    px(192, 200, rr, rg, rb, ra);
    // At (64,200) u~=0.206 -> R~=53, G=0, B~=202; at (192,200) u~=0.794 -> R~=203, G=0, B~=52
    bool swizzleOk = (lr >= 35 && lr <= 75 && lg <= 1 && lb >= 180 && lb <= 220 && la == 255 &&
                      rr >= 180 && rr <= 220 && rg <= 1 && rb >= 35 && rb <= 75 && ra == 255);

    // 3. Non-black indirect triangle coverage (broken m2v golden had 0 nonzero pixels!)
    uint32_t nonzeroRgb = 0;
    uint32_t greenViolations = 0;
    for (size_t i = 0; i < (size_t)W * H; ++i) {
        uint8_t bv = raw[i * 4 + 0], gv = raw[i * 4 + 1], rv = raw[i * 4 + 2];
        if (rv > 0 || gv > 0 || bv > 0) nonzeroRgb++;
        if (gv > 2) greenViolations++;
    }
    bool coverageOk = (nonzeroRgb >= 15000 && greenViolations == 0);

    // 4. Verify indirect compute dispatch (4 * 64 = 256 float4s) wrote expected pattern
    bool computeOk = false;
    float c0x = 0.0f, c0y = 0.0f, c255x = 0.0f, c255z = 0.0f;
    if (compOut && compOut.contents) {
        const float *cf = (const float *)compOut.contents;
        c0x = cf[0]; c0y = cf[1];
        c255x = cf[255 * 4 + 0]; c255z = cf[255 * 4 + 2];
        float exp255x = 0.2f + 63.0f / 64.0f;
        computeOk = (fabsf(c0x - 0.2f) < 0.01f && fabsf(c0y - 0.65f) < 0.01f &&
                     fabsf(cf[2] - 1.1f) < 0.01f && fabsf(cf[3] - 2.0f) < 0.01f &&
                     fabsf(c255x - exp255x) < 0.01f && fabsf(c255z - 1.1f) < 0.01f);
    }

    bool pass = (heapOk && bgOk && centerOk && swizzleOk && coverageOk && computeOk);
    NSMutableArray *reasons = [NSMutableArray array];
    if (!heapOk) [reasons addObject:@"heap_failed"];
    if (!bgOk) [reasons addObject:@"bg_mismatch"];
    if (!centerOk) [reasons addObject:@"center_mismatch"];
    if (!swizzleOk) [reasons addObject:@"swizzle_channels_mismatch"];
    if (!coverageOk) [reasons addObject:@"indirect_draw_or_green_zero_failed"];
    if (!computeOk) [reasons addObject:@"indirect_compute_mismatch"];

    return @{
        @"pass": @(pass),
        @"method": @"analytical_swizzle_B0R1_indirect_draw_and_compute",
        @"reason": reasons.count ? [reasons componentsJoinedByString:@","] : @"ok",
        @"heap_ok": @(heapOk),
        @"bg_ok": @(bgOk),
        @"center_ok": @(centerOk),
        @"swizzle_ok": @(swizzleOk),
        @"coverage_ok": @(coverageOk),
        @"compute_indirect_ok": @(computeOk),
        @"nonzero_rgb_pixels": @(nonzeroRgb),
        @"green_violations": @(greenViolations),
        @"compute_sample": @[@(c0x), @(c0y), @(c255x), @(c255z)],
        @"samples_rgba": @{
            @"bg_10_10": sampleBgraAsRgba(raw, W, 10, 10),
            @"center_128_150": sampleBgraAsRgba(raw, W, 128, 150),
            @"left_64_200": sampleBgraAsRgba(raw, W, 64, 200),
            @"right_192_200": sampleBgraAsRgba(raw, W, 192, 200),
        },
    };
}

static const char *kBoundaryMSL = R"MSL(
#include <metal_stdlib>
using namespace metal;

constant uint kMode [[function_constant(0)]];
constant float kGain [[function_constant(1)]];

struct VOut { float4 pos [[position]]; float2 uv; float4 col; };

vertex VOut tri_vs(uint vid [[vertex_id]], uint iid [[instance_id]]) {
    float2 verts[3] = { float2(-0.85f, -0.75f), float2(0.85f, -0.75f), float2(0.0f, 0.85f) };
    float2 uvs[3]   = { float2(0.0f, 1.0f), float2(1.0f, 1.0f), float2(0.5f, 0.0f) };
    VOut o;
    float s = (iid == 0) ? 1.0f : 0.5f;
    o.pos = float4(verts[vid % 3] * s, 0.25f + 0.1f * float(iid & 3), 1.0f);
    o.uv  = uvs[vid % 3];
    o.col = float4(uvs[vid % 3].x, uvs[vid % 3].y, 0.7f, 0.85f);
    return o;
}

fragment float4 solid_fs(VOut in [[stage_in]]) {
    float g = is_function_constant_defined(kGain) ? kGain : 1.0f;
    if (is_function_constant_defined(kMode) && kMode == 1u) {
        return float4(in.col.bgr * g, 1.0f);
    }
    return float4(in.col.rgb * g, in.col.a);
}

fragment float4 sample_fs(VOut in [[stage_in]],
                          texture2d<float> tex [[texture(0)]],
                          sampler smp [[sampler(0)]]) {
    return tex.sample(smp, in.uv);
}

fragment float4 ycbcr_fs(VOut in [[stage_in]],
                         texture2d<float> texY [[texture(0)]],
                         texture2d<float> texUV [[texture(1)]],
                         sampler smp [[sampler(0)]]) {
    float y = texY.sample(smp, in.uv).r;
    float2 cbcr = texUV.sample(smp, in.uv).rg - float2(0.5f, 0.5f);
    float r = y + 1.402f * cbcr.y;
    float g = y - 0.344136f * cbcr.x - 0.714136f * cbcr.y;
    float b = y + 1.772f * cbcr.x;
    return float4(saturate(float3(r, g, b)), 1.0f);
}

kernel void indirect_fill_cs(device float4 *dst [[buffer(0)]],
                             constant float4 &seed [[buffer(1)]],
                             uint gid [[thread_position_in_grid]]) {
    dst[gid] = seed + float4(float(gid & 63) / 64.0f, 0.25f, 0.5f, 1.0f);
}
)MSL";

static NSDictionary *runYCbCrCase(id<MTLDevice> dev, id<MTLCommandQueue> queue, id<MTLLibrary> lib,
                                  NSString *outDir, uint32_t fourcc, const char *label, bool savePixels) {
    const uint32_t W = 640, H = 360;
    bool is10bit = (fourcc == 'x420');
    uint32_t bpe0 = is10bit ? 2 : 1;
    uint32_t bpe1 = is10bit ? 4 : 2;
    uint32_t p0bpr = ((W * bpe0) + 63) & ~63u;
    uint32_t p1bpr = (((W / 2) * bpe1) + 63) & ~63u;

    IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef)@{
        (id)kIOSurfaceWidth: @(W),
        (id)kIOSurfaceHeight: @(H),
        (id)kIOSurfacePixelFormat: @(fourcc),
        (id)kIOSurfacePlaneInfo: @[
            @{
                (id)kIOSurfacePlaneWidth: @(W), (id)kIOSurfacePlaneHeight: @(H),
                (id)kIOSurfacePlaneBytesPerElement: @(bpe0), (id)kIOSurfacePlaneBytesPerRow: @(p0bpr),
                (id)kIOSurfacePlaneOffset: @(0), (id)kIOSurfacePlaneSize: @(p0bpr * H),
            },
            @{
                (id)kIOSurfacePlaneWidth: @(W / 2), (id)kIOSurfacePlaneHeight: @(H / 2),
                (id)kIOSurfacePlaneBytesPerElement: @(bpe1), (id)kIOSurfacePlaneBytesPerRow: @(p1bpr),
                (id)kIOSurfacePlaneOffset: @(p0bpr * H), (id)kIOSurfacePlaneSize: @(p1bpr * (H / 2)),
            },
        ],
    });
    if (!surf) return @{ @"case": @(label), @"ok": @NO, @"error": @"IOSurfaceCreate failed" };

    // Fill animated color bars in Y & CbCr planes
    IOSurfaceLock(surf, 0, NULL);
    uint8_t *yBase = (uint8_t *)IOSurfaceGetBaseAddressOfPlane(surf, 0);
    uint8_t *uvBase = (uint8_t *)IOSurfaceGetBaseAddressOfPlane(surf, 1);
    size_t yStr = IOSurfaceGetBytesPerRowOfPlane(surf, 0);
    size_t uvStr = IOSurfaceGetBytesPerRowOfPlane(surf, 1);
    for (uint32_t y = 0; y < H; y++) {
        for (uint32_t x = 0; x < W; x++) {
            uint8_t luma = (uint8_t)(16 + ((x * 219) / W));
            if (is10bit) {
                ((uint16_t *)(yBase + y * yStr))[x] = (uint16_t)luma << 8;
            } else {
                yBase[y * yStr + x] = luma;
            }
        }
    }
    for (uint32_t y = 0; y < H / 2; y++) {
        for (uint32_t x = 0; x < W / 2; x++) {
            uint8_t cb = (uint8_t)(64 + ((y * 128) / (H / 2)));
            uint8_t cr = (uint8_t)(192 - ((x * 128) / (W / 2)));
            if (is10bit) {
                uint16_t *p = (uint16_t *)(uvBase + y * uvStr);
                p[x * 2 + 0] = (uint16_t)cb << 8;
                p[x * 2 + 1] = (uint16_t)cr << 8;
            } else {
                uvBase[y * uvStr + x * 2 + 0] = cb;
                uvBase[y * uvStr + x * 2 + 1] = cr;
            }
        }
    }
    IOSurfaceUnlock(surf, 0, NULL);

    // 1. Test direct YCbCr biplanar binding (plane 0 = R8/R16, plane 1 = RG8/RG16)
    MTLTextureDescriptor *tdY = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:(is10bit ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm) width:W height:H mipmapped:NO];
    tdY.usage = MTLTextureUsageShaderRead;
    MTLTextureDescriptor *tdUV = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:(is10bit ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm) width:W / 2 height:H / 2 mipmapped:NO];
    tdUV.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texY = [dev newTextureWithDescriptor:tdY iosurface:surf plane:0];
    id<MTLTexture> texUV = [dev newTextureWithDescriptor:tdUV iosurface:surf plane:1];

    // 2. Also probe Apple SPI single-texture YCbCr pixelFormat (MTLPixelFormat 500 = YCbCr420 / 505 = P010 if accepted)
    MTLTextureDescriptor *tdFull = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:(MTLPixelFormat)(is10bit ? 505 : 500) width:W height:H mipmapped:NO];
    tdFull.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texCombined = [dev newTextureWithDescriptor:tdFull iosurface:surf plane:0];

    MTLTextureDescriptor *tdOut = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
    tdOut.storageMode = MTLStorageModeShared;
    tdOut.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> rt = [dev newTextureWithDescriptor:tdOut];

    NSError *err = nil;
    MTLRenderPipelineDescriptor *rpd = [MTLRenderPipelineDescriptor new];
    rpd.vertexFunction = [lib newFunctionWithName:@"tri_vs"];
    rpd.fragmentFunction = [lib newFunctionWithName:@"ycbcr_fs"];
    rpd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:rpd error:&err];

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:sd];

    double t0 = nowSec();
    BOOL cbOk = NO;
    NSUInteger cbStatus = 0;
    NSString *cbErr = @"";
    if (pso && texY && texUV && rt) {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = rt;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        [enc setRenderPipelineState:pso];
        [enc setFragmentTexture:texY atIndex:0];
        [enc setFragmentTexture:texUV atIndex:1];
        [enc setFragmentSamplerState:smp atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        cbStatus = (NSUInteger)cb.status;
        cbErr = cb.error.localizedDescription ?: @"";
        cbOk = (cb.status == MTLCommandBufferStatusCompleted && cb.error == nil);
    }
    double ms = (nowSec() - t0) * 1000.0;

    NSMutableDictionary *res = [NSMutableDictionary dictionaryWithDictionary:@{
        @"case": @(label),
        @"ok": @(pso != nil && texY != nil && texUV != nil && cbOk),
        @"cb_status": @(cbStatus),
        @"cb_error": cbErr,
        @"biplanar_bind_ok": @(texY != nil && texUV != nil),
        @"combined_ycbcr_spi_bind_ok": @(texCombined != nil),
        @"elapsed_ms": @(ms),
    }];
    if (savePixels && rt) {
        res[@"golden"] = saveGoldenTexture(rt, outDir, [NSString stringWithFormat:@"ycbcr_%s", label], @"sRGB");
    }
    CFRelease(surf);
    return res;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *outDir = @"/Users/Shared/unixnu-test/gpu-debug/api-boundary";
        bool savePixels = true;
        bool sawOut = false;
        for (int i = 1; i < argc; ++i) {
            if (strcmp(argv[i], "--out") == 0 && i + 1 < argc) {
                outDir = [NSString stringWithUTF8String:argv[++i]];
                sawOut = true;
            } else if (strcmp(argv[i], "--save-pixels") == 0 || strcmp(argv[i], "--pixels") == 0) {
                savePixels = true;
            } else if (strcmp(argv[i], "--no-pixels") == 0) {
                savePixels = false;
            } else if (argv[i][0] != '-' && !sawOut) {
                outDir = [NSString stringWithUTF8String:argv[i]];
                sawOut = true;
            }
        }
        [[NSFileManager defaultManager] createDirectoryAtPath:outDir withIntermediateDirectories:YES attributes:nil error:nil];

        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { fprintf(stderr, "No MTLDevice\n"); return 1; }
        NSDictionary *teleBefore = queryDeviceTelemetry(dev);
        double tRunStart = nowSec();
        id<MTLCommandQueue> queue = [dev newCommandQueue];

        NSError *err = nil;
        MTLCompileOptions *opts = [MTLCompileOptions new];
        opts.fastMathEnabled = YES;
        id<MTLLibrary> lib = [dev newLibraryWithSource:@(kBoundaryMSL) options:opts error:&err];
        if (!lib) {
            fprintf(stderr, "MSL compile error: %s\n", err.localizedDescription.UTF8String);
            return 2;
        }

        NSMutableArray *cases = [NSMutableArray array];

        // 1. Function constants + Dynamic MSL math modes
        {
            MTLFunctionConstantValues *fc = [MTLFunctionConstantValues new];
            uint32_t mode = 1; float gain = 0.85f;
            [fc setConstantValue:&mode type:MTLDataTypeUInt atIndex:0];
            [fc setConstantValue:&gain type:MTLDataTypeFloat atIndex:1];
            id<MTLFunction> fSpec = [lib newFunctionWithName:@"solid_fs" constantValues:fc error:&err];
            MTLRenderPipelineDescriptor *rpd = [MTLRenderPipelineDescriptor new];
            rpd.vertexFunction = [lib newFunctionWithName:@"tri_vs"];
            rpd.fragmentFunction = fSpec;
            rpd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            id<MTLRenderPipelineState> pso = fSpec ? [dev newRenderPipelineStateWithDescriptor:rpd error:&err] : nil;

            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:512 height:512 mipmapped:NO];
            td.storageMode = MTLStorageModeShared;
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            id<MTLTexture> rt = [dev newTextureWithDescriptor:td];
            BOOL cbOk = NO;
            NSUInteger cbStatus = 0;
            NSString *cbErr = @"";
            if (pso && rt) {
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = rt;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].clearColor = MTLClearColorMake(0.1, 0.12, 0.18, 1.0);
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                [enc setRenderPipelineState:pso];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                cbStatus = (NSUInteger)cb.status;
                cbErr = cb.error.localizedDescription ?: @"";
                cbOk = (cb.status == MTLCommandBufferStatusCompleted && cb.error == nil);
            }
            NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:@{
                @"case": @"function_constants_solid",
                @"ok": @(pso != nil && cbOk),
                @"cb_status": @(cbStatus),
                @"cb_error": cbErr,
            }];
            if (savePixels && rt) d[@"golden"] = saveGoldenTexture(rt, outDir, @"boundary_func_constants", @"sRGB");
            [cases addObject:d];
        }

        // 2. MSAA 4x + Resolve + Depth32Float_Stencil8 + 16 Viewports & Scissors
        {
            const uint32_t W = 512, H = 512;
            MTLTextureDescriptor *tdMsaa = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
            tdMsaa.textureType = MTLTextureType2DMultisample;
            tdMsaa.sampleCount = 4;
            tdMsaa.storageMode = MTLStorageModePrivate;
            tdMsaa.usage = MTLTextureUsageRenderTarget;
            id<MTLTexture> msaaTex = [dev newTextureWithDescriptor:tdMsaa];

            MTLTextureDescriptor *tdRes = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
            tdRes.storageMode = MTLStorageModeShared;
            tdRes.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            id<MTLTexture> resTex = [dev newTextureWithDescriptor:tdRes];

            MTLTextureDescriptor *tdDs = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:W height:H mipmapped:NO];
            tdDs.textureType = (msaaTex != nil) ? MTLTextureType2DMultisample : MTLTextureType2D;
            tdDs.sampleCount = (msaaTex != nil) ? 4 : 1;
            tdDs.storageMode = MTLStorageModePrivate;
            tdDs.usage = MTLTextureUsageRenderTarget;
            id<MTLTexture> dsTex = [dev newTextureWithDescriptor:tdDs];

            MTLRenderPipelineDescriptor *rpd = [MTLRenderPipelineDescriptor new];
            rpd.vertexFunction = [lib newFunctionWithName:@"tri_vs"];
            rpd.fragmentFunction = [lib newFunctionWithName:@"solid_fs"];
            rpd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            rpd.depthAttachmentPixelFormat = dsTex ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatInvalid;
            rpd.stencilAttachmentPixelFormat = dsTex ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatInvalid;
            rpd.rasterSampleCount = msaaTex ? 4 : 1;
            id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:rpd error:&err];

            MTLDepthStencilDescriptor *dsd = [MTLDepthStencilDescriptor new];
            dsd.depthCompareFunction = MTLCompareFunctionLessEqual;
            dsd.depthWriteEnabled = YES;
            id<MTLDepthStencilState> dss = [dev newDepthStencilStateWithDescriptor:dsd];

            BOOL cbOk = NO; NSUInteger cbStatus = 0; NSString *cbErr = @"";
            if (pso && resTex) {
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                if (msaaTex) {
                    rp.colorAttachments[0].texture = msaaTex;
                    rp.colorAttachments[0].resolveTexture = resTex;
                    rp.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
                } else {
                    rp.colorAttachments[0].texture = resTex;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                }
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].clearColor = MTLClearColorMake(0.05, 0.08, 0.12, 1.0);
                if (dsTex) {
                    rp.depthAttachment.texture = dsTex;
                    rp.depthAttachment.loadAction = MTLLoadActionClear;
                    rp.depthAttachment.clearDepth = 1.0;
                    rp.depthAttachment.storeAction = MTLStoreActionDontCare;
                    rp.stencilAttachment.texture = dsTex;
                    rp.stencilAttachment.loadAction = MTLLoadActionClear;
                    rp.stencilAttachment.clearStencil = 0;
                    rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
                }
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                [enc setRenderPipelineState:pso];
                if (dss) [enc setDepthStencilState:dss];
                MTLViewport vps[16]; MTLScissorRect scs[16];
                for (int i = 0; i < 16; i++) {
                    vps[i] = { 0, 0, (double)W, (double)H, 0.0, 1.0 };
                    scs[i] = { 0, 0, W, H };
                }
                [enc setViewports:vps count:16];
                [enc setScissorRects:scs count:16];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:2];
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                cbStatus = (NSUInteger)cb.status;
                cbErr = cb.error.localizedDescription ?: @"";
                cbOk = (cb.status == MTLCommandBufferStatusCompleted && cb.error == nil);
            }
            NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:@{
                @"case": @"msaa4x_depth_stencil_16vp",
                @"ok": @(pso != nil && cbOk),
                @"cb_status": @(cbStatus),
                @"cb_error": cbErr,
                @"msaa_tex_created": @(msaaTex != nil),
                @"ds_tex_created": @(dsTex != nil),
            }];
            if (savePixels && resTex) d[@"golden"] = saveGoldenTexture(resTex, outDir, @"boundary_msaa4x_ds", @"sRGB");
            if (resTex) d[@"analytical"] = verifyMsaa4xAnalytical(resTex, msaaTex != nil, dsTex != nil);
            [cases addObject:d];
        }

        // 3. Texture Swizzle (0, 1, B, R) + Blit Mipmaps + Heap Aliasing + Indirect Draw/Compute
        {
            MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
            hd.size = 4 * 1024 * 1024;
            hd.storageMode = MTLStorageModePrivate;
            id<MTLHeap> heap = [dev newHeapWithDescriptor:hd];
            id<MTLBuffer> heapBuf = heap ? [heap newBufferWithLength:65536 options:MTLResourceStorageModePrivate] : nil;
            if (heapBuf) [heapBuf makeAliasable];

            MTLTextureDescriptor *tdSrc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:256 height:256 mipmapped:YES];
            tdSrc.storageMode = MTLStorageModeShared;
            tdSrc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            id<MTLTexture> srcTex = [dev newTextureWithDescriptor:tdSrc];
            std::vector<uint8_t> pat(256 * 256 * 4);
            for (int y = 0; y < 256; y++) for (int x = 0; x < 256; x++) {
                size_t i = (y * 256 + x) * 4;
                pat[i+0] = (uint8_t)x; pat[i+1] = (uint8_t)y; pat[i+2] = (uint8_t)(255 - x); pat[i+3] = 255;
            }
            [srcTex replaceRegion:MTLRegionMake2D(0, 0, 256, 256) mipmapLevel:0 withBytes:pat.data() bytesPerRow:256 * 4];
            MTLTextureSwizzleChannels sw = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleBlue, MTLTextureSwizzleZero, MTLTextureSwizzleRed, MTLTextureSwizzleOne);
            id<MTLTexture> swView = [srcTex newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm textureType:MTLTextureType2D levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 1) swizzle:sw];

            // Indirect draw buffer & indirect compute buffer
            struct DrawIndirectArgs { uint32_t vCount, instCount, vStart, baseInst; } dargs = { 3, 1, 0, 0 };
            id<MTLBuffer> indDrawBuf = [dev newBufferWithBytes:&dargs length:sizeof(dargs) options:MTLResourceStorageModeShared];
            struct DispatchIndirectArgs { uint32_t x, y, z; } cargs = { 4, 1, 1 };
            id<MTLBuffer> indCompBuf = [dev newBufferWithBytes:&cargs length:sizeof(cargs) options:MTLResourceStorageModeShared];
            id<MTLBuffer> compOut = [dev newBufferWithLength:256 * 16 options:MTLResourceStorageModeShared];

            MTLTextureDescriptor *tdOut = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:256 height:256 mipmapped:NO];
            tdOut.storageMode = MTLStorageModeShared;
            tdOut.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            id<MTLTexture> outTex = [dev newTextureWithDescriptor:tdOut];

            MTLRenderPipelineDescriptor *rpd = [MTLRenderPipelineDescriptor new];
            rpd.vertexFunction = [lib newFunctionWithName:@"tri_vs"];
            rpd.fragmentFunction = [lib newFunctionWithName:@"sample_fs"];
            rpd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            id<MTLRenderPipelineState> rpso = [dev newRenderPipelineStateWithDescriptor:rpd error:&err];
            id<MTLComputePipelineState> cpso = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"indirect_fill_cs"] error:&err];

            MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
            sd.minFilter = MTLSamplerMinMagFilterLinear;
            sd.magFilter = MTLSamplerMinMagFilterLinear;
            sd.mipFilter = MTLSamplerMipFilterLinear;
            sd.maxAnisotropy = 8;
            id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:sd];

            BOOL cbOk = NO; NSUInteger cbStatus = 0; NSString *cbErr = @"";
            if (rpso && cpso && outTex && swView) {
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                [blit generateMipmapsForTexture:srcTex];
                [blit endEncoding];

                id<MTLComputeCommandEncoder> cenc = [cb computeCommandEncoder];
                [cenc setComputePipelineState:cpso];
                if (heap) [cenc useHeap:heap];
                [cenc useResource:compOut usage:MTLResourceUsageWrite];
                [cenc setBuffer:compOut offset:0 atIndex:0];
                float seed[4] = {0.2f, 0.4f, 0.6f, 1.0f};
                [cenc setBytes:seed length:sizeof(seed) atIndex:1];
                [cenc dispatchThreadgroupsWithIndirectBuffer:indCompBuf indirectBufferOffset:0 threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                [cenc endEncoding];

                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = outTex;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> renc = [cb renderCommandEncoderWithDescriptor:rp];
                [renc setRenderPipelineState:rpso];
                [renc useResource:swView usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
                [renc setFragmentTexture:swView atIndex:0];
                [renc setFragmentSamplerState:smp atIndex:0];
                [renc drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:indDrawBuf indirectBufferOffset:0];
                [renc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                cbStatus = (NSUInteger)cb.status;
                cbErr = cb.error.localizedDescription ?: @"";
                cbOk = (cb.status == MTLCommandBufferStatusCompleted && cb.error == nil);
            }
            NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:@{
                @"case": @"swizzle_blit_heap_indirect",
                @"ok": @(rpso != nil && cpso != nil && swView != nil && cbOk),
                @"cb_status": @(cbStatus),
                @"cb_error": cbErr,
                @"heap_ok": @(heap != nil && heapBuf != nil),
            }];
            if (savePixels && outTex) d[@"golden"] = saveGoldenTexture(outTex, outDir, @"boundary_swizzle_indirect", @"sRGB");
            if (outTex) d[@"analytical"] = verifySwizzleIndirectAnalytical(outTex, compOut, heap != nil && heapBuf != nil);
            [cases addObject:d];
        }

        // 4. Extended-range RGBA16Float + Zero-Copy Host Import + Apple Linear Texture SPI
        {
            const uint32_t W = 256, H = 256;
            size_t bpr = W * 8;
            size_t sz = (bpr * H + 4095) & ~4095ul;
            void *mem = NULL;
            posix_memalign(&mem, 4096, sz);
            memset(mem, 0, sz);
            id<MTLBuffer> noCopyBuf = [dev newBufferWithBytesNoCopy:mem length:sz options:MTLResourceStorageModeShared deallocator:^(void *ptr, NSUInteger){ free(ptr); }];
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:W height:H mipmapped:NO];
            td.storageMode = MTLStorageModeShared;
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            id<MTLTexture> linTex = [noCopyBuf newTextureWithDescriptor:td offset:0 bytesPerRow:bpr];

            MTLRenderPipelineDescriptor *rpd = [MTLRenderPipelineDescriptor new];
            rpd.vertexFunction = [lib newFunctionWithName:@"tri_vs"];
            rpd.fragmentFunction = [lib newFunctionWithName:@"solid_fs"];
            rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
            id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:rpd error:&err];
            BOOL cbOk = NO;
            NSUInteger cbStatus = 0;
            NSString *cbErr = @"";
            if (pso && linTex) {
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = linTex;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].clearColor = MTLClearColorMake(1.5, 0.25, 0.75, 1.0); // HDR > 1.0
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                [enc setRenderPipelineState:pso];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                cbStatus = (NSUInteger)cb.status;
                cbErr = cb.error.localizedDescription ?: @"";
                cbOk = (cb.status == MTLCommandBufferStatusCompleted && cb.error == nil);
            }
            NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:@{
                @"case": @"edr_rgba16f_nocopy_linear",
                @"ok": @(pso != nil && linTex != nil && cbOk),
                @"cb_status": @(cbStatus),
                @"cb_error": cbErr,
            }];
            if (savePixels && linTex) d[@"golden"] = saveGoldenTexture(linTex, outDir, @"boundary_edr_rgba16f", @"ExtendedLinearSRGB");
            [cases addObject:d];
        }

        // 5. Rejected / Degraded Feature Probes (Tile Pipeline, Cubic Sampler)
        {
            const char *tileSrc =
                "#include <metal_stdlib>\n"
                "using namespace metal;\n"
                "struct TileBlk { float4 col [[color(0)]]; };\n"
                "kernel void tile_probe_cs(imageblock<TileBlk, imageblock_layout_implicit> blk [[imageblock_data]],\n"
                "                          ushort2 tid [[thread_position_in_threadgroup]]) {\n"
                "    (void)blk; (void)tid;\n"
                "}\n";
            NSError *tileCompileErr = nil;
            id<MTLLibrary> tileLib = [dev newLibraryWithSource:@(tileSrc) options:[MTLCompileOptions new] error:&tileCompileErr];
            id<MTLFunction> tileFn = tileLib ? [tileLib newFunctionWithName:@"tile_probe_cs"] : nil;
            NSError *tileErr = nil;
            id<MTLRenderPipelineState> tilePso = nil;
            if (tileFn) {
                MTLTileRenderPipelineDescriptor *tpd = [MTLTileRenderPipelineDescriptor new];
                tpd.tileFunction = tileFn;
                tpd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                tpd.rasterSampleCount = 1;
                tilePso = [dev newRenderPipelineStateWithTileDescriptor:tpd options:0 reflection:nil error:&tileErr];
            }
            [cases addObject:@{
                @"case": @"probe_tile_pipeline",
                @"compiled": @(tileFn != nil),
                @"supported": @(tilePso != nil),
                @"compile_error": tileCompileErr.localizedDescription ?: @"",
                @"error": tileErr.localizedDescription ?: @"",
            }];
        }

        // 6. YCbCr 420v, 420f, P010 (x420)
        [cases addObject:runYCbCrCase(dev, queue, lib, outDir, '420v', "420v", savePixels)];
        [cases addObject:runYCbCrCase(dev, queue, lib, outDir, '420f', "420f", savePixels)];
        [cases addObject:runYCbCrCase(dev, queue, lib, outDir, 'x420', "p010_x420", savePixels)];

        NSDictionary *teleAfter = queryDeviceTelemetry(dev);
        double runElapsedSec = nowSec() - tRunStart;
        NSDictionary *report = @{
            @"schema": @"sheng-api-boundary/v1",
            @"timestamp_unix": @([[NSDate date] timeIntervalSince1970]),
            @"elapsed_sec": @(runElapsedSec),
            @"telemetry_supported": @(teleBefore != nil || teleAfter != nil),
            @"telemetry_before": teleBefore ?: @{},
            @"telemetry_after": teleAfter ?: @{},
            @"cases": cases,
        };
        NSData *j = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:nil];
        [j writeToFile:[outDir stringByAppendingPathComponent:@"api_boundary_report.json"] atomically:YES];
        printf("ShengApiBoundary finished %lu cases -> %s\n", (unsigned long)cases.count, outDir.UTF8String);
        return 0;
    }
}
