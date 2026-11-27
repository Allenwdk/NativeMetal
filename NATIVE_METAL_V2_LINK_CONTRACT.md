# NativeAdrenoMetalV2 (`arm64e`, Zero `m2v-runtime` / Turnip) Link & Packaging Contract

> Scope: macOS 27.3 (`26C5035r`) on `sheng` (Xiaomi Pad 6S Pro / Adreno 740 `chip_id=0x43050a01`).
> Target staging path consumed by `build_gpu-debug-package.command --backend native-v2`:
> `~/Developer/UniXNU-build/inputs/native-metal-v2/NativeAdrenoMetal.bundle`

---

## 1. Bundle Registration, Discovery & ObjC++ SPI Contract

### 1.1 Bundle Layout & `Info.plist`
macOS discovers the Metal bundle via `IOAcceleratorES` -> `MetalPluginName = "NativeAdrenoMetal"` -> `/Library/GPUBundles/NativeAdrenoMetal.bundle` (staged by `make-gpu-addon.py --prefix GPUBundles --publish --no-daemon --allow-no-shader-cache`).

Required files inside `NativeAdrenoMetal.bundle`:
- `Contents/MacOS/NativeAdrenoMetal`: `arm64e` Mach-O (`MH_BUNDLE`, `cputype=0x0100000c`, `subtype&0xffffff=2`), stripped with `strip -x`, **zero** `libvulkan*` / `metal2vulkan-runtime` linkage (`otool -L` must only list Apple system dylibs/frameworks).
- `Contents/Info.plist`:
  - `CFBundleExecutable`: `NativeAdrenoMetal`
  - `CFBundleIdentifier`: `org.blu-sharky.NativeAdrenoMetal`
  - `CFBundlePackageType`: `BNDL`
  - `CFBundleVersion`: `1`
  - `CFBundleShortVersionString`: `1`
  - `LSMinimumSystemVersion`: `27.0`
  - `NSPrincipalClass`: `NativeAdrenoMetalDevice`
- `Contents/Resources/gpu-build.json` (enforced by `PATCH/gpu-debug/build.py`, `package.py`, and `GpuDebugRunner`):
  ```json
  {
    "backend": "native_adreno740",
    "driver": "NativeAdrenoMetalV2",
    "driver_rev": "<NativeMetal-git-sha>",
    "target": "macos27",
    "mesa_compiler_commit": "85fda3b36405bcaea8bffc64aa4f2651dc90770d",
    "m2v_runtime": false,
    "turnip_runtime": false
  }
  ```
- **Forbidden inside bundle**: any `libvulkan*`, `*metal2vulkan*`, or `*m2v*` file (hard-rejected by `build.py` and `package.py`).
- **Signing**: `codesign --force --sign - --pagesize 4096 --identifier org.blu-sharky.NativeAdrenoMetal <bundle>`, verified with `codesign --verify --strict` and `Page size=4096`. `build-boot-runtime.py` (`addon_hashes`) automatically appends the executable's CDHash to the owner trust cache.

### 1.2 Principal Class & Discovery Hooks (`macOS 27.3`)
- `+[IOGPUMetalDevice registerAcceleratorService:]` **only accepts** `NSPrincipalClass` (`NativeAdrenoMetalDevice`) if it subclasses `IOGPUMetalDevice` (linked via `-F $SDK/System/Library/PrivateFrameworks -framework IOGPU -framework IOKit`).
- Entry point: `- (id)initWithAcceleratorPort:(unsigned)port`.
- Activation marker: `make-gpu-addon.py --publish` writes `GPUBundles/NativeAdrenoMetal.publish` beside the bundle; V2 checks its presence via `dladdr()` path walk.
- Required ObjC runtime protocol conformances (`IOGPUMetalDeviceShim.h` — clients like `MPSCommandBufferImageCache` check `conformsToProtocol:`):
  `MTLBuffer`, `MTLTexture`, `MTLLibrary`, `MTLFunction`, `MTLComputePipelineState`, `MTLRenderPipelineState`, `MTLSamplerState`, `MTLDepthStencilState`, `MTLEvent`, `MTLSharedEvent`, `MTLFence`, `MTLCommandQueue`, `MTLCommandBuffer`, `MTLCommandEncoder`, `MTLComputeCommandEncoder`, `MTLRenderCommandEncoder`, `MTLBlitCommandEncoder`, `MTLHeap`, `MTLBinaryArchive`.

