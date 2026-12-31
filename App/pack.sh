#!/bin/sh
set -eu
.venv/bin/pyinstaller --clean --noconfirm --onedir --collect-submodules unicorn --target-arch arm64 --collect-binaries unicorn --collect-submodules elftools --exclude-module pkg_resources --exclude-module setuptools --specpath build --distpath build/bin --workpath build/freeze worker.py
# The packaged worker has to start. It must get as far as rejecting this device.
build/bin/worker/worker boot nothing 2>&1 | grep -q '未知设备' || { echo 'The packaged worker does not start' >&2; exit 1; }
