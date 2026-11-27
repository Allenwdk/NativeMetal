#!/usr/bin/env python3
"""Build & validate the standalone arm64e NativeAdrenoMetalV2.bundle (zero m2v-runtime / zero Turnip).

Modes:
  --check-env              Verify all VM toolchains, SDK private IOGPU, PAC rewriter, and prebuilt
                           arm64e Mesa compiler static archives without compiling.
  --source DIR --dry-run   Run --check-env, inspect NativeMetal source layout, and print build steps.
  --source DIR             Full arm64e build -> inputs/native-metal-v2/NativeAdrenoMetal.bundle +
                           strict zero-m2v-runtime/zero-Turnip post-link audit.
"""
from pathlib import Path
import argparse
import hashlib
import json
import os
import plistlib
import re
import shutil
import tarfile
import subprocess
import sys

BASE = Path.home() / 'Developer/UniXNU-build'
UNIXNU_CORE = BASE / 'experiments/native-metal-gpu-debug'
DEFAULT_OUT = BASE / 'inputs/native-metal-v2/NativeAdrenoMetal.bundle'
DEFAULT_MESA_ARM64E = BASE / 'experiments/gpu-golden-capture/work/mesa-tu-macos27'
DEFAULT_MESA_SRC = BASE / 'experiments/m2v-upstream-minimal/.cache/mesa-work'
DEFAULT_WORK = BASE / 'PATCH/gpu-debug/out/v2-link-work'
EXPECTED_MESA_COMMIT = '85fda3b36405bcaea8bffc64aa4f2651dc90770d'
TRIPLE = 'arm64e-apple-macos27.0'
RUST_TRIPLE = 'arm64e-apple-darwin'

# Only Mesa compiler/IR3 static archives — strictly NO src/vulkan/** or libvulkan_freedreno.dylib!
MESA_COMPILER_ARCHIVES = (
    'src/freedreno/ir3/libfreedreno_ir3.a',
    'src/freedreno/isa/libir3encode.a',
    'src/freedreno/isa/libir3decode.a',
    'src/freedreno/common/libfreedreno_common.a',
    'src/freedreno/fdl/libfreedreno_layout.a',
    'src/compiler/spirv/libvtn.a',
    'src/compiler/nir/libnir.a',
    'src/compiler/libcompiler.a',
    'src/compiler/isaspec/libisaspec.a',
    'src/util/libmesa_util.a',
    'src/c11/impl/libmesa_util_c11.a',
    'src/util/libmesa_util_simd.a',
    'src/util/blake3/libblake3.a',
    'src/util/libxmlconfig.a',
)

PAC_RENAMES = {
    '_pthread_create': '_nmb_pac_pthread_create',
    '__tlv_atexit': '_nmb_pac_tlv_atexit',
    '_atexit': '_nmb_pac_atexit',
    '___cxa_atexit': '_nmb_pac_cxa_atexit',
    '__dyld_register_func_for_add_image': '_nmb_pac_dyld_register_func_for_add_image',
    '__Unwind_Backtrace': '_nmb_pac_Unwind_Backtrace',
    '_dlsym': '_nmb_pac_dlsym',
}

FORBIDDEN_DYLIB_PATTERNS = (
    'libvulkan',
    'metal2vulkan',
    'freedreno',
    'turnip',
    'm2v',
)

FORBIDDEN_SYMBOL_REGEXES = (
    re.compile(r'metal2vulkan_runtime', re.I),
    re.compile(r'^_?vk(Create|Destroy|Allocate|Free|Queue|Cmd|GetInstanceProcAddr|GetDeviceProcAddr|_icd)'),
    re.compile(r'^_?tu_(device|queue|cmd|cs|bo|image|pipeline|shader|vk)'),
)


def require(ok, msg):
    if not ok:
        raise SystemExit('[ERROR] ' + msg)


def capture(cmd, env=None):
    return subprocess.check_output([str(c) for c in cmd], text=True, env=env).strip()


def run(cmd, env=None, cwd=None):
    print('+', ' '.join(map(str, cmd)), flush=True)
    subprocess.run([str(c) for c in cmd], check=True, env=env, cwd=cwd)


