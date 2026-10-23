"""Optional counters from an already imported MLX allocator.

These are current-process MLX allocations, not process RSS or total physical
memory. Peak means since process start or the runtime's last explicit reset;
it is not a separately measured task peak. Never import, reset, synchronize or
initialize MLX for diagnostics or an injected fake model implementation.
"""

from __future__ import annotations

import sys
from typing import Any


def collect_runtime_resources() -> dict[str, Any] | None:
    runtime = sys.modules.get("mlx.core")
    if runtime is None:
        return None

    counters: dict[str, Any] = {}
    for api_name, field in (
        ("get_peak_memory", "mlxPeakAllocatedBytes"),
        ("get_active_memory", "mlxActiveAllocatedBytes"),
        ("get_cache_memory", "mlxCacheAllocatedBytes"),
    ):
        try:
            getter = getattr(runtime, api_name, None)
            if not callable(getter):
                continue
            value = getter()
            if isinstance(value, int) and not isinstance(value, bool) and value >= 0:
                counters[field] = value
        except Exception:
            # Resource telemetry must never turn a completed task into an error.
            continue

    if not counters:
        return None
    counters["measurementScope"] = "currentProcessMLXAllocator"
    if "mlxPeakAllocatedBytes" in counters:
        counters["peakWindow"] = "processStartOrLastReset"
    return counters


def attach_runtime_resources(event: dict[str, Any]) -> None:
    resources = collect_runtime_resources()
    if resources is not None:
        event["runtimeResources"] = resources
