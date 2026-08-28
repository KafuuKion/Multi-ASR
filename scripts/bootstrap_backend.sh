#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

cd "$ROOT"
uv sync --project backend --python 3.12 --no-dev

PYTHONPATH="$ROOT/backend/src" \
  "$ROOT/backend/.venv/bin/python" -m multi_asr_backend doctor

printf '%s\n' 'Backend environment is ready. No model weights were downloaded.'