### 1.3 Required Private SPIs (Golden Capture & `WindowServer` / `ShengApiBoundary`)
Observed in `sheng-gpu-golden-capture/03_metal_traces/spi_and_degraded/events.jsonl` (145 events) and `IOGPUMetalDeviceShim.h`:
1. `-[<MTLDevice> newLinearTextureWithDescriptor:offset:bytesPerRow:bytesPerImage:]` — **142 calls from `WindowServer`** (e.g. `fmt=80`, `BGRA8Unorm`).
2. `-[<MTLDevice> requiredLinearTextureBytesPerRowForDescriptor:]` — **2 calls from `TextEdit`** (e.g. `fmt=30`, `w=128 -> 256`).
3. `-[<MTLDevice> newTextureWithDescriptor:iosurface:plane:]` — zero-copy `IOSurface` import (`BGRA8`, `RGBA16F`, bi-planar YCbCr `'420v'`, `'420f'`, `'x420'` P010).
4. `-[<MTLCommandBuffer> userDictionary]` — must return a non-nil retained `NSMutableDictionary` (nil crashes `WindowServer` / `MPS` effects).
5. `-[<MTLFunction> bitCodeHash]` — 32-byte stable digest (`const void *`) used by Apple's stitched-library path.
6. `-[<MTLDevice> gpuCoreCount]` — returns `8` (queried by `MPSCore`).
7. Queue & Resource IOGPU shims: `setGPUPriority:`, `setBackgroundGPUPriority:`, `setResponsibleProcess:`, `makeAliasable`.
8. `supportsFamily:` — honest capability answers for macOS desktop + `ShengApiBoundary` (do **not** falsely claim unsupported Apple imageblock tile pipelines).

### 1.4 Kernel Wire ABIs (Read-Only Reference in `src/UniXNU`)
- **`drivers/Adreno740/NativeAdrenoABI.h` (ABI v2)**:
  - `AGXAccelerator` `0x4147` tunnel selector `0` (magic `0x4e544e4c`), 18 external methods (`Query=1`, `BoAlloc=2`, `BoMap=3`, `BoFree=4`, `Submit=5`, `WaitFence=6`, `GetTimestamp=7`, `GetStatus=8`, `SetMetadata=9`, `GetMetadata=10`, `CreateQueue=11`, `CloseQueue=12`, `BoCpuMap=13`, `BoCpuUnmap=14`, `GetDeviceInfo=15`, `BoImport=16`, `SetPriority=17`, `Note=18`).
  - `NativeAdrenoAbiMaxBuffers = 128`, `NativeAdrenoParamsHostImport = 1`, `NativeAdrenoParamsOwnedCoherent = 2`, `NativeAdrenoParamsMemoryPressure = 4`.
- **`drivers/GopFramebuffer/NativeGOPWire.h` (v1)**:
  - `3048x2032@120Hz`, `NGP_BGRX8888 = 1`, `NGP_RGBA16F_LINEAR = 2`, `NGP_RGBA16F_ENCODED = 3`.
  - Methods: `NGP_METHOD_MODE = 0`, `NGP_METHOD_PRESENT = 1`, `NGP_METHOD_WAIT_SWAP = 2`, `NGP_METHOD_COMPLETE_SWAP = 3`; client memory type `NGP_MEMORY_SCANOUT_RW = 1`.

---

## 2. Shader Compiler (`MSL -> AIR -> SPIR-V -> NIR -> IR3`) Zero-`m2v-runtime` Audit

