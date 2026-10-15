#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

cd "$ROOT"
BOOTSTRAP_PYTHON="python3"
for candidate in "$ROOT"/backend/.runtime/cpython-*/bin/python3.12; do
  if [[ -x "$candidate" ]]; then
    BOOTSTRAP_PYTHON="$candidate"
    break
  fi
done
RUNTIME_ONLY=false
for argument in "$@"; do
  case "$argument" in
    --runtime-only) RUNTIME_ONLY=true ;;
    -h|--help) exec "$BOOTSTRAP_PYTHON" "$ROOT/scripts/bootstrap_runtime.py" --help ;;
  esac
done

# This helper installs a checksum-verified Python or accepts an explicit stable
# CPython 3.12. Existing packages remain in place during interpreter repair.
"$BOOTSTRAP_PYTHON" "$ROOT/scripts/bootstrap_runtime.py" "$@"
if [[ "$RUNTIME_ONLY" == false ]]; then
  if ! command -v uv >/dev/null 2>&1; then
    printf '%s\n' 'Standalone Python is ready; dependencies were not synchronized because uv is unavailable.' 'Install uv and rerun this script, or use --runtime-only to preserve existing packages and check the runtime.' >&2
    exit 2
  fi
  UV_PYTHON_DOWNLOADS=never uv sync --project backend --python "$ROOT/backend/.venv/bin/python" --no-dev
fi

if PYTHONPATH="$ROOT/backend/src" "$ROOT/backend/.venv/bin/python" - <<'PY'
import json
from multi_asr_backend.diagnostics import build_doctor_result
result = build_doctor_result()
print(json.dumps(result, separators=(",", ":")))
raise SystemExit(0 if result["ready"] else 2)
PY
then
  printf '%s\n' 'Python runtime and backend dependency checks passed. No model weights were downloaded or loaded; model availability was not verified.'
else
  printf '%s\n' 'Python runtime is ready, but backend dependency checks did not pass. No model weights were downloaded or loaded.' >&2
  if [[ "$RUNTIME_ONLY" == true ]]; then
    printf '%s\n' 'Dependency synchronization was skipped by --runtime-only. Install uv if needed, then rerun without --runtime-only to synchronize dependencies.' >&2
  fi
  exit 2
fi
