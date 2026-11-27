#!/usr/bin/env python3
"""Photograph the Pad during one gpu-debug boot; never flash or reboot a device."""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import time

DEFAULT_CAMERA = "/dev/v4l/by-id/usb-SunplusIT_Inc_HP_5MP_Camera_01.00.00-video-index0"


def fastboot_devices(binary: str) -> set[str]:
    result = subprocess.run([binary, "devices"], capture_output=True, text=True, timeout=5, check=True)
    return {line.split()[0] for line in result.stdout.splitlines() if len(line.split()) >= 2}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--camera", type=Path, default=Path(DEFAULT_CAMERA))
    parser.add_argument("--serial", help="Fastboot device serial; inferred only when exactly one is attached")
    parser.add_argument("--interval", type=int, default=10, help="seconds between photographs (default: 10)")
    parser.add_argument("--duration", type=int, default=480, help="maximum recording seconds (default: 480)")
    parser.add_argument("--wait-timeout", type=int, default=1800, help="maximum seconds waiting for boot")
    parser.add_argument("--output", type=Path,
                        default=Path(__file__).resolve().parent.parent / "gpu-debug-captures")
    parser.add_argument("--start-now", action="store_true", help="use only after the flashed image has started")
    parser.add_argument("--check", action="store_true", help="check dependencies without opening the camera")
    args = parser.parse_args()
    if not (1 <= args.interval <= 300 and args.interval <= args.duration <= 3600 and args.wait_timeout > 0):
        parser.error("require interval 1..300, duration interval..3600, and a positive wait timeout")
    ffmpeg = shutil.which("ffmpeg")
    fastboot = shutil.which("fastboot")
    if not ffmpeg or not fastboot:
        parser.error("ffmpeg and fastboot must be installed")
    if not args.camera.exists() or not os.access(args.camera, os.R_OK | os.W_OK):
        parser.error(f"camera is unavailable or inaccessible: {args.camera}")
    if args.check:
        print(json.dumps({"camera": str(args.camera.resolve()), "ffmpeg": ffmpeg,
                          "fastboot": fastboot, "output": str(args.output.resolve()),
                          "interval": args.interval, "camera_opened": False}, indent=2))
        return 0
    serial = args.serial
    if not args.start_now:
        devices = fastboot_devices(fastboot)
        if serial is None:
            if len(devices) != 1:
                parser.error("attach one device in Fastboot or specify --serial")
            serial = next(iter(devices))
        if serial not in devices:
            parser.error("selected device is not in Fastboot; use --start-now only after booting")
        print(f"Armed - waiting for {serial} to leave Fastboot; camera is still closed", flush=True)
        deadline = time.monotonic() + args.wait_timeout
        absent = 0
        while absent < 2:
            if time.monotonic() >= deadline:
                raise TimeoutError("boot wait timed out; camera was not opened")
            time.sleep(1)
            absent = 0 if serial in fastboot_devices(fastboot) else absent + 1
    elif serial is None:
        parser.error("--start-now requires --serial so return to Fastboot can be detected")
    session = args.output.resolve() / dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    session.mkdir(parents=True, exist_ok=False)
    metadata = {"serial": serial, "camera": str(args.camera), "interval_seconds": args.interval,
                "started": dt.datetime.now().astimezone().isoformat(), "status": "capturing"}
    (session / "session.json").write_text(json.dumps(metadata, indent=2) + "\n")
    # Keep the device open for this session, rather than reopening it for every photograph.
    command = [ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "warning",
               "-f", "v4l2", "-input_format", "mjpeg", "-video_size", "1920x1080",
               "-i", str(args.camera), "-vf", f"fps=1/{args.interval}",
               "-q:v", "3", "-strftime", "1", str(session / "%Y%m%d-%H%M%S.jpg")]
    print(f"Capturing - {session}", flush=True)
    status = "duration-complete"
    code = 0
    with (session / "camera.log").open("w") as log:
        process = None
        try:
            process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=log)
            deadline = time.monotonic() + args.duration
            while time.monotonic() < deadline:
                if process.poll() is not None:
                    raise RuntimeError(f"camera exited ({process.returncode}); see {session / 'camera.log'}")
                if serial in fastboot_devices(fastboot):
                    status = "returned-to-fastboot"
                    break
                time.sleep(2)
        except KeyboardInterrupt:
            status, code = "interrupted", 130
        except Exception as error:
            status, code = "failed", 1
            metadata["error"] = str(error)
        finally:
            if process is not None and process.poll() is None:
                process.send_signal(signal.SIGINT)
                try:
                    process.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
            if process is not None and process.returncode not in (0, 255) and code == 0:
                status, code = "camera-failed", 1
    metadata.update(status=status, finished=dt.datetime.now().astimezone().isoformat(),
                    frames=len(list(session.glob("*.jpg"))))
    if metadata["frames"] == 0 and code == 0:
        metadata["status"], code = "no-frames", 1
    (session / "session.json").write_text(json.dumps(metadata, indent=2) + "\n")
    print(f"{metadata['status']} - {metadata['frames']} frames - {session}", flush=True)
    return code


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        raise SystemExit(130)
    except (OSError, subprocess.SubprocessError, TimeoutError) as error:
        print(f"ERROR - {error}", file=sys.stderr)
        raise SystemExit(1)
