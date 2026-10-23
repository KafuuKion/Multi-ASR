#!/usr/bin/env python3
"""Summarize existing acceptance evidence without running any acceptance work.

Reads small JSON reports, source/Git metadata and bundle Info.plist; never
imports model runtimes, reads weight contents, launches an app, or runs tests.
"""

from __future__ import annotations

import argparse
import ast
import collections
import datetime
import hashlib
import json
from pathlib import Path
import plistlib
import re
import unicodedata

from acceptance_runner import atomic_report, source_snapshot, validate_bundle_source

ROOT = Path(__file__).resolve().parent.parent
RESULTS = ROOT / "data/results"
MAX_REPORT_BYTES = 5_000_000
MODEL_STAGES = ("download-base", "download-aligner", "download-low-memory", "download-high-accuracy",
                "file-base", "file-low-memory", "file-high-accuracy", "align", "stream-low-memory",
                "stream-high-accuracy", "cancel-low-memory")
MODEL_IDS = {"base": "qwen3-asr-0.6b-fp16", "aligner": "qwen3-forced-aligner-0.6b-fp16",
             "low-memory": "qwen3-asr-0.6b-8bit", "high-accuracy": "qwen3-asr-1.7b-8bit"}


def normalized(value: str) -> str:
    return "".join(char.casefold() for char in unicodedata.normalize("NFKC", value) if char.isalnum())


def load(path: Path) -> dict:
    try:
        if path.stat().st_size > MAX_REPORT_BYTES:
            raise ValueError("Report exceeds the bounded metadata read limit")
        payload = path.read_bytes()
        report = json.loads(payload)
        if not isinstance(report, dict):
            raise ValueError("Report root is not an object")
        return {"path": path, "report": report, "sha256": hashlib.sha256(payload).hexdigest(), "mtime": path.stat().st_mtime}
    except (OSError, ValueError) as exc:
        return {"path": path, "report": {"status": "unknown", "readError": str(exc)}, "sha256": None,
                "mtime": path.stat().st_mtime if path.exists() else 0}


def reference(record: dict) -> dict:
    return {"path": str(record["path"].relative_to(ROOT)), "sha256": record["sha256"]}


def chronology(record: dict) -> tuple[float, str]:
    report = record["report"]
    for key in ("startedAt", "generatedAt", "snapshotTime", "observedAt", "finishedAt"):
        try:
            value = datetime.datetime.fromisoformat(str(report.get(key, "")).replace("Z", "+00:00"))
            if value.tzinfo is None:
                value = value.replace(tzinfo=datetime.timezone(datetime.timedelta(hours=8)))
            return value.timestamp(), record["path"].name
        except ValueError:
            pass
    match = re.search(r"(20\d{6})-(\d{6})(?:-(\d{6}))?", record["path"].name)
    if match:
        value = datetime.datetime.strptime("".join(match.group(1, 2)), "%Y%m%d%H%M%S").replace(tzinfo=datetime.timezone(datetime.timedelta(hours=8)))
        return value.timestamp() + int(match.group(3) or "0") / 1_000_000, record["path"].name
    return record["mtime"], record["path"].name


def newest(records: list[dict]) -> list[dict]:
    return sorted(records, key=chronology, reverse=True)


def status(report: dict, *, require_finished: bool = False) -> str:
    if report.get("readError"):
        return "unknown"
    if report.get("pendingCheck") or report.get("pending"):
        return "running"
    if any(isinstance(item, dict) and item.get("status") in {"running", "starting", "pending"} for item in report.get("commands", [])):
        return "running"
    value = report.get("status")
    if not isinstance(value, str):
        return "unknown"
    if value in {"running", "starting", "pending"}:
        return "running" if value != "pending" else "pending"
    if value == "passed" and require_finished and not report.get("finishedAt"):
        return "pending"
    return value


def test_count(check: dict) -> int | None:
    if isinstance(check.get("testCount"), int):
        return check["testCount"]
    counts = re.findall(r"Executed (\d+) tests?|Ran (\d+) tests?", str(check.get("output", "")))
    return max((int(left or right) for left, right in counts), default=0) or None


