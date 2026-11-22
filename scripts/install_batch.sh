#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"

fail() {
  printf 'Multi-ASR: %s\n' "$*" >&2
  exit 2
}

verify_sha256() {
  local actual
  actual="$(/usr/bin/shasum -a 256 < "$1")"
  [[ "${actual%% *}" == "$2" ]] || fail "SHA-256 mismatch for $1."
}

download() {
  /usr/bin/curl --fail --location --silent --show-error --connect-timeout 15 --max-time 180 \
    --output "$2" "$1"
}

case "${1:-}" in
  -h|--help)
    printf '%s\n' 'Usage: ./scripts/install_batch.sh [--check]' \
      'Install the locked batch runtime, or verify an existing installation with --check.'
    exit 0
    ;;
  ''|--check) [[ $# -le 1 ]] || fail 'Too many arguments. See --help.' ;;
  *) fail 'Unknown argument. See --help.' ;;
esac

[[ "$(/usr/bin/uname -s)" == Darwin && "$(/usr/bin/uname -m)" == arm64 ]] ||
  fail 'Use a native arm64 Terminal on an Apple Silicon Mac.'
macos_version="$(/usr/bin/sw_vers -productVersion)"
[[ "${macos_version%%.*}" -ge 14 ]] || fail 'The locked CLI wheels require macOS 14 or later.'

for tool in ffmpeg ffprobe; do
  command -v "$tool" >/dev/null 2>&1 && "$tool" -version >/dev/null ||
    fail "Install a working $tool and put it on PATH. See docs/BATCH_RELEASE.md."
done

if [[ "${1:-}" != --check ]]; then
  [[ -w "$ROOT/backend" ]] || fail 'Extract the release to a writable directory before installing.'
  scratch="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/multi-asr-bootstrap.XXXXXXXX")"
  trap '/bin/rm -rf -- "$scratch"' EXIT

  uv_bin="${MULTI_ASR_UV:-uv}"
  if ! command -v "$uv_bin" >/dev/null 2>&1; then
    [[ -z "${MULTI_ASR_UV:-}" ]] || fail 'MULTI_ASR_UV does not identify an executable.'
    uv_archive="$scratch/uv-aarch64-apple-darwin.tar.gz"
    download 'https://github.com/astral-sh/uv/releases/download/0.13.5/uv-aarch64-apple-darwin.tar.gz' "$uv_archive"
    verify_sha256 "$uv_archive" '743f85035a1996ecb350659e01cd9faea9709829be09b1b4b03c73eaf3c9cd73'
    /usr/bin/tar -xzf "$uv_archive" -C "$scratch"
    uv_bin="$scratch/uv-aarch64-apple-darwin/uv"
  fi

  manifest="$ROOT/backend/python-runtime.json"
  runtime_root="$ROOT/backend/.runtime"
  runtime_dir="$(/usr/bin/plutil -extract directory raw -o - "$manifest")"
  bootstrap_python="$runtime_root/$runtime_dir/bin/python3.12"
  if [[ ! -x "$bootstrap_python" ]]; then
    archive_name="$(/usr/bin/plutil -extract archive raw -o - "$manifest")"
    archive_sha="$(/usr/bin/plutil -extract sha256 raw -o - "$manifest")"
    archive_url="$(/usr/bin/plutil -extract url raw -o - "$manifest")"
    archive="$runtime_root/downloads/$archive_name"
    if [[ ! -f "$archive" ]]; then
      archive="$scratch/$archive_name"
      download "$archive_url" "$archive"
    fi
    verify_sha256 "$archive" "$archive_sha"
    /usr/bin/tar -xzf "$archive" -C "$scratch"
    # A clean Mac may have only the CLT python3 stub. Start the existing
    # installer with the verified archive's own Python.
    "$scratch/python/bin/python3.12" -I "$ROOT/scripts/bootstrap_runtime.py" --archive "$archive"
  else
    "$bootstrap_python" -I "$ROOT/scripts/bootstrap_runtime.py"
  fi

  UV_PROJECT_ENVIRONMENT="$ROOT/backend/.venv" "$uv_bin" --no-config --no-python-downloads sync \
    --project "$ROOT/backend" --python "$ROOT/backend/.venv/bin/python" \
    --locked --no-dev --no-build --no-install-project --inexact
fi

python="$ROOT/backend/.venv/bin/python"
[[ -x "$python" ]] || fail 'Run ./scripts/install_batch.sh to install the locked runtime.'
MULTI_ASR_PYTHON="$python" "$ROOT/scripts/multi-asr" doctor | "$python" -I -c '
import json, sys
report = json.load(sys.stdin)
print(json.dumps(report, ensure_ascii=False))
raise SystemExit(0 if report.get("ready") is True else 2)
' || fail 'The Python runtime check failed. Re-run ./scripts/install_batch.sh.'
"$python" -I -c 'import mlx.core as mx; raise SystemExit(0 if mx.metal.is_available() else 2)' ||
  fail 'MLX cannot access Metal. Run in a native Terminal session with access to the Apple Silicon GPU.'
printf '%s\n' 'Multi-ASR: FFmpeg, locked Python runtime, and Metal are ready. Download the model separately.'
