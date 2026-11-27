#!/bin/bash
set -euo pipefail
umask 077
build_root="$HOME/Developer/UniXNU-build"
source "$build_root/build-env.sh"
export PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
unset UNIXNU_MACOS_TEST UNIXNU_FOR_M2V_DEV UNIXNU_OUT UNIXNU_KERNEL UNIXNU_DTB UNIXNU_FD UNIXNU_DEVICE
exec "$build_root/tools/venv/bin/python3" "$build_root/PATCH/gpu-debug/build.py" "$@"