### 2.1 Stage-by-Stage Ownership
| Stage | Provider | `m2v-runtime` / Turnip Dep? | Coverage / Notes |
| --- | --- | --- | --- |
| **MSL / Stitched DAG -> AIR** | Apple system `/System/Library/PrivateFrameworks/MTLCompiler.framework/Versions/Current/MTLCompiler` (`dlopen` in-process) | **None** | Full macOS 27.3 MSL 3.x + stitched function DAGs; proven in `NativeBridgeMetalFrontend.mm:660-835`. |
| **AIR / `.metallib` -> SPIR-V** | **Two distinct codebases on VM** (see §2.2 below) | **Zero Vulkan / zero `m2v-runtime` / zero Turnip** | Blueprint §二 explicitly retains `AIR -> SPIR-V -> NIR -> IR3` until Milestone 0B proves whether direct `AIR -> NIR` is needed. |
| **SPIR-V -> NIR -> IR3** | Mesa `85fda3b36405` static compiler archives (`libvtn.a`, `libnir.a`, `libcompiler.a`, `libfreedreno_ir3.a`, `libir3encode.a`, `libfreedreno_common.a`, `libmesa_util.a`, etc.) | **None** (`libvulkan_*.a` and `libvulkan_freedreno.dylib` NOT linked) | Prebuilt `arm64e` archives already verified on VM. |

### 2.2 Critical Finding on AIR Frontend (`kits/AirNir` vs `metal2vulkan` Compiler Crate)
1. **`kits/AirNir/` (`UniXNU`, MIT)**:
   - `Library.c` is a clean zero-dependency C11 `MTLB` / `.metallib` container parser & SHA-256 verifier (reusable directly).
   - **However**, `Frontend.cpp` is explicitly a *"strict straight-line vertex/fragment AIR frontend"* supporting only 12 ops (`AIR_EQ/UGT/OR/AND/SELECT/FADD/FSUB/FMUL/FDIV/FMA/FMA_FINITE_NSZ/FSAT`), **no compute**, **no textures/samplers**, **no CFG/loops**, **no atomics/barriers**, **no YCbCr/MSAA**, and links `libLLVM`. It is **insufficient** for macOS desktop, `ShengApiBoundary`, or WebGPU.
2. **Compiler-only `metal2vulkan` + `metal2vulkan-air` crates (`crates/metal2vulkan`, `crates/metal2vulkan-air`)**:
   - In `.cache/gpu-reference/metal2vulkan`, the **`metal2vulkan-runtime`** Vulkan execution runtime crate is **completely separate** from the compiler crates (`metal2vulkan-air` depends only on `sha2`; `metal2vulkan` default features depend only on `metal2vulkan-air`, `sha2`, `serde_json` — `ash` is optional and OFF, zero Vulkan loader, zero Turnip).
   - **Recommendation for `cpp/compiler-shim` / `NativeMetal`**:
     - **Phase 2–3**: Either consume the pure compiler library (`AIR -> SPIR-V`) in-process or precompile via offline tool, feeding SPIR-V directly into Mesa `libvtn.a` -> `libnir.a` -> `libfreedreno_ir3.a` through `cpp/compiler-shim` (C ABI returning raw IR3 bytecode + reflection metadata to Rust), with **ZERO `metal2vulkan-runtime`** and **ZERO `libvulkan_freedreno.dylib`**.
     - **Post-Milestone 0B**: Only replace `AIR -> SPIR-V` with a full `AIR -> NIR` frontend if Milestone 0B proves the compiler chain is the root cause of FP16 non-doubling.

### 2.3 Verified `arm64e` Mesa Static Compiler Archives on VM
Already built for `arm64e-apple-macos27.0` (`-Dbuildtype=release -Db_ndebug=true`, Mesa commit `85fda3b36405bcaea8bffc64aa4f2651dc90770d`) at:
`MESA_ARM64E=~/Developer/UniXNU-build/experiments/gpu-golden-capture/work/mesa-tu-macos27`

All verified `Non-fat file ... is architecture: arm64e` via `lipo -info`:
- `$MESA_ARM64E/src/compiler/spirv/libvtn.a`
- `$MESA_ARM64E/src/compiler/nir/libnir.a`
- `$MESA_ARM64E/src/compiler/libcompiler.a`
- `$MESA_ARM64E/src/freedreno/ir3/libfreedreno_ir3.a`
- `$MESA_ARM64E/src/freedreno/isa/libir3encode.a`
- `$MESA_ARM64E/src/freedreno/isa/libir3decode.a` (optional, diagnostics only)
- `$MESA_ARM64E/src/freedreno/common/libfreedreno_common.a`
- `$MESA_ARM64E/src/freedreno/fdl/libfreedreno_layout.a` (UBWC/tile layout helpers if needed)
- `$MESA_ARM64E/src/util/libmesa_util.a`
- `$MESA_ARM64E/src/c11/impl/libmesa_util_c11.a`
- `$MESA_ARM64E/src/util/libmesa_util_simd.a`
- `$MESA_ARM64E/src/util/blake3/libblake3.a`
- **Exclude**: all `src/vulkan/**` archives and `libvulkan_freedreno.dylib`.

