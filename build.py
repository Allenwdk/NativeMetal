#!/usr/bin/env python3
"""Build the isolated gpu-debug profile for NativeMetal (Adreno 740); --check never builds the image."""
from pathlib import Path
import argparse
import fcntl
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tomllib
import types

BASE = Path.home() / 'Developer/UniXNU-build'
ROOT = BASE / 'experiments/native-metal-gpu-debug'
ORIGINAL = BASE / 'src/UniXNU'
M2V_WORKTREE = BASE / 'experiments/m2v-upstream-minimal'
DEVICE_SOURCE = BASE / 'src/device'
DEVICE = BASE / 'experiments/sheng-gpu-debug'
CONTROL = BASE / 'PATCH/gpu-debug'
CONFIG = CONTROL / 'build.toml'
BRANCH = 'feat/native-metal-gpu-debug'
DEFAULT_NATIVE_BUNDLE_CANDIDATES = (
    BASE / 'inputs/native-metal-v2/NativeAdrenoMetal.bundle',
    BASE / 'inputs/native-metal-v2/NativeAdrenoMetalV2.bundle',
)


def require(ok, reason):
    if not ok:
        raise SystemExit('[ERROR] ' + reason)


def git(repo, *args):
    return subprocess.check_output(['git', '--work-tree=' + str(repo),
                                    '-C', str(repo), *args], text=True).strip()


