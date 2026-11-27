from pathlib import Path
import hashlib
import importlib.util
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import tomllib
import zipfile

BASE = Path('/Users/rinnrei/Developer/UniXNU-build')
ROOT = BASE / 'experiments/native-metal-gpu-debug'
TRANSPORT_ZIP = BASE / 'inputs/preserved-26C5035r/qualified-transport.zip'
STATUS = BASE / 'PATCH/gpu-debug/out/status.json'
sys.path.insert(0, str(ROOT / 'scripts'))
from unixnu.cli import parser
from unixnu.config import Context
from unixnu import boot_template, bootimg, firmware, payload, ramdisk


def update(status, phase, **extra):
    document = dict(status=status, phase=phase, updated=time.time(), **extra)
    STATUS.parent.mkdir(parents=True, exist_ok=True)
    temporary = STATUS.with_suffix('.tmp')
    temporary.write_text(json.dumps(document, indent=2) + '\n')
    temporary.replace(STATUS)
    print('BUILD_STATE', status, phase, flush=True)


def run(command, cwd=ROOT, env=None):
    print('+', ' '.join(map(str, command)), flush=True)
    subprocess.run(list(map(str, command)), cwd=cwd, env=env, check=True)


def sha(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def context(config):
    return Context(parser().parse_args(['status', '--os', 'macos-27', '--config', str(config)]))


def prepare_tree(config, env):
    run([sys.executable, ROOT / 'unixnu', 'tree', '--os', 'macos-27', '--config', config], env=env)
    ctx = context(config)
    receipts = BASE / 'inputs/preserved-26C5035r/verified-root-26C5035r'
    destination = ctx.tree / 'build/verified-root-26C5035r'
    for path in receipts.rglob('*'):
        if not path.is_file():
            continue
        out = destination / path.relative_to(receipts)
        if out.exists() and out.read_bytes() != path.read_bytes():
            raise RuntimeError('Existing root-policy input differs: ' + str(out))
        out.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path, out)
    return ctx


def qualify(ctx):
    raw = ctx.work / 'boot/boot.img'
    raw_shim, raw_firmware, _, _ = boot_template.parse_boot_image(raw.read_bytes())
    with zipfile.ZipFile(TRANSPORT_ZIP) as archive:
        qualified_shim = archive.read('shim.bin')
        trees = archive.read('dtbs.bin')
        metadata = json.loads(archive.read('metadata.json'))
    assert hashlib.sha256(qualified_shim).hexdigest() == metadata['shim_sha256']
    assert hashlib.sha256(trees).hexdigest() == metadata['dtbs_sha256']
    assert len(raw_shim) == len(qualified_shim) == 192
    assert len(raw_firmware) == metadata['fd_size']
    masked_raw, masked_old = bytearray(raw_shim), bytearray(qualified_shim)
    masked_raw[8:32] = masked_old[8:32] = bytes(24)
    assert masked_raw == masked_old, 'The current shim requires separate transport qualification'
    shim = bytearray(raw_shim)
    shim[8:16] = qualified_shim[8:16]
    shim[24:32] = qualified_shim[24:32]
    struct.pack_into('<Q', shim, 16, len(shim) + len(raw_firmware))
    uefi = Path(ctx.args.uefi)
    selected_fd = firmware.fd_path(ctx, uefi, ctx.args.target)
    assert selected_fd.read_bytes() == raw_firmware
    original = boot_template.prepare

    def current_firmware_transport(context, spec, source_firmware):
        assert source_firmware == raw_firmware
        return bytes(shim), source_firmware, trees, metadata['image'], dict(
            carrier_sha256=metadata['carrier_sha256'], current_firmware_sha256=sha(selected_fd))

    boot_template.prepare = current_firmware_transport
    ctx.board['bootimg']['template'] = {'qualified_current_firmware': True}
    output = ctx.work / 'boot/boot-abl-compat.img'
    try:
        bootimg.build(ctx, uefi, selected_fd, None, payload.paths(ctx)[1], output)
    finally:
        boot_template.prepare = original
    result = boot_template.parse_boot_image(output.read_bytes())
    assert result[1] == raw_firmware
    assert result[2] == trees
    return output


def cdhash_of(binary_path):
    signature = subprocess.run(['codesign', '--display', '--verbose=4', str(binary_path)],
                               check=True, capture_output=True, text=True).stderr
    match = re.search(r'^CDHash=([0-9a-f]{40})$', signature, re.M)
    assert match, f'Binary has no CDHash: {binary_path}'
    return match[1]