Header include paths (source + generated build dir):
- `MESA_SRC=~/Developer/UniXNU-build/experiments/m2v-upstream-minimal/.cache/mesa-work`
- `-I $MESA_SRC/include -I $MESA_SRC/src -I $MESA_SRC/src/compiler -I $MESA_SRC/src/compiler/nir -I $MESA_SRC/src/freedreno -I $MESA_SRC/src/freedreno/ir3`
- `-I $MESA_ARM64E/src -I $MESA_ARM64E/src/compiler/nir -I $MESA_ARM64E/src/freedreno/ir3 -I $MESA_ARM64E/src/freedreno/isa`

To rebuild ONLY these compiler archives cleanly without building `libvulkan_freedreno.dylib`:
```sh
ninja -C "$MESA_ARM64E" -j6 \
  src/compiler/spirv/libvtn.a src/compiler/nir/libnir.a src/compiler/libcompiler.a \
  src/freedreno/ir3/libfreedreno_ir3.a src/freedreno/isa/libir3encode.a \
  src/freedreno/common/libfreedreno_common.a src/freedreno/fdl/libfreedreno_layout.a \
  src/util/libmesa_util.a src/c11/impl/libmesa_util_c11.a src/util/libmesa_util_simd.a \
  src/util/blake3/libblake3.a
```

---

## 3. Exact `arm64e` VM Build & Link Invocation Spec

Assumes `source ~/Developer/UniXNU-build/build-env.sh` (Xcode 26.6 `17F113`, `rustc 1.98.0` with `rust-src`, `llvm-objcopy` from `/usr/local/opt/llvm/bin`).