def find_tool(name, extra_paths=()):
    for cand in (*extra_paths, shutil.which(name) or ''):
        if cand and Path(cand).is_file():
            return str(Path(cand))
    return None


def check_env(mesa_arm64e: Path, mesa_src: Path):
    checks = {}
    errors = []

    def record(key, ok, detail):
        checks[key] = {'ok': bool(ok), 'detail': detail}
        if not ok:
            errors.append(f'{key}: {detail}')

    # 1. Xcode / SDK / Private IOGPU
    try:
        sdk = capture(['xcrun', '--sdk', 'macosx', '--show-sdk-path'])
        clang = capture(['xcrun', '--sdk', 'macosx', '--find', 'clang'])
        clangxx = capture(['xcrun', '--sdk', 'macosx', '--find', 'clang++'])
        ar_tool = capture(['xcrun', '--sdk', 'macosx', '--find', 'ar'])
        strip_tool = capture(['xcrun', '--sdk', 'macosx', '--find', 'strip'])
        otool = capture(['xcrun', '--sdk', 'macosx', '--find', 'otool'])
        nm_tool = capture(['xcrun', '--sdk', 'macosx', '--find', 'nm'])
        lipo = capture(['xcrun', '--sdk', 'macosx', '--find', 'lipo'])
        iogpu = Path(sdk) / 'System/Library/PrivateFrameworks/IOGPU.framework/IOGPU.tbd'
        record('xcode_sdk', Path(sdk).is_dir(), sdk)
        record('clang', Path(clang).is_file(), clang)
        record('clang++', Path(clangxx).is_file(), clangxx)
        record('iogpu_tbd', iogpu.is_file(), str(iogpu))
    except Exception as exc:
        sdk = clang = clangxx = ar_tool = strip_tool = otool = nm_tool = lipo = ''
        record('xcode_sdk', False, str(exc))

    # 2. Rust 1.98.0 + rust-src + cargo
    cargo = find_tool('cargo', (str(Path.home() / '.cargo/bin/cargo'),))
    rustup = find_tool('rustup', (str(Path.home() / '.cargo/bin/rustup'),))
    rustc = find_tool('rustc', (str(Path.home() / '.cargo/bin/rustc'),))
    record('cargo', bool(cargo), cargo or 'missing')
    if rustup and rustc:
        try:
            ver = capture([rustc, '+1.98.0', '--version'])
            comps = capture([rustup, 'component', 'list', '--installed', '--toolchain', '1.98.0-x86_64-apple-darwin']).splitlines()
            has_src = any(c.startswith('rust-src') for c in comps)
            record('rustc_1_98', '1.98.0' in ver, ver)
            record('rust_src_1_98', has_src, ', '.join(comps))
        except Exception as exc:
            record('rustc_1_98', False, str(exc))
    else:
        record('rustc_1_98', False, 'rustup or rustc missing')

    # 3. llvm-objcopy + codesign + rust-pac-rewrite.py
    objcopy = find_tool('llvm-objcopy', ('/usr/local/opt/llvm/bin/llvm-objcopy', '/opt/homebrew/opt/llvm/bin/llvm-objcopy'))
    record('llvm_objcopy', bool(objcopy), objcopy or 'missing')
    codesign = find_tool('codesign', ('/usr/bin/codesign',))
    record('codesign', bool(codesign), codesign or 'missing')
    pac_rewriter = UNIXNU_CORE / 'scripts/rust-pac-rewrite.py'
    record('rust_pac_rewrite', pac_rewriter.is_file(), str(pac_rewriter))

    # 4. Kernel wire ABI headers (read-only)
    abi_h = UNIXNU_CORE / 'drivers/Adreno740/NativeAdrenoABI.h'
    gop_h = UNIXNU_CORE / 'drivers/GopFramebuffer/NativeGOPWire.h'
    record('native_adreno_abi_h', abi_h.is_file(), str(abi_h))
    record('native_gop_wire_h', gop_h.is_file(), str(gop_h))

    # 5. Mesa compiler source commit pin + prebuilt arm64e static archives
    if (mesa_src / '.git').exists():
        mesa_rev = capture(['git', '-C', mesa_src, 'rev-parse', 'HEAD'])
        record('mesa_src_pin', mesa_rev == EXPECTED_MESA_COMMIT, f'{mesa_rev} (expected {EXPECTED_MESA_COMMIT})')
    else:
        record('mesa_src_pin', False, f'missing Mesa source checkout at {mesa_src}')

    archive_paths = []
    bad_archives = []
    for rel in MESA_COMPILER_ARCHIVES:
        p = mesa_arm64e / rel
        if not p.is_file():
            bad_archives.append(f'{rel}: missing')
            continue
        info = capture([lipo, '-info', p]) if lipo else ''
        if 'arm64e' not in info:
            bad_archives.append(f'{rel}: not arm64e ({info})')
            continue
        archive_paths.append(p)
    record('mesa_arm64e_compiler_archives', len(bad_archives) == 0,
           f'{len(archive_paths)}/{len(MESA_COMPILER_ARCHIVES)} arm64e archives verified'
           if not bad_archives else '; '.join(bad_archives))

    report = {
        'ok': len(errors) == 0,
        'errors': errors,
        'checks': checks,
        'tools': {
            'sdk': sdk, 'clang': clang, 'clang++': clangxx, 'ar': ar_tool,
            'strip': strip_tool, 'otool': otool, 'nm': nm_tool, 'lipo': lipo,
            'cargo': cargo, 'llvm_objcopy': objcopy, 'codesign': codesign,
            'rust_pac_rewrite': str(pac_rewriter),
        },
        'mesa_archives': [str(p) for p in archive_paths],
    }
    return report