def verify(ctx, output, developer, backend_mode='native-v2', expected_native_bundle=None, build_type='debug_diagnostic'):
    fat = payload.paths(ctx)[1]
    data = json.loads(payload.paths(ctx)[2].read_text())
    arguments = data['kernel_args'].split()
    assert ('m2v-dev=1' in arguments) == developer
    assert not developer
    if build_type == 'release_no_sampling':
        assert all(value in arguments for value in ['log=1', 'storage-probe=1', 'vc-text=1', 'log-gpu=1',
                                                    'gpu-timeline=0', 'gpu-ns=1'])
        for forbidden_sampling in ('diag=1', 'gpu-trace=1', 'log-video=1', 'boot-ui-trace=1'):
            assert forbidden_sampling not in arguments, f'Sampling arg leaked into release_no_sampling: {forbidden_sampling}'
    else:
        assert all(value in arguments for value in ['log=1', 'storage-probe=1', 'vc-text=1', 'diag=1', 'gpu-trace=1'])
    assert not any(value.startswith('diag-export=') for value in arguments)
    expected_gpu_arg = 'gpu=v2' if backend_mode == 'native-v2' else 'gpu=m2v'
    assert {'autoreset=360', 'build-tag=gpu-debug', expected_gpu_arg} <= set(arguments)
    assert [v for v in arguments if v.startswith('autoreset=')] == ['autoreset=360']
    assert 'build-tag=bot-debug' not in arguments, 'bot-debug tag leaked into gpu-debug'
    assert data['data_ramdisk_sha256'] == 'a4818f57ae7bb392df2d29369bffa4ff6fd14069c9d6f4e4c4678437bcb84bae'

    spec = importlib.util.spec_from_file_location('addon', ROOT / 'scripts/addon-add-dir.py')
    codec = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(codec)

    with tempfile.TemporaryDirectory(prefix='gpu-debug-verify-') as name:
        work = Path(name)

        def copy(relative, fname):
            destination = work / fname
            run(['mcopy', '-i', fat, '::/' + relative, destination])
            return destination

        config = tomllib.loads(copy('EFI/UniXNU/unixnu.toml', 'unixnu.toml').read_text())
        assert config['boot']['timeout'] == 10
        assert config['boot']['default'] == 'xnu'
        expected_theme = (getattr(ctx.args, 'boot_menu_theme', None) or 'default').lower()
        actual_theme = str(config.get('ui', {}).get('theme', 'default')).lower()
        assert actual_theme == expected_theme, f'Expected [ui] theme={expected_theme!r}, got {actual_theme!r}'
        from unixnu.payload import check_args
        for entry in config['entry']:
            if entry.get('type') != 'xnu':
                continue
            assert entry['args'].split() == arguments
            check_args(entry['args'].split() + entry.get('confirm_args', []))

        seed = copy('EFI/UniXNU/Payloads/scratch-data.img', 'data.dbr')
        assert sha(seed) == data['data_ramdisk_sha256']
        addon = copy('EFI/UniXNU/Payloads/kernel.macho.gpuaddon', 'gpuaddon.bin')
        assert sha(addon) == data['gpu_addon_sha256']
        entries = {k: body for k, mode, body in codec.read(addon)}

        resource = 'GPUBundles/NativeAdrenoMetal.bundle/Contents/Resources/gpu-build.json'
        assert resource in entries, 'Missing gpu-build.json in packaged GPU addon'
        gpu_build = json.loads(entries[resource])
        assert 'GPUBundles/NativeAdrenoMetal.bundle/Contents/MacOS/NativeAdrenoMetal' in entries, 'Missing NativeAdrenoMetal binary'

        if backend_mode == 'native-v2':
            # Strict zero-fallback check: zero Turnip / m2v artifacts allowed in native-v2 gpuaddon!
            forbidden = [k for k in entries if any(tok in k.lower() for tok in ('libvulkan', 'metal2vulkan', 'm2v'))]
            assert not forbidden, f'Forbidden m2v/Turnip payload leaked into native-v2 gpu-debug: {forbidden}'
            assert gpu_build.get('backend') == 'native_adreno740', f'Wrong gpu-build.json backend: {gpu_build}'
            assert gpu_build.get('m2v_runtime') is False, 'gpu-build.json must declare m2v_runtime=false'
            assert gpu_build.get('turnip_runtime') is False, 'gpu-build.json must declare turnip_runtime=false'
        else:
            for relative in [
                'GPUBundles/NativeAdrenoMetal.bundle/Contents/MacOS/libvulkan_freedreno.dylib',
                'Applications/Shader Cache.app/Contents/MacOS/ShaderCache',
                'Applications/Shader Cache.app/Contents/MacOS/ShaderCacheWorker',
            ]:
                assert relative in entries, 'Required baseline-m2v payload is missing: ' + relative

        # Verify gpu-debug isolated payload files and NO bot-debug or For-m2v_Dev leakage
        gpu_dir = 'Library/Application Support/PersonalPatches/gpu-debug/'
        control = BASE / 'PATCH/gpu-debug'
        expected_payload = [
            gpu_dir + 'GpuDebugRunner',
            gpu_dir + 'ShengApiBoundary',
            gpu_dir + 'keep-awake.sh',
            'Library/LaunchAgents/local.gpu-debug.runner.plist',
            'Library/LaunchDaemons/local.gpu-debug.awake.plist',
        ]
        for relative in expected_payload:
            assert relative in entries, 'Missing gpu-debug payload: ' + relative
            assert entries[relative] == (control / 'payload' / relative).read_bytes(), 'Payload mismatch: ' + relative

        for forbidden_prefix in (
            'Library/Application Support/PersonalPatches/bot-debug/',
            'Library/Application Support/PersonalPatches/For-m2v_Dev/',
            'Library/LaunchAgents/local.bot-debug.',
            'Library/LaunchDaemons/local.bot-debug.',
        ):
            assert not any(key.startswith(forbidden_prefix) for key in entries), (
                'Unexpected isolated payload leaked: ' + forbidden_prefix)

        trust = copy('EFI/UniXNU/Payloads/kernel.macho.trustcache', 'trust.bundle').read_bytes()
        count = struct.unpack_from('<I', trust)[0]
        offsets = list(struct.unpack_from(f'<{count}I', trust, 4)) + [len(trust)]
        hashes = set()
        for index in range(count):
            module = trust[offsets[index]:offsets[index + 1]]
            version, _, records = struct.unpack_from('<I16sI', module)
            stride = {0: 20, 1: 22, 2: 24}[version]
            assert len(module) == 24 + records * stride
            hashes.update(module[24 + i * stride:44 + i * stride].hex() for i in range(records))

        for bin_rel in (gpu_dir + 'GpuDebugRunner', gpu_dir + 'ShengApiBoundary'):
            bin_hash = cdhash_of(control / 'payload' / bin_rel)
            assert bin_hash in hashes, f'Missing from packaged trust cache: {bin_rel} ({bin_hash})'

        # Also verify the packaged NativeAdrenoMetal Mach-O executable CDHash is in the trust cache.
        gpu_bundle_prefix = 'GPUBundles/NativeAdrenoMetal.bundle/'
        extracted_bundle = work / 'extracted-gpu-bundle'
        for entry_name, entry_body in entries.items():
            if entry_name.startswith(gpu_bundle_prefix):
                dest = extracted_bundle / entry_name[len(gpu_bundle_prefix):]
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_bytes(entry_body)
        native_metal_exe = extracted_bundle / 'Contents/MacOS/NativeAdrenoMetal'
        assert native_metal_exe.is_file(), 'Extracted NativeAdrenoMetal binary missing'
        native_metal_cdhash = cdhash_of(native_metal_exe)
        assert native_metal_cdhash in hashes, (
            f'NativeAdrenoMetal Mach-O CDHash {native_metal_cdhash} missing from packaged trust cache')
        if backend_mode == 'native-v2' and expected_native_bundle:
            assert native_metal_cdhash == expected_native_bundle['cdhash'], (
                f'Packaged NativeAdrenoMetal CDHash {native_metal_cdhash} != staged {expected_native_bundle["cdhash"]}')
            assert gpu_build == expected_native_bundle['gpu_build'], 'Packaged gpu-build.json differs from staged NativeAdrenoMetalV2'

        runner_build = json.loads((control / 'runner-build.json').read_text())
        for relative, digest in runner_build.items():
            assert sha(control / relative) == digest, 'gpu-debug runner input changed: ' + relative

        image = output.read_bytes()
        kernel_size, _, size = struct.unpack_from('<III', image, 8)
        page = struct.unpack_from('<I', image, 36)[0]
        offset = page + boot_template.align(kernel_size, page)
        compressed = work / 'ramdisk.bin'
        compressed.write_bytes(image[offset:offset + size])
        decoded = work / 'payload.img'
        ramdisk.decode(compressed, decoded, Path(ctx.args.uefi), ctx.tree)
        assert sha(decoded) == sha(fat)

    result = dict(
        configuration='gpu-debug',
        build_type=build_type,
        sampling_disabled_verified=(build_type == 'release_no_sampling'),
        backend_mode=backend_mode,
        native_v2_no_m2v_verified=(backend_mode == 'native-v2'),
        image=str(output),
        sha256=sha(output),
        bytes=output.stat().st_size,
        kernel_sha256=data['kernel_sha256'],
        payload_kernel_sha256=data['payload_kernel_sha256'],
        kernel_args=data['kernel_args'],
        boot_menu_theme=expected_theme,
        manual_menu=False,
        menu_timeout_seconds=10,
        autoreset_seconds=360,
        autologin_seed_verified=True,
        developer_access=developer,
        payload_round_trip=True,
        gpu_build=gpu_build,
        hardware_tested=False,
    )
    (output.parent / 'verified-package.json').write_text(json.dumps(result, indent=2) + '\n')
    return result