def source_relation(report: dict, current: dict) -> dict:
    recorded = report.get("source")
    return {"recordedSource": recorded, "fingerprintMatchesCurrent":
            None if not isinstance(recorded, dict) or not recorded.get("fingerprint") else recorded["fingerprint"] == current.get("fingerprint"),
            "interpretation": "Exact source-fingerprint relation only; execution outcome and scope applicability are separate"}


def evidence_references(report: dict) -> list[dict]:
    # Copy producer-recorded hashes. Do not re-read media, screenshots or weights.
    result = []
    for item in report.get("evidenceFiles", []):
        if isinstance(item, dict):
            result.append({key: item.get(key) for key in ("path", "bytes", "sha256")})
    output = report.get("outputDirectory")
    for item in report.get("generatedFiles", []):
        if isinstance(item, dict):
            path = item.get("path")
            result.append({"path": str(Path(output) / path) if output and path else path, "bytes": item.get("bytes"), "sha256": item.get("sha256")})
    known = {item.get("path") for item in result}
    for command in report.get("commands", []):
        for key, digest_key in (("stdoutPath", "stdoutSHA256"), ("stderrPath", "stderrSHA256")):
            path = command.get(key)
            if path and path not in known:
                result.append({"path": path, "sha256": command.get(digest_key), "bytes": command.get("stdoutBytes" if key == "stdoutPath" else "stderrBytes")})
                known.add(path)
    return result


def item_summary(record: dict, current: dict, *, require_finished: bool = False) -> dict:
    report = record["report"]
    checks = report.get("checks", [])
    return {"evidence": reference(record), "executionStatus": status(report, require_finished=require_finished),
            "startedAt": report.get("startedAt", report.get("generatedAt")), "finishedAt": report.get("finishedAt"),
            "checkCount": len(checks) if isinstance(checks, list) else None,
            "failedChecks": [item.get("name") for item in checks if isinstance(item, dict) and item.get("status") == "failed"] if isinstance(checks, list) else [],
            "error": report.get("error", report.get("fatalError", report.get("readError"))),
            "source": source_relation(report, current), "rawEvidence": evidence_references(report)}


def regressions(current: dict) -> dict:
    records = [load(path) for path in RESULTS.glob("lightweight-check-*.json") if path.name != "lightweight-check-latest.json"]
    groups = {}
    for group, name in (("backend", "backend-process-and-output-regressions"), ("swift", "swift-model-free-regressions")):
        attempts = []
        for record in records:
            report = record["report"]
            if report.get("readError"):
                # A newer unreadable attempt has unknown scope. It must not
                # silently disappear in favor of an older successful run.
                attempts.append((record, {"name": name, "status": "unknown", "readError": report["readError"]}))
                continue
            for check in report.get("checks", []):
                if check.get("name") == name:
                    attempts.append((record, check))
            if report.get("pendingCheck") == name and not any(check.get("name") == name for check in report.get("checks", [])):
                attempts.append((record, {"name": name, "status": "running"}))
        attempts.sort(key=lambda item: chronology(item[0]), reverse=True)
        rows = [{"evidence": reference(record), "executionStatus": check.get("status", "unknown"), "testCount": test_count(check),
                 "elapsedSeconds": check.get("elapsedSeconds"), "sourcesUnchangedDuringRun": record["report"].get("sourcesUnchanged"),
                 "readError": check.get("readError"),
                 "source": source_relation(record["report"], current)} for record, check in attempts]
        for row in rows:
            if row["executionStatus"] == "passed" and not row["testCount"]:
                row.update({"executionStatus": "unknown", "evidenceIssue": "No positive executed-test count was recorded"})
        groups[group] = {"latestAttempt": rows[0] if rows else {"executionStatus": "not_run"},
                         "latestFinishedAttempt": next((row for row in rows if row["executionStatus"] not in {"running", "pending", "starting"}), None),
                         "attemptsNewestFirst": rows, "selection": "Latest attempted full allowlist; no fallback to an older success. CLI-only Swift subsets are excluded."}
    return groups