def git_has_commit(repo, rev):
    return subprocess.run(['git', '-C', str(repo), 'cat-file', '-e', f'{rev}^{{commit}}'],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def run(command, **kwargs):
    print('+', ' '.join(map(str, command)), flush=True)
    subprocess.run(list(map(str, command)), check=True, **kwargs)


def submodules(source, target, secondary=None):
    for row in git(target, 'ls-files', '--stage').splitlines():
        metadata, relative = row.split('\t', 1)
        mode, pin, _ = metadata.split()
        if mode != '160000':
            continue
        destination = target / relative
        if (destination / '.git').exists():
            require(git(destination, 'rev-parse', 'HEAD') == pin, f'Submodule revision differs: {destination}')
            continue
        candidates = [source / relative]
        if secondary is not None:
            candidates.append(secondary / relative)
        chosen = None
        for cand in candidates:
            if (cand / '.git').exists() and git_has_commit(cand, pin):
                chosen = cand
                break
        require(chosen is not None, f'Missing source checkout containing commit {pin} for {relative}')
        destination.parent.mkdir(parents=True, exist_ok=True)
        run(['git', '--work-tree=' + str(chosen), '-C', chosen,
             'worktree', 'add', '--detach', destination, pin])


def link_inputs(source, destination):
    require(source.is_dir(), f'Missing preserved inputs: {source}')
    if destination.is_symlink():
        require(destination.resolve() == source.resolve(), f'Unexpected input link: {destination}')
    elif destination.exists():
        require(destination.is_dir(), f'Unexpected input path: {destination}')
    else:
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.symlink_to(source, target_is_directory=True)


def resolve_native_bundle(cli_path):
    if cli_path:
        return Path(cli_path).expanduser().resolve()
    env_path = os.environ.get('NATIVE_METAL_V2_BUNDLE')
    if env_path:
        return Path(env_path).expanduser().resolve()
    for cand in DEFAULT_NATIVE_BUNDLE_CANDIDATES:
        if cand.is_dir():
            return cand.resolve()
    return DEFAULT_NATIVE_BUNDLE_CANDIDATES[0]


def validate_native_metal_bundle(bundle_path):
    """Strict zero-fallback validation for NativeAdrenoMetalV2 bundle (no m2v / Turnip)."""
    require(bundle_path.is_dir(),
            f'NativeAdrenoMetalV2 bundle not found at {bundle_path}. '
            'Provide --native-metal-bundle PATH or set NATIVE_METAL_V2_BUNDLE. '
            'Refusing silent fallback to m2v/Turnip!')
    exe = bundle_path / 'Contents/MacOS/NativeAdrenoMetal'
    require(exe.is_file(), f'Missing arm64e executable in NativeAdrenoMetalV2 bundle: {exe}')
    header = exe.read_bytes()[:16]
    magic, cputype, subtype = (int.from_bytes(header[0:4], 'little'),
                               int.from_bytes(header[4:8], 'little'),
                               int.from_bytes(header[8:12], 'little'))
    require((magic, cputype, subtype & 0xffffff) == (0xfeedfacf, 0x100000c, 2),
            f'NativeAdrenoMetalV2 executable must be arm64e Mach-O: {exe}')

    forbidden = [str(p.relative_to(bundle_path)) for p in bundle_path.rglob('*')
                 if p.is_file() and any(tok in p.name.lower() for tok in ('libvulkan', 'metal2vulkan', 'm2v'))]
    require(not forbidden, f'Forbidden m2v/Turnip files inside NativeAdrenoMetalV2 bundle: {forbidden}')

    meta_path = bundle_path / 'Contents/Resources/gpu-build.json'
    require(meta_path.is_file(), f'Missing Contents/Resources/gpu-build.json in {bundle_path}')
    meta = json.loads(meta_path.read_text())
    require(meta.get('backend') == 'native_adreno740',
            f'gpu-build.json must declare "backend": "native_adreno740" (got {meta.get("backend")!r})')
    require(meta.get('m2v_runtime') is False, 'gpu-build.json must declare "m2v_runtime": false')
    require(meta.get('turnip_runtime') is False, 'gpu-build.json must declare "turnip_runtime": false')

    run(['/usr/bin/codesign', '--verify', '--strict', bundle_path])
    detail = subprocess.run(['/usr/bin/codesign', '--display', '--verbose=4', str(bundle_path)],
                            check=True, capture_output=True, text=True).stderr
    require(bool(re.search(r'^Page size=4096$', detail, re.M)),
            f'NativeAdrenoMetalV2 bundle must be 4 KiB-page signed: {bundle_path}')
    match = re.search(r'^CDHash=([0-9a-f]{40})$', detail, re.M)
    require(bool(match), f'NativeAdrenoMetalV2 bundle has no CDHash: {bundle_path}')
    return dict(path=str(bundle_path), cdhash=match[1], gpu_build=meta)


def isolated_overlay(backend_mode, native_bundle_path):
    generator = BASE / 'PATCH/macos-user-policy/prepare-overlay.py'
    text = generator.read_text()
    replacements = {
        "root = base / 'src/UniXNU'": 'root = Path(' + repr(str(ROOT)) + ')',
        "device = base / 'src/device'": 'device = Path(' + repr(str(DEVICE)) + ')',
        "personal = base / 'PATCH/macos-user-policy'": 'personal = Path(' + repr(str(CONTROL / 'policy')) + ')',
    }
    for old, new in replacements.items():
        require(text.count(old) == 1, 'Private overlay generator changed; inspect before building: ' + old)
        text = text.replace(old, new)
    (CONTROL / 'policy').mkdir(parents=True, exist_ok=True)
    exec(compile(text, str(generator), 'exec'), {'__name__': 'gpu_debug_policy', '__file__': str(generator)})

    generated = CONTROL / 'policy/scripts/build-boot-runtime.py'
    compiled = generated.read_text()

    if backend_mode == 'native-v2':
        # Decouple completely from metal2vulkan / Turnip in native-v2 mode (zero silent fallback).
        plugin_re = re.compile(r'def build_plugin\(target\):.*?(?=\ndef build_boot_shims\()', re.S)
        require(len(plugin_re.findall(compiled)) == 1, 'build_plugin(target) anchor changed in build-boot-runtime.py')
        native_plugin_fn = f'''def build_plugin(target):
    """gpu-debug native-v2 stager: packages NativeAdrenoMetalV2 directly with zero m2v/Turnip dependencies."""
    if target != 'macos27':
        raise SystemExit('gpu-debug native-v2 only supports macos27')
    source_bundle = Path({str(native_bundle_path)!r})
    if not (source_bundle / 'Contents/MacOS/NativeAdrenoMetal').is_file():
        raise SystemExit('Missing NativeAdrenoMetalV2 bundle at ' + str(source_bundle) + ' (no silent m2v fallback)')
    for p in source_bundle.rglob('*'):
        if p.is_file() and any(tok in p.name.lower() for tok in ('libvulkan', 'metal2vulkan', 'm2v')):
            raise SystemExit('Forbidden m2v/Turnip artifact inside NativeAdrenoMetalV2 bundle: ' + str(p))
    out_dir = ROOT / 'build/native-metal-v2-plugin-macos27'
    if out_dir.exists():
        shutil.rmtree(out_dir)
    dest_bundle = out_dir / 'NativeAdrenoMetal.bundle'
    shutil.copytree(source_bundle, dest_bundle, symlinks=False)
    optional_sc = source_bundle.parent / 'Shader Cache.app'
    if optional_sc.is_dir():
        shutil.copytree(optional_sc, out_dir / 'Shader Cache.app', symlinks=False)
    return out_dir

'''
        compiled = plugin_re.sub(native_plugin_fn, compiled, count=1)
        old_addon_call = "script('make-gpu-addon.py', '--publish', '--no-daemon', *extra, candidate,"
        new_addon_call = "script('make-gpu-addon.py', '--publish', '--no-daemon', '--allow-no-shader-cache', *extra, candidate,"
        require(compiled.count(old_addon_call) == 1, 'make-gpu-addon.py call anchor changed')
        compiled = compiled.replace(old_addon_call, new_addon_call, 1)
    else:
        expected = (ROOT / 'scripts/build-boot-runtime.py').read_text()
        require(expected.count("def build_plugin(target):") == compiled.count("def build_plugin(target):") == 1,
                'The baseline runtime builder was not preserved')

    payload_dir = CONTROL / 'payload/Library'
    require((payload_dir / 'LaunchAgents/local.gpu-debug.runner.plist').is_file(), 'gpu-debug LaunchAgent is missing')
    require((payload_dir / 'LaunchDaemons/local.gpu-debug.awake.plist').is_file(), 'gpu-debug awake LaunchDaemon is missing')
    anchor = "        if trust is not None and (request.get('wifi_tool') or bluetooth_report is not None or appsync_report is not None\n"
    require(compiled.count(anchor) == 1, 'Runtime trust-cache anchor changed')

    payload_identity = {str(p.relative_to(payload_dir)): hashlib.sha256(p.read_bytes()).hexdigest()
                        for p in sorted(payload_dir.rglob('*')) if p.is_file()}
    hook = f'''        if request.get('target') == 'macos27' and addon is not None:
            import hashlib as gpu_hashlib
            gpu_library = Path({str(payload_dir)!r})
            for req_bin in (
                'Application Support/PersonalPatches/gpu-debug/GpuDebugRunner',
                'Application Support/PersonalPatches/gpu-debug/ShengApiBoundary',
            ):
                if not (gpu_library / req_bin).is_file():
                    raise SystemExit('The gpu-debug binary has not been built: ' + req_bin)
            for relative, digest in {payload_identity!r}.items():
                if gpu_hashlib.sha256((gpu_library / relative).read_bytes()).hexdigest() != digest:
                    raise SystemExit('Stale gpu-debug payload: ' + relative)
            candidate = work / 'gpu-debug-addon.bin'
            script('addon-add-dir.py', addon, candidate, 'Library', gpu_library)
            addon = out / 'gpu-debug-addon.bin'
            candidate.replace(addon)
'''
    compiled = compiled.replace(anchor, hook + anchor)
    compile(compiled, str(generated), 'exec')
    generated.write_text(compiled)
    return generated


def load_package_helper():
    path = CONTROL / 'package.py'
    text = path.read_text()
    module = types.ModuleType('gpu_debug_package')
    module.__file__ = str(path)
    exec(compile(text, str(path), 'exec'), module.__dict__)
    require(module.ROOT == ROOT, 'Package helper points to the wrong core')
    return module


def verify_arm64e_macho(binary):
    header = binary.read_bytes()[:16]
    magic, cputype, subtype = (int.from_bytes(header[0:4], 'little'),
                               int.from_bytes(header[4:8], 'little'),
                               int.from_bytes(header[8:12], 'little'))
    require((magic, cputype, subtype & 0xffffff) == (0xfeedfacf, 0x100000c, 2),
            f'Expected arm64e Mach-O binary: {binary}')


def build_runner():
    bin_dir = CONTROL / 'payload/Library/Application Support/PersonalPatches/gpu-debug'
    bin_dir.mkdir(parents=True, exist_ok=True)
    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()

    # 1. Build & 4K-sign GpuDebugRunner
    runner_bin = bin_dir / 'GpuDebugRunner'
    run(['xcrun', '--sdk', 'macosx', 'clang++', '-std=c++17', '-target', 'arm64e-apple-macos26.0',
         '-isysroot', sdk, '-fobjc-arc', '-O2', '-Wall', '-Wextra', '-Wno-deprecated-declarations',
         '-framework', 'Cocoa', '-framework', 'ApplicationServices', '-framework', 'IOKit',
         '-framework', 'Metal', '-framework', 'QuartzCore', '-framework', 'IOSurface',
         '-framework', 'CoreVideo',
         CONTROL / 'GpuDebugRunner.mm', '-o', runner_bin])
    run(['/usr/bin/codesign', '--force', '--sign', '-', '--pagesize', '4096',
         '--identifier', 'local.gpu-debug.runner',
         '--entitlements', CONTROL / 'entitlements.plist', runner_bin])
    run(['/usr/bin/codesign', '--verify', '--strict', runner_bin])
    signed = subprocess.check_output(['/usr/bin/codesign', '--display', '--entitlements', ':-', runner_bin],
                                     stderr=subprocess.PIPE)
    require(plistlib.loads(signed) == plistlib.loads((CONTROL / 'entitlements.plist').read_bytes()),
            'The gpu-debug runner GUI entitlements were not preserved')
    verify_arm64e_macho(runner_bin)
    runner_bin.chmod(0o755)

    # 2. Build & 4K-sign ShengApiBoundary
    boundary_bin = bin_dir / 'ShengApiBoundary'
    run(['xcrun', '--sdk', 'macosx', 'clang++', '-std=c++17', '-target', 'arm64e-apple-macos26.0',
         '-isysroot', sdk, '-fobjc-arc', '-O2', '-Wall', '-Wno-deprecated-declarations',
         '-framework', 'Cocoa', '-framework', 'Metal', '-framework', 'QuartzCore',
         '-framework', 'IOSurface', '-framework', 'CoreVideo', '-framework', 'ImageIO',
         CONTROL / 'ShengApiBoundary.mm', '-o', boundary_bin])
    run(['/usr/bin/codesign', '--force', '--sign', '-', '--pagesize', '4096',
         '--identifier', 'local.gpu-debug.apiboundary', boundary_bin])
    run(['/usr/bin/codesign', '--verify', '--strict', boundary_bin])
    verify_arm64e_macho(boundary_bin)
    boundary_bin.chmod(0o755)

    matrix_html = bin_dir / 'browser-gpu-matrix.html'
    require(matrix_html.is_file(), f'Missing Browser GPU Matrix HTML payload: {matrix_html}')
    tracked = (
        CONTROL / 'GpuDebugRunner.mm',
        CONTROL / 'ShengApiBoundary.mm',
        CONTROL / 'entitlements.plist',
        matrix_html,
        runner_bin,
        boundary_bin,
    )
    identity = {str(p.relative_to(CONTROL)): hashlib.sha256(p.read_bytes()).hexdigest() for p in tracked}
    (CONTROL / 'runner-build.json').write_text(json.dumps(identity, indent=2) + '\n')
    print('PASS - built & 4K-signed GpuDebugRunner and ShengApiBoundary (arm64e)', flush=True)


def main():
    os.environ['UNIXNU_PRUNE_AEA'] = '1'
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true',
                        help='prepare isolated inputs and check wiring; do not compile or package')
    parser.add_argument('--build-runner-only', action='store_true',
                        help='compile & 4K-sign GpuDebugRunner and ShengApiBoundary only')
    parser.add_argument('--backend', choices=('native-v2', 'baseline-m2v'), default='native-v2',
                        help='GPU backend mode (default: native-v2, zero silent fallback)')
    parser.add_argument('--native-metal-bundle', type=str, default=None,
                        help='Path to signed NativeAdrenoMetalV2 bundle (or set NATIVE_METAL_V2_BUNDLE)')
    parser.add_argument('--release-no-sampling', action='store_true',
                        help='Disable diag/gpu-trace/gpu-timeline/log-video/cs-exact kernel sampling for 06_FINAL_ACCEPTANCE_MATRIX release_no_sampling parity (keeps autoreset=360 + SHLOG001 + identical NativeAdrenoMetal.bundle ABI)')
    args = parser.parse_args()

    CONTROL.mkdir(parents=True, exist_ok=True)
    with (CONTROL / 'build.lock').open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit('[ERROR] This gpu-debug build is already running')

        if args.build_runner_only:
            build_runner()
            return

        require((ROOT / '.git').exists(), f'Missing isolated UniXNU worktree: {ROOT}')
        require((DEVICE / '.git').exists(), f'Missing isolated device worktree: {DEVICE}')
        require(git(ROOT, 'branch', '--show-current') == BRANCH, f'Expected {BRANCH}: {ROOT}')
        require(git(DEVICE, 'branch', '--show-current') == BRANCH, f'Expected {BRANCH}: {DEVICE}')
        require(not git(ROOT, 'status', '--porcelain'), f'Uncommitted changes in {ROOT}')

        # Populate isolated submodules cleanly without mutating src/UniXNU or experiments/m2v-upstream-minimal.
        submodules(ORIGINAL, ROOT, secondary=M2V_WORKTREE)
        submodules(DEVICE_SOURCE, DEVICE)

        wifi = DEVICE / 'drivers/Ath12kWifi'
        original_wifi = DEVICE_SOURCE / 'drivers/Ath12kWifi'
        require((wifi / 'tools/source-lock.json').read_bytes() == (original_wifi / 'tools/source-lock.json').read_bytes(),
                'Wi-Fi source locks differ')
        deps = wifi / 'deps'
        if deps.is_dir() and not deps.is_symlink() and not any(deps.iterdir()):
            deps.rmdir()
        if not deps.exists():
            run([sys.executable, original_wifi / 'tools/fetch-sources.py', '--check'])
            deps.symlink_to(original_wifi / 'deps', target_is_directory=True)
        run([sys.executable, wifi / 'tools/fetch-sources.py', '--check'])

        board_path = DEVICE / 'board.toml'
        board_text = board_path.read_text()
        board = tomllib.loads(board_text)
        timeout = board['os_overrides']['macos-27.3-26C5035r']['payload']['timeout']
        require(timeout in (-1, 10), 'Unexpected isolated menu timeout')
        if timeout == -1:
            old = '"timeout" = -1'
            require(board_text.count(old) == 1, 'Expected one macOS manual timeout')
            board_text = board_text.replace(old, '"timeout" = 10')
        updated, count = re.subn(r'(?m)^"?unixnu"?\s*=.*$', '"unixnu" = ' + json.dumps(str(ROOT)), board_text)
        require(count == 1, 'Expected one board package core path')
        if updated != board_text:
            board_path.write_text(updated)

        link_inputs(DEVICE_SOURCE / '.cache/firmware', DEVICE / '.cache/firmware')
        link_inputs(ORIGINAL / 'out/feeds', ROOT / 'out/feeds')
        if (ORIGINAL / 'out/ipsw').is_dir():
            link_inputs(ORIGINAL / 'out/ipsw', ROOT / 'out/ipsw')
        elif (M2V_WORKTREE / 'out/ipsw').is_dir():
            link_inputs(M2V_WORKTREE / 'out/ipsw', ROOT / 'out/ipsw')
        for directory in ('feeds', 'ipsw'):
            link_inputs(ROOT / 'out' / directory, CONTROL / 'out' / directory)

        native_bundle = resolve_native_bundle(args.native_metal_bundle)
        native_bundle_info = None
        if args.backend == 'native-v2':
            if native_bundle.is_dir():
                native_bundle_info = validate_native_metal_bundle(native_bundle)
            elif not args.check:
                # Hard refuse without silent fallback!
                validate_native_metal_bundle(native_bundle)

        settings = tomllib.loads((BASE / 'inputs/build-configs/debug.toml').read_text())['build']
        settings['device'] = str(DEVICE)
        settings['out'] = str(CONTROL / 'out')
        settings['boot_menu_theme'] = 'oc-like'
        gpu_arg = 'gpu=v2' if args.backend == 'native-v2' else 'gpu=m2v'
        build_type = 'release_no_sampling' if args.release_no_sampling else 'debug_diagnostic'
        strip_prefixes = ('m2v-dev=', 'build-tag=', 'autoreset=', 'diag-export=', 'gpu-backend=', 'gpu=',
                          'gpu-timeline=', 'cs-exact=', 'cs-profile=', 'boot-ui-trace=', 'gpu-ns=')
        if args.release_no_sampling:
            strip_prefixes = strip_prefixes + ('diag=', 'gpu-trace=', 'log-video=')
            extra_args = ['gpu-timeline=0', 'gpu-ns=1',
                          'build-tag=gpu-debug', 'autoreset=360', gpu_arg]
        else:
            extra_args = ['build-tag=gpu-debug', 'autoreset=360', gpu_arg]
        settings['kernel_args'] = [
            a for a in settings['kernel_args']
            if not a.startswith(strip_prefixes)
        ] + extra_args
        require(settings['target'] == 'DEBUG', 'Expected DEBUG target')
        if args.release_no_sampling:
            for forbidden in ('diag=1', 'gpu-trace=1', 'log-video=1', 'boot-ui-trace=1'):
                require(forbidden not in settings['kernel_args'],
                        f'Forbidden sampling/tracing arg leaked into --release-no-sampling: {forbidden}')
            require({'log=1', 'vc-text=1', 'storage-probe=1', 'log-gpu=1', 'gpu-owned-coherent=1',
                     'gpu-timeline=0', 'gpu-ns=1'} <= set(settings['kernel_args']),
                    'Required release_no_sampling flags are missing')
        else:
            require({'log=1', 'vc-text=1', 'storage-probe=1', 'diag=1', 'gpu-trace=1'} <= set(settings['kernel_args']),
                    'Required debug logging is missing')
        require('autoreset=360' in settings['kernel_args'], 'The gpu-debug 6-minute watchdog is missing')

        seed = Path(settings['data_ramdisk'])
        require(seed.is_file(), 'Auto-login Data seed is missing')
        with seed.open('rb') as stream:
            require(hashlib.file_digest(stream, 'sha256').hexdigest() ==
                    'a4818f57ae7bb392df2d29369bffa4ff6fd14069c9d6f4e4c4678437bcb84bae',
                    'Auto-login Data seed changed')

        CONFIG.write_text('[build]\n' + ''.join(f'{key} = {json.dumps(value)}\n' for key, value in settings.items()))
        overlay = isolated_overlay(args.backend, native_bundle)

        platform_seed = (BASE / 'inputs/preserved-26C5035r/platform-seed.txt').read_text().strip()
        require(len(platform_seed) == 8 and all(c in '0123456789abcdefABCDEF' for c in platform_seed),
                'Preserved platform seed is invalid')
        os.environ['UNIXNU_UNIQUE_CHIP_ID'] = platform_seed

        helper = load_package_helper()
        ctx = helper.context(CONFIG)
        require(ctx.root == ROOT and ctx.device == DEVICE, 'Build context selected an old checkout')
        from unixnu.payload import check_args
        extra = list(ctx.args.kernel_arg or [])
        names = {a.split('=', 1)[0] for a in extra}
        final = extra + [a for a in ctx.board['payload'].get('kernel_args', []) if a.split('=', 1)[0] not in names]
        check_args(final)
        check_args(final + ctx.board['payload'].get('install', {}).get('confirm_args', []))
        require(not any(a.startswith('m2v-dev=') for a in final), 'Developer access leaked into gpu-debug')
        require({'autoreset=360', 'build-tag=gpu-debug', gpu_arg} <= set(final),
                'gpu-debug flags are missing')
        require('build-tag=bot-debug' not in final, 'bot-debug tag leaked into gpu-debug')
        require(ctx.board['payload']['timeout'] == 10, 'Final menu timeout differs')
        require((getattr(ctx.args, 'boot_menu_theme', None) or 'default').lower() == 'oc-like',
                'Expected boot_menu_theme = "oc-like" in gpu-debug')
        require(Path(ctx.args.out) == CONTROL / 'out', 'The output is not isolated')
        require((DEVICE / 'scripts/build-boot-runtime.py').resolve() == overlay,
                'Runtime overlay does not point to PATCH/gpu-debug/policy')

        print('Core:', git(ROOT, 'rev-parse', '--short', 'HEAD'), f'({BRANCH})', flush=True)
        print('Device:', git(DEVICE, 'rev-parse', '--short', 'HEAD'), f'({BRANCH})', flush=True)
        print('Backend mode:', args.backend, flush=True)
        print('Build type:', build_type, flush=True)
        print('Profile kernel_args:', ' '.join(settings['kernel_args']), flush=True)
        if args.backend == 'native-v2':
            if native_bundle_info:
                print('NativeAdrenoMetalV2 bundle: READY', native_bundle_info['path'],
                      'CDHash=' + native_bundle_info['cdhash'], flush=True)
            else:
                print('NativeAdrenoMetalV2 bundle: NOT_STAGED_YET (expected at', native_bundle,
                      '- full build will refuse without silent fallback)', flush=True)
        print('Boot menu theme:', getattr(ctx.args, 'boot_menu_theme', None) or 'default', flush=True)
        print('gpu-debug - 10s menu - auto-login - autoreset=360 - GPU/TestUFO/ShengApiBoundary/YCbCr diagnostics', flush=True)
        print('Configuration:', CONFIG, flush=True)

        if args.check:
            print('PASS - isolated gpu-debug inputs and wiring checked; no compilation or boot packaging started', flush=True)
            return

        build_runner()
        overlay = isolated_overlay(args.backend, native_bundle)
        env = dict(os.environ)
        context = helper.prepare_tree(CONFIG, env)
        require((context.tree / 'scripts/build-boot-runtime.py').read_bytes() == overlay.read_bytes(),
                'Assembled runtime builder is stale')
        if args.backend == 'native-v2' and native_bundle_info:
            rt_dir = context.work / 'runtime'
            stamp = rt_dir / 'native-metal-v2.cdhash'
            if rt_dir.exists() and (not stamp.is_file() or stamp.read_text().strip() != native_bundle_info['cdhash']):
                print('Invalidating stale runtime/ cache for updated NativeAdrenoMetalV2 bundle:', native_bundle_info['cdhash'], flush=True)
                shutil.rmtree(rt_dir)
        helper.run([sys.executable, ROOT / 'unixnu', 'release', '--os', 'macos-27', '--config', CONFIG, '--no-deps'], env=env)
        if args.backend == 'native-v2' and native_bundle_info:
            (context.work / 'runtime/native-metal-v2.cdhash').write_text(native_bundle_info['cdhash'] + '\n')
        image = helper.qualify(context)
        result = helper.verify(context, image, False, backend_mode=args.backend,
                               expected_native_bundle=native_bundle_info, build_type=build_type)
        print('PASS - gpu-debug boot image:', image, flush=True)
        print('SHA256:', result['sha256'], flush=True)


if __name__ == '__main__':
    try:
        main()
    except subprocess.CalledProcessError as error:
        print(f'[ERROR] Build step exited with status {error.returncode}', file=sys.stderr)
        raise SystemExit(error.returncode if error.returncode > 0 else 1)
