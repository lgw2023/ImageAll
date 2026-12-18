#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
umask 077
for tool in uv ffmpeg ffprobe openssl xcodebuild; do
    command -v "$tool" >/dev/null || { echo "需要 $tool"; exit 1; }
done
base="$PWD/.build/demo"
mkdir -p "$base"
if [[ ! -x "$base/venv/bin/python" ]]; then
    uv venv --python 3.13 "$base/venv"
fi
uv pip install --python "$base/venv/bin/python" pillow==12.3.0
scripts/demo/build.sh both
exec "$base/venv/bin/python" scripts/demo/run.py "$@"