```sh
set -euo pipefail
source "$HOME/Developer/UniXNU-build/build-env.sh"

SDK="$(xcrun --sdk macosx --show-sdk-path)"
TRIPLE="arm64e-apple-macos27.0"
OBJCOPY="/usr/local/opt/llvm/bin/llvm-objcopy"
UNIXNU_CORE="$HOME/Developer/UniXNU-build/experiments/native-metal-gpu-debug"
OUT_BUNDLE="$HOME/Developer/UniXNU-build/inputs/native-metal-v2/NativeAdrenoMetal.bundle"
WORK="$HOME/Developer/UniXNU-build/PATCH/gpu-debug/out/v2-link-work"
mkdir -p "$WORK" "$OUT_BUNDLE/Contents/MacOS" "$OUT_BUNDLE/Contents/Resources"

# 1. Cross-compile Rust core (metal-plan + backend-xnu-adreno + FFI staticlib) for arm64e
RUSTC_BOOTSTRAP=1 MACOSX_DEPLOYMENT_TARGET=27.0 \
  cargo +1.98.0 build --release \
    -Z build-std=std,panic_unwind \
    --target arm64e-apple-darwin \
    --manifest-path "$NATIVE_METAL_SRC/rust/Cargo.toml" \
    -p native-metal-v2-ffi \
    --target-dir "$WORK/cargo-target"
RUST_LIB="$WORK/cargo-target/arm64e-apple-darwin/release/libnative_metal_v2_ffi.a"

# 2. Rename Rust C callback imports to PAC-signing wrappers (Contract 4)
RUST_LIB_PAC="$WORK/libnative_metal_v2_ffi_pac.a"
"$OBJCOPY" \
  --redefine-sym=_pthread_create=_nmb_pac_pthread_create \
  --redefine-sym=__tlv_atexit=_nmb_pac_tlv_atexit \
  --redefine-sym=_atexit=_nmb_pac_atexit \
  --redefine-sym=___cxa_atexit=_nmb_pac_cxa_atexit \
  --redefine-sym=__dyld_register_func_for_add_image=_nmb_pac_dyld_register_func_for_add_image \
  --redefine-sym=__Unwind_Backtrace=_nmb_pac_Unwind_Backtrace \
  --redefine-sym=_dlsym=_nmb_pac_dlsym \
  "$RUST_LIB" "$RUST_LIB_PAC"

# 3. Compile PAC boundary (V2: zero Vulkan headers/wrappers), C++ PM4 emitter, and compiler shim
xcrun --sdk macosx clang -target "$TRIPLE" -isysroot "$SDK" -O2 -g -fstack-protector-strong \
  -std=c11 -Wall -Wextra -Werror \
  -c "$NATIVE_METAL_SRC/objc/NativeAdrenoMetalV2/RustPacBoundary.c" -o "$WORK/RustPacBoundary.o"

xcrun --sdk macosx clang++ -target "$TRIPLE" -isysroot "$SDK" -O2 -g -fstack-protector-strong \
  -std=c++20 -Wall -Wextra -Werror \
  -I "$NATIVE_METAL_SRC/schema/include" \
  -I "$NATIVE_METAL_SRC/cpp/pm4-a740/include" \
  -I "$NATIVE_METAL_SRC/cpp/pm4-a740/third_party/mesa-registers/generated" \
  -c "$NATIVE_METAL_SRC/cpp/pm4-a740/src/"*.cpp # -> archive into $WORK/libpm4_a740.a

# 4. Link arm64e MH_BUNDLE executable (zero libvulkan_freedreno, emit link map for PAC rewrite)
EXE="$OUT_BUNDLE/Contents/MacOS/NativeAdrenoMetal"
xcrun --sdk macosx clang++ -target "$TRIPLE" -isysroot "$SDK" -O2 -g -fstack-protector-strong \
  -std=c++20 -fobjc-arc -Wno-deprecated-declarations -bundle \
  -I "$UNIXNU_CORE/drivers/Adreno740" \
  -I "$UNIXNU_CORE/drivers/GopFramebuffer" \
  -I "$NATIVE_METAL_SRC/schema/include" \
  -x objective-c++ "$NATIVE_METAL_SRC/objc/NativeAdrenoMetalV2/"*.mm \
  -x none \
  "$WORK/RustPacBoundary.o" "$RUST_LIB_PAC" "$WORK/libpm4_a740.a" "$WORK/libcompiler_shim.a" \
  "$MESA_ARM64E/src/freedreno/ir3/libfreedreno_ir3.a" \
  "$MESA_ARM64E/src/freedreno/isa/libir3encode.a" \
  "$MESA_ARM64E/src/freedreno/common/libfreedreno_common.a" \
  "$MESA_ARM64E/src/compiler/spirv/libvtn.a" \
  "$MESA_ARM64E/src/compiler/nir/libnir.a" \
  "$MESA_ARM64E/src/compiler/libcompiler.a" \
  "$MESA_ARM64E/src/util/libmesa_util.a" \
  "$MESA_ARM64E/src/c11/impl/libmesa_util_c11.a" \
  "$MESA_ARM64E/src/util/libmesa_util_simd.a" \
  "$MESA_ARM64E/src/util/blake3/libblake3.a" \
  -Wl,-dead_strip -Wl,-map,"$WORK/NativeAdrenoMetal.map" \
  -lobjc -lz -framework Foundation -framework Metal -framework IOSurface \
  -F "$SDK/System/Library/PrivateFrameworks" -framework IOGPU -framework IOKit \
  -o "$EXE"

# 5. Rewrite Rust indirect branches (blr/br Xn -> nmb_pac_call_xN) BEFORE strip & codesign!
python3 "$UNIXNU_CORE/scripts/rust-pac-rewrite.py" \
  "$EXE" "$WORK/NativeAdrenoMetal.map" libnative_metal_v2_ffi_pac.a

# 6. Strip, emit Info.plist + gpu-build.json, 4 KiB-page ad-hoc sign & verify
strip -x "$EXE"
codesign --force --sign - --pagesize 4096 \
  --identifier org.blu-sharky.NativeAdrenoMetal "$OUT_BUNDLE"
codesign --verify --strict "$OUT_BUNDLE"
otool -L "$EXE"   # MUST show zero libvulkan / Turnip / m2v dylibs

# 7. Validate & package via isolated gpu-debug
bash "$HOME/Developer/UniXNU-build/build_gpu-debug-package.command" \
  --backend native-v2 --native-metal-bundle "$OUT_BUNDLE" --check
```

---

## 4. Clean Zero-Vulkan `RustPacBoundary_v2.c` Template (Drop-in for `NativeMetal/objc/NativeAdrenoMetalV2/RustPacBoundary.c`)