def audit_post_link_macho(exe: Path, otool: str, nm_tool: str):
    """Strict zero-m2v-runtime / zero-Turnip post-link Mach-O hygiene validator."""
    header = exe.read_bytes()[:16]
    magic, cputype, subtype = (int.from_bytes(header[0:4], 'little'),
                               int.from_bytes(header[4:8], 'little'),
                               int.from_bytes(header[8:12], 'little'))
    require((magic, cputype, subtype & 0xffffff) == (0xfeedfacf, 0x100000c, 2),
            f'Linked executable is not arm64e Mach-O: {exe}')

    deps = capture([otool, '-L', exe]).splitlines()[1:]
    bad_deps = []
    for line in deps:
        dep = line.strip().split(' ', 1)[0]
        if any(tok in dep.lower() for tok in FORBIDDEN_DYLIB_PATTERNS):
            bad_deps.append(dep)
        elif not (dep.startswith('/System/Library/') or dep.startswith('/usr/lib/')):
            bad_deps.append(f'non-system dylib: {dep}')
    require(not bad_deps, f'Forbidden dylib linkage in NativeAdrenoMetalV2: {bad_deps}')

    undef_syms = capture([nm_tool, '-u', exe]).splitlines()
    exported_syms = capture([nm_tool, '-gU', exe]).splitlines()
    bad_syms = []
    for line in undef_syms + exported_syms:
        sym = line.strip().split()[-1] if line.strip() else ''
        if any(rx.search(sym) for rx in FORBIDDEN_SYMBOL_REGEXES):
            bad_syms.append(sym)
    require(not bad_syms, f'Forbidden m2v-runtime/Vulkan/Turnip symbols in NativeAdrenoMetalV2: {sorted(set(bad_syms))[:20]}')
    return {'dylibs': [l.strip().split(' ', 1)[0] for l in deps if l.strip()], 'forbidden_symbols': 0}


