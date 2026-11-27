# gpu-debug

Isolated `sheng` macOS DEBUG verification configuration for the standalone `NativeMetal` (`NativeAdrenoMetalV2`) driver.
Completely separated from `PATCH/bot-debug`, `src/UniXNU/main`, and `src/device/main`.

## Isolation & Branches
- Core worktree: `~/Developer/UniXNU-build/experiments/native-metal-gpu-debug` (`feat/native-metal-gpu-debug`)
- Device worktree: `~/Developer/UniXNU-build/experiments/sheng-gpu-debug` (`feat/native-metal-gpu-debug`)
- Output directory: `~/Developer/UniXNU-build/PATCH/gpu-debug/out`
- Boot tag & watchdog: `build-tag=gpu-debug`, `autoreset=360` (6-minute auto-reboot watchdog, `BootDiagExport` ~25s before reset; runner hard-stops before `uptime=325s`)
- Backend flag: `gpu=v2` (`--backend native-v2`) (default; strict zero-fallback — refuses packaging if `NativeAdrenoMetalV2` bundle is missing or contains `libvulkan_freedreno.dylib`/`m2v` artifacts) or `--backend baseline-m2v` (explicit A/B opt-in only)

## How `NativeAdrenoMetalV2` Plugs In
Provide the signed `arm64e` bundle (`--native-metal-bundle PATH` or `NATIVE_METAL_V2_BUNDLE=PATH` or default `~/Developer/UniXNU-build/inputs/native-metal-v2/NativeAdrenoMetal.bundle`) containing:
- `Contents/MacOS/NativeAdrenoMetal` (`arm64e` Mach-O, 4 KiB-page codesigned)
- `Contents/Resources/gpu-build.json` with `"backend": "native_adreno740"`, `"m2v_runtime": false`, `"turnip_runtime": false`, and `"driver_rev": "<git-sha>"`
- Zero `libvulkan_freedreno.dylib` / `metal2vulkan` / `m2v` files.

## Commands
```sh
# Preflight wiring check (no compile / no package)
bash "$HOME/Developer/UniXNU-build/build_gpu-debug-package.command" --check

# Compile & 4K-sign GpuDebugRunner + ShengApiBoundary only
bash "$HOME/Developer/UniXNU-build/build_gpu-debug-package.command" --build-runner-only

# Full package build with NativeAdrenoMetalV2 (zero m2v/Turnip)
bash "$HOME/Developer/UniXNU-build/build_gpu-debug-package.command" --backend native-v2 --native-metal-bundle /path/to/NativeAdrenoMetal.bundle

# Explicit A/B baseline build (only if explicitly requested)
bash "$HOME/Developer/UniXNU-build/build_gpu-debug-package.command" --backend baseline-m2v
```

## On-Device Verification Suite (`GpuDebugRunner`)
1. **Backend Identity Gate**: verifies `gpu-backend`, `gpu-build.json`, absence of `libvulkan_freedreno.dylib` in `native-v2`, non-software `MTLCreateSystemDefaultDevice()`, and display mode (`3048x2032@120hz`).
2. **`ShengApiBoundary` (Tier 1)**: runs all 7 bit-exact cases + checks SHA256 against golden reference digests; classifies `probe_tile_pipeline` honestly as `unsupported` (never `pass`).
3. **Live YCbCr NV12 (`420v`) Video**: 8s `IOSurface` -> Metal -> `CAMetalLayer` presentation with full frame-time percentile & 120 Hz deadline stats.
4. **Desktop / WindowServer Smoke**: Terminal, TextEdit, Finder, 3x verified window drag, Control Center panel (10s camera hold).
5. **Browser 120 Hz Test**: launches Safari (and Chromium/Chrome if installed) to `https://testufo.com/`, holds ~22s for camera capture, monitors GPU process health, and records honest reachability (`not_tested` if offline).
6. **Diagnostics**: writes `/Users/Shared/unixnu-test/gpu-debug/<boot>/` and mirrors `graphics-events.log`, `graphics-state.log`, `video-probe.log`, `gpu-debug-report.json`, `api-boundary-report.json`, `ycbcr-probe.json`, and `testufo-report.json` for `prev_boot_log` / `shlog` export.