Strips all `<vulkan/vulkan.h>` and debug-messenger wrappers from the legacy bridge while preserving:
- All 30 `nmb_pac_call_x0..x29` `xpaci; br` trampolines required by `scripts/rust-pac-rewrite.py`.
- All 6 standard C runtime callback signing wrappers (`_pthread_create`, `__tlv_atexit`, `_atexit`, `___cxa_atexit`, `__dyld_register_func_for_add_image`, `__Unwind_Backtrace`) plus `_dlsym` hard-refusal guard for Vulkan loader symbols.
- `nmb_pac_sign_fn(void *fn)` helper for ObjC++ -> Rust completion/retirement callbacks (Contract 4).

```c
// SPDX-License-Identifier: MIT
// Zero-Vulkan arm64e PAC boundary between NativeMetal Rust core and macOS 27.3 ObjC++ / system libs.
#include <ptrauth.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unwind.h>
#include <mach-o/dyld.h>

#define NMB_STRIP(f) ptrauth_strip((void *)(f), ptrauth_key_function_pointer)
#define NMB_SIGN(f) ptrauth_sign_unauthenticated(NMB_STRIP(f), ptrauth_key_function_pointer, 0)

// ---- Rust -> C: indirect branch stripping trampolines (used by scripts/rust-pac-rewrite.py) ----
#define NMB_CALL(n) __attribute__((naked, used, visibility("default"))) void nmb_pac_call_x##n(void) \
    { __asm__ volatile("xpaci x" #n "\n\tbr x" #n); }
NMB_CALL(0)  NMB_CALL(1)  NMB_CALL(2)  NMB_CALL(3)  NMB_CALL(4)  NMB_CALL(5)  NMB_CALL(6)  NMB_CALL(7)  NMB_CALL(8)  NMB_CALL(9)
NMB_CALL(10) NMB_CALL(11) NMB_CALL(12) NMB_CALL(13) NMB_CALL(14) NMB_CALL(15) NMB_CALL(16) NMB_CALL(17) NMB_CALL(18) NMB_CALL(19)
NMB_CALL(20) NMB_CALL(21) NMB_CALL(22) NMB_CALL(23) NMB_CALL(24) NMB_CALL(25) NMB_CALL(26) NMB_CALL(27) NMB_CALL(28) NMB_CALL(29)

// ---- Explicit helper for ObjC++ -> Rust completion / retirement callbacks (Contract 4) ----
void *nmb_pac_sign_fn(void *fn) {
    return fn ? NMB_SIGN(fn) : NULL;
}

// ---- C -> Rust: standard C runtime imports renamed via llvm-objcopy ----
int nmb_pac_pthread_create(pthread_t *thread, const pthread_attr_t *attr, void *start, void *arg) {
    return pthread_create(thread, attr, (void *(*)(void *))NMB_SIGN(start), arg);
}
void nmb_pac_tlv_atexit(void *destructor, void *object) {
    _tlv_atexit((void (*)(void *))NMB_SIGN(destructor), object);
}
int nmb_pac_atexit(void *function) {
    return atexit((void (*)(void))NMB_SIGN(function));
}
extern int __cxa_atexit(void (*function)(void *), void *argument, void *shared_object);
int nmb_pac_cxa_atexit(void *function, void *argument, void *shared_object) {
    return __cxa_atexit((void (*)(void *))NMB_SIGN(function), argument, shared_object);
}
void nmb_pac_dyld_register_func_for_add_image(void *function) {
    _dyld_register_func_for_add_image((void (*)(const struct mach_header *, intptr_t))NMB_SIGN(function));
}
_Unwind_Reason_Code nmb_pac_Unwind_Backtrace(void *trace, void *context) {
    return _Unwind_Backtrace((_Unwind_Trace_Fn)NMB_SIGN(trace), context);
}
void *nmb_pac_dlsym(void *handle, const char *name) {
    // Defense-in-depth: refuse any Vulkan/Turnip loader lookup in NativeAdrenoMetalV2.
    if (name && (!strcmp(name, "vkGetInstanceProcAddr") || !strcmp(name, "vk_icdGetInstanceProcAddr"))) {
        return NULL;
    }
    return dlsym(handle, name);
}
```