def build_bundle(source: Path, out_bundle: Path, mesa_arm64e: Path, mesa_src: Path,
                 rust_crate: str, work: Path, dry_run: bool, air_cache_tar: Path | None = None):
    env_report = check_env(mesa_arm64e, mesa_src)
    require(env_report['ok'], 'VM environment check failed: ' + '; '.join(env_report['errors']))
    tools = env_report['tools']

    require(source.is_dir(), f'NativeMetal source dir not found: {source}')
    objc_dir = source / 'objc/NativeAdrenoMetalV2'
    pm4_dir = source / 'cpp/pm4-a740'
    shim_dir = source / 'cpp/compiler-shim'
    schema_inc = source / 'schema/include'
    rust_manifest = source / 'Cargo.toml'
    if not rust_manifest.is_file():
        rust_manifest = source / 'rust/Cargo.toml'
    pac_c = objc_dir / 'RustPacBoundary.c'

    mm_files = sorted(objc_dir.glob('*.mm')) if objc_dir.is_dir() else []
    pm4_srcs = sorted((pm4_dir / 'src').glob('*.cpp')) if (pm4_dir / 'src').is_dir() else []
    shim_srcs = sorted(p for p in (shim_dir / 'src').glob('*') if p.suffix in ('.c', '.cpp')) if (shim_dir / 'src').is_dir() else []

    require(rust_manifest.is_file(), f'Missing Cargo.toml in {source}')
    require(schema_inc.is_dir(), f'Missing schema/include in {source}')
    require(pac_c.is_file(), f'Missing {pac_c} (see NATIVE_METAL_V2_LINK_CONTRACT.md for zero-Vulkan template)')
    require(bool(mm_files), f'No Objective-C++ (.mm) files found in {objc_dir}')
    require(bool(pm4_srcs), f'No C++ sources found in {pm4_dir / "src"}')

    driver_rev = 'unknown'
    if (source / '.git').exists():
        driver_rev = capture(['git', '-C', source, 'rev-parse', 'HEAD'])
    elif (source / '.driver-rev').is_file():
        driver_rev = (source / '.driver-rev').read_text().strip()

    print(json.dumps({
        'mode': 'dry-run' if dry_run else 'build',
        'source': str(source),
        'driver_rev': driver_rev,
        'rust_manifest': str(rust_manifest),
        'rust_crate': rust_crate,
        'objc_mm_count': len(mm_files),
        'pm4_cpp_count': len(pm4_srcs),
        'compiler_shim_count': len(shim_srcs),
        'out_bundle': str(out_bundle),
    }, indent=2), flush=True)
    if dry_run:
        print('PASS - dry-run verified VM environment and NativeMetal source layout', flush=True)
        return

    work.mkdir(parents=True, exist_ok=True)
    obj_dir = work / 'objs'
    if obj_dir.exists():
        shutil.rmtree(obj_dir)
    obj_dir.mkdir(parents=True)

    # 1. Build Rust arm64e staticlib
    cargo_env = dict(os.environ, RUSTC_BOOTSTRAP='1', MACOSX_DEPLOYMENT_TARGET='27.0')
    cargo_target = work / 'cargo-target'
    run([tools['cargo'], '+1.98.0', 'build', '--release', '-Z', 'build-std=std,panic_unwind',
         '--target', RUST_TRIPLE, '--manifest-path', rust_manifest, '-p', rust_crate,
         '--target-dir', cargo_target], env=cargo_env)
    lib_stem = rust_crate.replace('-', '_')
    rust_lib = cargo_target / RUST_TRIPLE / 'release' / f'lib{lib_stem}.a'
    require(rust_lib.is_file(), f'Expected Rust staticlib not found: {rust_lib}')

    # 2. Rename C callback imports in Rust archive to PAC wrappers
    rust_lib_pac = work / f'lib{lib_stem}_pac.a'
    run([tools['llvm_objcopy'], *[f'--redefine-sym={a}={b}' for a, b in PAC_RENAMES.items()],
         rust_lib, rust_lib_pac])

    # 3. Compile RustPacBoundary.c, cpp/pm4-a740, cpp/compiler-shim
    common_flags = ['-target', TRIPLE, '-isysroot', tools['sdk'], '-O2', '-g', '-fstack-protector-strong']
    pac_obj = obj_dir / 'RustPacBoundary.o'
    run([tools['clang'], *common_flags, '-std=c11', '-Wall', '-Wextra', '-Werror', '-c', pac_c, '-o', pac_obj])

    pm4_objs = []
    pm4_inc = [
        '-I', schema_inc,
        '-I', pm4_dir / 'include',
        '-I', pm4_dir / 'third_party/mesa-registers/generated',
        '-I', pm4_dir / 'third_party/mesa-registers',
    ]
    for src in pm4_srcs:
        obj = obj_dir / f'pm4_{src.stem}.o'
        run([tools['clang++'], *common_flags, '-std=c++20', '-Wall', '-Wextra', '-Werror',
             *pm4_inc, '-c', src, '-o', obj])
        pm4_objs.append(obj)
    pm4_lib = work / 'libpm4_a740.a'
    pm4_lib.unlink(missing_ok=True)
    run([tools['ar'], 'rcs', pm4_lib, *pm4_objs])

    mesa_inc = [
        '-isystem', mesa_src / 'include',
        '-isystem', mesa_src / 'src',
        '-isystem', mesa_src / 'src/compiler',
        '-isystem', mesa_src / 'src/compiler/nir',
        '-isystem', mesa_src / 'src/compiler/spirv',
        '-isystem', mesa_src / 'src/freedreno',
        '-isystem', mesa_src / 'src/freedreno/common',
        '-isystem', mesa_src / 'src/freedreno/ir3',
        '-isystem', mesa_arm64e / 'src',
        '-isystem', mesa_arm64e / 'src/compiler',
        '-isystem', mesa_arm64e / 'src/compiler/nir',
        '-isystem', mesa_arm64e / 'src/compiler/spirv',
        '-isystem', mesa_arm64e / 'src/freedreno/ir3',
        '-isystem', mesa_arm64e / 'src/freedreno/isa',
    ]
    shim_objs = []
    mesa_abi_defs = ['-DHAVE_FUNC_ATTRIBUTE_PACKED=1', '-DNDEBUG', '-DUTIL_ARCH_LITTLE_ENDIAN=1', '-DUTIL_ARCH_BIG_ENDIAN=0', '-DHAVE_PTHREAD=1', '-DHAVE_TIMESPEC_GET=1', '-DHAVE_STRUCT_TIMESPEC=1']
    for src in shim_srcs:
        obj = obj_dir / f'shim_{src.stem}.o'
        if src.suffix == '.c':
            run([tools['clang'], *common_flags, '-std=c11', '-DNM_COMPILER_HAS_MESA=1', *mesa_abi_defs,
                 '-I', schema_inc, '-I', shim_dir / 'include', *mesa_inc, '-c', src, '-o', obj])
        else:
            run([tools['clang++'], *common_flags, '-std=c++20', '-DNM_COMPILER_HAS_MESA=1', *mesa_abi_defs,
                 '-I', schema_inc, '-I', shim_dir / 'include', *mesa_inc, '-c', src, '-o', obj])
        shim_objs.append(obj)
    shim_lib = None
    if shim_objs:
        shim_lib = work / 'libcompiler_shim.a'
        shim_lib.unlink(missing_ok=True)
        run([tools['ar'], 'rcs', shim_lib, *shim_objs])

    # Optional zero-m2v/zero-libLLVM Apple AIR -> NIR -> IR3 compiler library (cpp/air-to-nir)
    air_dir = source / 'cpp/air-to-nir'
    air_lib = None
    air_srcs = sorted(p for p in (air_dir / 'src').glob('*.cpp')) if (air_dir / 'src').is_dir() else []
    if air_srcs:
        air_objs = []
        for src in air_srcs:
            obj = obj_dir / f'air_{src.stem}.o'
            run([tools['clang++'], *common_flags, '-std=c++20', '-Wall', '-Wextra', '-Werror',
                 '-DNM_AIR_HAS_MESA=1', *mesa_abi_defs,
                 '-I', schema_inc, '-I', air_dir / 'include', '-I', air_dir / 'src',
                 *mesa_inc, '-c', src, '-o', obj])
            air_objs.append(obj)
        air_lib = work / 'libair_to_nir.a'
        air_lib.unlink(missing_ok=True)
        run([tools['ar'], 'rcs', air_lib, *air_objs])

    # 4. Link arm64e MH_BUNDLE
    if out_bundle.exists():
        shutil.rmtree(out_bundle)
    code_dir = out_bundle / 'Contents/MacOS'
    res_dir = out_bundle / 'Contents/Resources'
    code_dir.mkdir(parents=True)
    res_dir.mkdir(parents=True)
    exe = code_dir / 'NativeAdrenoMetal'
    link_map = work / 'NativeAdrenoMetal.map'

    link_cmd = [
        tools['clang++'], *common_flags, '-std=c++20', '-fobjc-arc', '-Wno-deprecated-declarations', '-bundle',
        '-I', UNIXNU_CORE / 'drivers/Adreno740',
        '-I', UNIXNU_CORE / 'drivers/GopFramebuffer',
        '-I', schema_inc,
        '-I', objc_dir,
        *(['-I', air_dir / 'include'] if (air_dir / 'include').is_dir() else []),
        '-x', 'objective-c++', *mm_files,
        '-x', 'none',
        pac_obj, rust_lib_pac, pm4_lib,
        *([shim_lib] if shim_lib else []),
        *([air_lib] if air_lib else []),
        *env_report['mesa_archives'],
        '-Wl,-dead_strip', f'-Wl,-map,{link_map}',
        '-lobjc', '-lz',
        '-framework', 'Foundation', '-framework', 'Metal', '-framework', 'IOSurface',
        '-F', f'{tools["sdk"]}/System/Library/PrivateFrameworks', '-framework', 'IOGPU', '-framework', 'IOKit',
        '-o', exe,
    ]
    run(link_cmd)

    # 5. Rewrite Rust indirect branches BEFORE strip & codesign; keep dSYM beside bundle, not inside ramdisk
    run([sys.executable, tools['rust_pac_rewrite'], exe, link_map, rust_lib_pac.name])
    run([tools['strip'], '-x', exe])
    dsym = code_dir / 'NativeAdrenoMetal.dSYM'
    if dsym.exists():
        dsym_dst = out_bundle.parent / 'NativeAdrenoMetal.dSYM'
        shutil.rmtree(dsym_dst, ignore_errors=True)
        shutil.move(str(dsym), str(dsym_dst))

    # 6. Emit Info.plist + gpu-build.json + 4 KiB-page codesign
    (out_bundle / 'Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'org.blu-sharky.NativeAdrenoMetal',
        'CFBundleExecutable': 'NativeAdrenoMetal',
        'CFBundlePackageType': 'BNDL',
        'CFBundleVersion': '1',
        'CFBundleShortVersionString': '1',
        'LSMinimumSystemVersion': '27.0',
        'NSPrincipalClass': 'NativeAdrenoMetalDevice',
    }, fmt=plistlib.FMT_XML))

    air_cache_entries = 0
    air_cache_tar_sha256 = None
    if air_cache_tar is not None:
        require(air_cache_tar.is_file(), f'Missing --air-cache-tar: {air_cache_tar}')
        air_cache_tar_sha256 = hashlib.sha256(air_cache_tar.read_bytes()).hexdigest()
        cache_dst = res_dir / 'air-cache'
        cache_dst.mkdir(parents=True, exist_ok=True)
        with tarfile.open(air_cache_tar, 'r:*') as tf:
            for member in tf.getmembers():
                rel = Path(member.name)
                require(not rel.is_absolute() and '..' not in rel.parts,
                        f'Unsafe tar member path in air-cache: {member.name}')
                require(member.isfile() or member.isdir(),
                        f'Unsupported non-regular tar member in air-cache: {member.name}')
                target = cache_dst / rel
                if member.isdir():
                    target.mkdir(parents=True, exist_ok=True)
                else:
                    target.parent.mkdir(parents=True, exist_ok=True)
                    src_f = tf.extractfile(member)
                    require(src_f is not None, f'Cannot extract {member.name}')
                    target.write_bytes(src_f.read())
                    target.chmod(0o644)
                    if target.suffix == '.nmir3':
                        air_cache_entries += 1
        require(air_cache_entries > 0, f'No .nmir3 entries found in {air_cache_tar}')
        print(f'Seeded {air_cache_entries} precompiled .nmir3 entries into {cache_dst}', flush=True)

    hygiene = audit_post_link_macho(exe, tools['otool'], tools['nm'])
    gpu_build = {
        'backend': 'native_adreno740',
        'driver': 'NativeAdrenoMetalV2',
        'driver_rev': driver_rev,
        'target': 'macos27',
        'mesa_compiler_commit': EXPECTED_MESA_COMMIT,
        'm2v_runtime': False,
        'turnip_runtime': False,
        'unsigned_executable_sha256': hashlib.sha256(exe.read_bytes()).hexdigest(),
        'linked_dylibs': hygiene['dylibs'],
        'air_cache_entries': air_cache_entries,
        'air_cache_tar_sha256': air_cache_tar_sha256,
    }
    (res_dir / 'gpu-build.json').write_text(json.dumps(gpu_build, indent=2) + '\n')

    run([tools['codesign'], '--force', '--sign', '-', '--pagesize', '4096',
         '--identifier', 'org.blu-sharky.NativeAdrenoMetal', out_bundle])
    run([tools['codesign'], '--verify', '--strict', out_bundle])
    sig = subprocess.run([tools['codesign'], '--display', '--verbose=4', str(out_bundle)],
                         check=True, capture_output=True, text=True).stderr
    require(bool(re.search(r'^Page size=4096$', sig, re.M)), 'Signature must use 4 KiB pages')
    cdhash = re.search(r'^CDHash=([0-9a-f]{40})$', sig, re.M)[1]
    receipt = {
        **gpu_build,
        'cdhash': cdhash,
        'signed_executable_sha256': hashlib.sha256(exe.read_bytes()).hexdigest(),
    }
    (out_bundle.parent / 'bundle-receipt.json').write_text(json.dumps(receipt, indent=2) + '\n')
    print(f'PASS - built & verified NativeAdrenoMetalV2 bundle at {out_bundle} (CDHash={cdhash})', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, help='Path to NativeMetal repository checkout')
    parser.add_argument('--out', type=Path, default=DEFAULT_OUT, help='Output NativeAdrenoMetal.bundle path')
    parser.add_argument('--air-cache-tar', type=Path, default=None, help='Optional precompiled .nmir3 tar.gz to seed into Contents/Resources/air-cache')
    parser.add_argument('--mesa-arm64e', type=Path, default=DEFAULT_MESA_ARM64E, help='Prebuilt arm64e Mesa compiler build dir')
    parser.add_argument('--mesa-src', type=Path, default=DEFAULT_MESA_SRC, help='Pinned Mesa source checkout')
    parser.add_argument('--work', type=Path, default=DEFAULT_WORK, help='Temporary build/link directory')
    parser.add_argument('--rust-crate', default='native-metal-v2-ffi', help='Rust staticlib package name')
    parser.add_argument('--check-env', action='store_true', help='Verify VM build environment only')
    parser.add_argument('--dry-run', action='store_true', help='Verify VM environment + source layout without building')
    args = parser.parse_args()

    if args.check_env:
        report = check_env(args.mesa_arm64e, args.mesa_src)
        print(json.dumps(report, indent=2))
        if not report['ok']:
            raise SystemExit(1)
        print('PASS - macOS VM environment is ready for NativeAdrenoMetalV2 arm64e builds')
        return

    require(args.source is not None, '--source <NativeMetal_checkout> is required unless --check-env is set')
    build_bundle(args.source.expanduser().resolve(), args.out.expanduser().resolve(),
                 args.mesa_arm64e.expanduser().resolve(), args.mesa_src.expanduser().resolve(),
                 args.rust_crate, args.work.expanduser().resolve(), args.dry_run,
                 args.air_cache_tar.expanduser().resolve() if args.air_cache_tar else None)


if __name__ == '__main__':
    try:
        main()
    except subprocess.CalledProcessError as error:
        print(f'[ERROR] Command exited with status {error.returncode}', file=sys.stderr)
        raise SystemExit(error.returncode if error.returncode > 0 else 1)