def media(current: dict) -> dict:
    records = newest([load(path) for path in RESULTS.glob("media-acceptance-*.json")])
    full = next((record for record in records if record["report"].get("requestedStage") == "all" or record["path"].name.endswith("-all.json")), None)
    groups = {}
    for name in ("fixtures", "tracks", "recording", "karaoke"):
        selected = None
        for record in records:
            report = record["report"]
            requested = report.get("requestedStage")
            stage = next((stage for stage in report.get("stages", []) if stage.get("name") == name), None)
            if requested in {name, "all"} or stage is not None:
                selected = item_summary(record, current, require_finished=True)
                selected["executionStatus"] = stage.get("status", "unknown") if stage else ("pending" if status(report) in {"running", "pending"} else "not_reached")
                selected["stage"] = stage
                break
        groups[name] = selected or {"executionStatus": "not_run"}
    return {"latestFullRun": item_summary(full, current, require_finished=True) if full else {"executionStatus": "not_run"},
            "latestStageAttempts": groups, "historicalExpectedFullAssertionCount": 68,
            "scope": "Actual synthetic-media decoding, conversion, waveform and encoded-video assertions; not microphone, native GUI or real accuracy acceptance"}


def model_configuration() -> tuple[list[str], dict]:
    stages, ids = list(MODEL_STAGES), dict(MODEL_IDS)
    try:
        tree = ast.parse((ROOT / "scripts/run_model_acceptance.py").read_text())
        for node in tree.body:
            if isinstance(node, ast.Assign):
                names = {target.id for target in node.targets if isinstance(target, ast.Name)}
                if "STAGES" in names:
                    stages = list(dict.fromkeys([*ast.literal_eval(node.value), *MODEL_STAGES]))
                if "MODEL_IDS" in names:
                    ids.update(ast.literal_eval(node.value))
    except (OSError, SyntaxError, ValueError, TypeError):
        pass
    return stages, ids


def model_identity(model: dict) -> dict:
    # Model state/UI changes do not change the fixed weights being observed.
    return {"id": model.get("id"), "source": model.get("source"), "revision": model.get("revision"),
            "requiredFiles": sorted(model.get("requiredFiles", [])), "fileMetadata": model.get("fileMetadata", {})}


def current_model_metadata(model: dict) -> dict:
    directory = ROOT / "models" / model["localDirectory"]
    files = []
    for name in model.get("requiredFiles", []):
        path = directory / name
        expected = model.get("fileMetadata", {}).get(name, {}).get("size")
        size = path.stat().st_size if path.is_file() else None
        files.append({"name": name, "present": size is not None, "bytes": size, "expectedBytes": expected,
                      "sizeMatchesCatalog": None if expected is None else size == expected})
    return {"directory": str(directory), "files": files,
            "allRequiredFilesPresent": bool(files) and all(item["present"] for item in files),
            "allKnownSizesMatch": all(item["sizeMatchesCatalog"] is not False for item in files), "weightContentsRead": False}


