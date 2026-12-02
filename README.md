# NativeMetal

Standalone native **Metal → Adreno** GPU driver for UniXNU — with **zero** `metal2vulkan`, Vulkan/Turnip runtime, or `libLLVM` dependency.

This fork (`feat/a735-bringup`) tracks upstream [UniXNU/NativeMetal](https://github.com/UniXNU/NativeMetal) (Adreno 740 `0x43050a01` on `sheng` / macOS, and Adreno 750) and adds **Adreno 732 / 735** (`chip_id = 0x43030b00`, Mesa FD735, 1.5 MiB GMEM) and **iPadOS 27 (`arm64e`)** support for Xiaomi Pad 7 (`uke`, Qualcomm SM7675).

## Architecture

```
macOS / iPadOS Metal API (WindowServer / BackBoard / QuartzCore / RenderBox / CoreImage / MPS / Apps)
        │
        ▼
objc/NativeAdrenoMetalV2/        arm64e Objective-C++ Metal frontend bundle (+ PAC trampoline + Uke AIR worker)
        │
        ├──► cpp/air-to-nir/     Direct Apple AIR → Mesa NIR → Adreno 7xx IR3 compiler + atomic Format-v3 disk cache
        │
        ▼
rust/native-metal-v2-ffi/        Checked C ABI bridge (offset-based batch serialization, zero raw pointers)
        │
        ▼
rust/metal-plan/                 Platform-agnostic render-pass / GMEM / UBWC4 / hazard / residency / fence planner
        │
        ├──► cpp/pm4-a740/       Adreno 732/740/750 PM4 command-stream emitter (pinned upstream Mesa XML register headers)
        │
        ├──► rust/backend-xnu-adreno/   XNU NativeAdrenoABI v2 (`AGXAccelerator`) + `GopFramebuffer` scanout backend
        └──► rust/backend-linux-msm/    Linux `/dev/dri/renderD128` (`drm/msm`) hardware test backend
```

## Adreno 732 / 735 (`uke` / iPadOS 27) Support

- **A732 hardware profile**: `chip_id = 0x43030b00` (1.5 MiB GMEM, `0x17a000` GMEM color CCU offset, `0xc0000` SYSMEM color CCU offset) with a hybrid pre-VSC rendering policy — routing 1× persistent `TILE6_3` and unclipped multi-tile 3D passes (`>= 16` draws or depth/stencil-bearing) to SYSMEM + hardware LRZ, while preserving GMEM scissor-union clipping, GMEM pass fusion, and `UBWC_4`/Linear desktop paths (`NATIVE_METAL_PREFER_GMEM_1X=1` overrides).
- **iPadOS 27 frontend & cache worker**: `arm64e-apple-ios27.0` bundle with PAC trampolines (`0 x30 left`), 24A446 frame pacing (`UkeFramePacing.h`), iOS `textureBarrier`, and shared read-only system AIR cache promotion (`UkeAirCacheWorker.mm`).
- **Mobile GPU & game compatibility**: `MTLGPUFamilyApple1/2`, hardware EAC/ETC2 and ASTC (including native ImageIO ATX layout), PVRTC1 CPU-decode compatibility, native separate depth + stencil attachments (`NM_ATT_FLAG_HAS_SEPARATE_STENCIL`), LLVM bitcode v1 AIR metadata decoding, per-lane `f32`-widened fragment derivatives (`dsxpp.1.p`/`dsypp.1.p`), exact NIR-driven SSBO write reflection (`air-to-nir-v23-uke-upstream-5prs`), and disjoint slab write-range tracking.

## Repository Layout

- `schema/`: Cross-language binary contracts (`command_batch.schema`, `resource_contract.schema`, `fence_contract.schema`, `rpc_protocol.schema`) and verified C/C++ + Rust ABI headers.
- `manifests/`: Reproducible hardware, register, and Mesa pin manifests (`mesa_pin.json`, `xnu_mesa_audit.json`, `rd_170_manifest.json`).
- `rust/metal-plan/`: Platform-agnostic Metal execution planner, `O(1)` hazard tracker, aliasing domains, GMEM tile planner, pooled plan arenas, and fence/retirement state machine.
- `rust/native-metal-v2-ffi/`: FFI glue between the Metal bundle, `metal-plan`, `pm4-a740`, and `backend-xnu-adreno`.
- `rust/backend-xnu-adreno/`: XNU `NativeAdrenoABI v2` kernel transport and `GopFramebuffer` presentation backend.
- `rust/backend-linux-msm/`: Linux `drm/msm` ioctl backend plus `devfreq`/OPP/thermal/performance-counter readers for direct silicon verification.
- `rust/runner-tablet/`: Static `musl` BusyBox executor (`pm4-runner`) for live Adreno hardware tests.
- `rust/harness-host/`: Host-side hardware regression and microbenchmark harness (`smoke-3d`, `smoke-frame2`, GMEM/FP16 probes).
- `cpp/pm4-a740/`: Adreno 732/740/750 PM4 emitter (Sysmem + hardware LRZ, GMEM + scissor-union clipping + pass fusion, UBWC4, MSAA 4×, multi-MRT, separate depth/stencil, BC1–BC7 / ETC2 / ASTC, indirect draws, primitive restart) using pinned upstream Mesa headers (`85fda3b36405`).
- `cpp/air-to-nir/`: Direct Apple AIR bitcode → Mesa NIR → Adreno 7xx IR3 compiler (`air-to-nir-v23-uke-upstream-5prs`), Tier-2 argument buffers, stitching graph lowering, and atomic POSIX disk cache.
- `cpp/compiler-shim/`: Thin C ABI shader compilation shim.
- `objc/NativeAdrenoMetalV2/`: macOS / iPadOS `arm64e` Metal bundle (`MTLDevice`, queues, command buffers, render/parallel-render/compute/blit encoders, Tier-2 bindless heaps, `IOSurface` import + GPU shadow backing, `RustPacBoundary.c`, `UkeAirCacheWorker.mm`).
- `linux-busybox/`: Minimal BusyBox initramfs and scripts for RAM-only live Linux `drm/msm` silicon testing.
- `tools/`: Offline ABI/schema checkers, C++ ASan/UBSan + Mesa `cffdump` runners, and Rust↔C++ end-to-end verification scripts.

## Offline Verification

```bash
python3 tools/verify_schemas.py
python3 tools/run_cpp_tests.py
RUSTFLAGS="-D warnings" cargo test --workspace
python3 tools/verify_rust_cpp_e2e.py
python3 cpp/air-to-nir/tools/run_air_tests.py
python3 tools/run_objc_tests.py   # macOS only: ObjC++ runtime against the host-mock FFI
```

## Design Principles

1. **Zero translation runtime**: No `metal2vulkan`, Vulkan ICD/Turnip runtime, or `libLLVM` in any runtime crate, library, or Metal bundle.
2. **Checked cross-language boundaries**: No raw pointers across Rust ↔ C++ or Host ↔ Tablet boundaries; all batch/resource/fence tables use checked relative offsets and generation-tagged GPU addresses.
3. **Hardware-first verification**: Register layouts are pinned directly to upstream Mesa Adreno XML and validated via Mesa `cffdump`, live Linux `drm/msm` silicon regressions, macOS desktop runs on `sheng`, and iPadOS 27 runs on `uke`.