def models(current: dict, catalog: dict) -> dict:
    stages, ids = model_configuration()
    records = newest([load(path) for path in RESULTS.glob("model-acceptance-*.json")])
    by_id = {item["id"]: item for item in catalog["models"]}
    rows = {}
    observations = collections.defaultdict(list)
    excluded = []
    for stage in stages:
        role = "aligner" if stage == "align" else stage.split("-", 1)[-1]
        expected_id = ids.get(role)
        record = next((item for item in records if item["report"].get("stage") == stage or item["path"].name.endswith(f"-{stage}.json")), None)
        if record is None:
            rows[stage] = {"executionStatus": "pending", "reason": "No report; stage has not been executed", "expectedModelID": expected_id}
            continue
        report = record["report"]
        row = item_summary(record, current, require_finished=True)
        model_id = report.get("modelID", expected_id)
        current_model = by_id.get(model_id)
        previous_model = report.get("catalogModel")
        identity_matches = None if current_model is None or not previous_model else model_identity(current_model) == model_identity(previous_model)
        row.update({"modelID": model_id, "expectedModelID": expected_id, "matchesCurrentStageMapping": model_id == expected_id,
                    "pinnedIdentityMatchesCatalog": identity_matches,
                    "recordedPinnedIdentity": model_identity(previous_model) if previous_model else None,
                    "currentPinnedIdentity": model_identity(current_model) if current_model else None,
                    "identityScope": "id/source/revision/requiredFiles/fileMetadata only; enabled, validationState, display names and full catalog hash are excluded",
                    "currentFiles": current_model_metadata(current_model) if current_model else None})
        completion = report.get("completion", {})
        sample = report.get("sample", {})
        actual = report.get("actualText", completion.get("text"))
        expected = sample.get("referenceText", report.get("referenceComparison", {}).get("referenceText"))
        row.update({"sampleSHA256": sample.get("sha256"), "sampleDurationSeconds": sample.get("durationSeconds"),
                    "actualText": actual, "referenceText": expected,
                    "referenceMatchesLiteral": None if actual is None or expected is None else str(actual) == str(expected),
                    "referenceMatchesNormalized": None if actual is None or expected is None else normalized(str(actual)) == normalized(str(expected)),
                    "referenceComparisonScope": "Single scripted English sample; normalized string agreement is not accuracy",
                    "time": {"commandWallSeconds": report.get("modelCommandElapsedSeconds"), "backendReportedSeconds": completion.get("elapsedSeconds"),
                             "interpretation": "Separate clocks with different startup/extraction/loading scope; neither is a repeated benchmark"},
                    "osRSS": {"maximumResidentSetSizeBytes": report.get("maximumResidentSetSizeBytes"),
                              "scope": "macOS time -l supervised-command RSS; not total machine or dedicated GPU memory"},
                    "mlxAllocator": completion.get("runtimeResources") or {"availability": "not_recorded", "bytes": None},
                    "memoryArithmetic": "RSS and MLX allocator counters are different scopes; do not sum them or infer physical-memory savings"})
        rows[stage] = row
        if stage.startswith(("file-", "stream-")):
            if row["executionStatus"] == "passed" and sample.get("sha256") and identity_matches is True and model_id == expected_id:
                observations[(stage.split("-", 1)[0], sample["sha256"])].append({"stage": stage, "modelID": model_id, "evidence": row["evidence"],
                    "actualText": actual, "referenceText": expected, "referenceMatchesNormalized": row["referenceMatchesNormalized"],
                    "time": row["time"], "osRSS": row["osRSS"], "mlxAllocator": row["mlxAllocator"]})
            else:
                excluded.append({"stage": stage, "reason": "Not completed/passed, unknown sample SHA, changed fixed identity or different current stage model"})
    grouped = [{"task": task, "sampleSHA256": sample, "parallelObservationEligible": len(items) > 1,
                "observations": items, "interpretation": "Same-sample observations only; no ranking, accuracy claim or combined memory number"}
               for (task, sample), items in observations.items()]
    optional = by_id.get("qwen3-asr-1.7b-fp16")
    return {"stages": rows, "discoveredDefaultStages": stages, "sameSampleObservations": grouped, "excludedFromParallelObservation": excluded,
            "optionalOriginalFP16": {"modelID": "qwen3-asr-1.7b-fp16", "requiredForCurrentStage": False,
                                     "currentFiles": current_model_metadata(optional) if optional else None,
                                     "interpretation": "Retained optional original FP16 model; missing files are not a required-stage failure"}}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=RESULTS / "acceptance-summary-20261023.json")
    args = parser.parse_args()
    current = source_snapshot(ROOT)
    catalog_record = load(ROOT / "backend/model_catalog.json")
    if catalog_record["report"].get("readError"):
        raise ValueError(catalog_record["report"]["readError"])
    entry = newest([load(path) for path in RESULTS.glob("acceptance-runner*-check-*.json")])
    native_path = RESULTS / "native-acceptance-20261023.json"
    native = load(native_path) if native_path.exists() else None
    disks = newest([load(path) for path in RESULTS.glob("disk-usage-audit-*.json")])
    disk = disks[0] if disks else None
    bundle_path = ROOT / "dist/Multi-ASR.app/Contents/Info.plist"
    bundle = {"path": str(bundle_path), "availability": "not_packaged"}
    if bundle_path.is_file():
        try:
            payload = bundle_path.read_bytes()
            metadata = plistlib.loads(payload)
            bundle.update({"availability": "present", "plistSHA256": hashlib.sha256(payload).hexdigest(),
                           "metadata": {key: value for key, value in metadata.items() if key.startswith("MultiASR") or key in {"CFBundleExecutable", "CFBundleVersion"}}})
            try:
                validate_bundle_source(metadata, current)
                bundle["matchesCurrentSource"] = True
            except ValueError as exc:
                bundle.update({"matchesCurrentSource": False, "sourceMismatch": str(exc)})
        except (OSError, ValueError, plistlib.InvalidFileException) as exc:
            bundle.update({"availability": "unreadable", "error": str(exc)})
    entry_summary = item_summary(entry[0], current) if entry else {"executionStatus": "not_run"}
    if entry:
        entry_summary.update({"testCount": test_count(entry[0]["report"]), "historicalExpectedCount": 9,
                              "elapsedSeconds": entry[0]["report"].get("elapsedSeconds"), "exitCode": entry[0]["report"].get("exitCode")})
        if entry_summary["executionStatus"] == "passed" and not entry_summary["testCount"]:
            entry_summary.update({"executionStatus": "unknown", "evidenceIssue": "No positive executed-test count was recorded"})
    summary = {
        "schemaVersion": 1, "kind": "acceptance-evidence-summary", "generatedAt": datetime.datetime.now(datetime.timezone(datetime.timedelta(hours=8))).isoformat(),
        "source": current, "catalog": reference(catalog_record),
        "selectionPolicy": "Newest attempted report by recorded start/generated timestamp, filename timestamp, then mtime; no fallback to older success. No overall pass/fail conclusion is produced.",
        "readScope": "Existing small reports, source metadata, Info.plist and model file sizes; no weight reads, tests, downloads, models or app launches",
        "rawHashPolicy": "Report SHA256 is computed now; raw media/JSONL hashes are copied from their producer reports without re-reading artifacts",
        "regressions": regressions(current), "media": media(current), "acceptanceEntry": entry_summary,
        "models": models(current, catalog_record["report"]),
        "native": {**item_summary(native, current), "recordedAcceptance": native["report"]} if native else {"executionStatus": "not_run", "reason": "native-acceptance-20261023.json not present; screen/microphone acceptance is unknown"},
        "diskAudit": {"evidence": reference(disk), "snapshotTime": disk["report"].get("snapshotTime"),
                      "supplementarySnapshotTime": disk["report"].get("supplementarySnapshot", {}).get("snapshotTime"),
                      "directoryMetadata": disk["report"].get("directoryMetadata"),
                      "supplementaryDirectoryMetadata": disk["report"].get("supplementarySnapshot", {}).get("directoryMetadata"),
                      "findings": disk["report"].get("findings"), "errors": disk["report"].get("errors"),
                      "interpretation": "Historical metadata snapshot, not a new disk measurement"} if disk else {"availability": "not_run"},
        "bundle": bundle,
        "limitations": ["No aggregate all-passed conclusion or completion percentage is inferred.",
                        "A model flow smoke is not an accuracy or target-language evaluation; reference disagreement remains visible.",
                        "Absent RSS/MLX/runtime fields remain unknown, never zero; counters and timings are not added together.",
                        "A passed execution with a different source fingerprint remains historical evidence requiring scope review, not blanket current-source certification.",
                        "Running, pending, failed, interrupted and not-reached attempts are retained and are not reported as passes."],
    }
    atomic_report(args.output, summary)
    print(json.dumps({"output": str(args.output), "kind": summary["kind"], "modelStages": len(summary["models"]["stages"]), "overallConclusion": "not_inferred"}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
