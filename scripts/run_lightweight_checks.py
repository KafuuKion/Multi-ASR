#!/usr/bin/env python3
"""Run an explicit set of model-free regressions, one process at a time."""

from __future__ import annotations

import argparse
import datetime
import os
import re
import subprocess
from pathlib import Path
from zoneinfo import ZoneInfo

from acceptance_runner import atomic_report, run_command, source_snapshot

ROOT = Path(__file__).resolve().parents[1]
RESULT_DIRECTORY = ROOT / "data" / "results"
SWIFT_FILTER = "ApplicationTerminationTests|ModelSelectionPolicyTests|ModelStartupPolicyTests|PlaybackPreparationTests|AudioStreamSelectionTests|TranscriptImportTests|CLIProjectInterchangeTests|ProjectDocumentTests|WorkbenchEditingTests|BackendProcessLifecycleTests|KaraokeTerminationTests|RealtimeLifecycleTests|RevisionRestoreTests|MediaImportRaceTests|TranscriptionLifecycleTests|RealtimeRecordingWriterTests|RealtimeRecordingStoreTests|RealtimeRecordingLifecycleTests|RevisionComparisonTests|RevisionPreviewStoreTests|BackendNumericValidationTests|AppPreferencesTests|BackendClientTests/testCancelableInvocationTerminatesChildAndReceivesCanceledEvent|AppViewModelIntegrationTests/testAutoAlignmentUsesStartSnapshotAndRunsAfterTranscriptionLockRelease|ApplicationCommandTests|ApplicationShortcutTests/testDefaultBindingsUseUniquePhysicalKeyCombinations|ApplicationShortcutTests/testRequestedWaveformAndFilePositionBindingsStayExact|ApplicationShortcutTests/testResetToDefaultRefusesPhysicalBindingConflict|WorkbenchInputPolicyTests|SentenceProjectionTests|TranscriptStoreTests|TranscriptDocumentTests|KaraokeDocumentTests|ExportSavePanelTests/testSuggestedNamesMatchEachOutputKind|ExportSavePanelTests/testChangingFormatPreservesCustomStem|ExportSavePanelTests/testTSVIsUnavailableWithoutRealWordsButAllRemainsAvailable|ModelManagementTests|KaraokeMediaLifecycleTests|RealtimeHistoryRaceTests|WaveformCacheIsolationTests"


def run_check(name: str, command: list[str], timeout: int, environment: dict[str, str]) -> dict:
    result = {"name": name, **run_command(command, cwd=ROOT, env=environment, timeout=timeout)}
    status = result["status"]
    output = result["output"]
    counts = re.findall(r"Executed (\d+) tests?|Ran (\d+) tests?", output)
    result["testCount"] = max((int(left or right) for left, right in counts), default=0)
    if status == "passed" and result["testCount"] == 0:
        status = result["status"] = "failed"
        result["validationError"] = "No regression tests were executed."
    print(f"[{status.upper()}] {name} ({result['elapsedSeconds']:.3f}s)", flush=True)
    if status != "passed":
        print(output, flush=True)
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--backend-only", action="store_true")
    modes.add_argument("--swift-only", action="store_true")
    parser.add_argument("--swift-group", choices=("all", "cli-interchange"), default="all", help="Use a fixed model-free Swift subset; cli-interchange has a 30-second deadline")
    parser.add_argument("--configuration", choices=("debug", "release"), default="debug", help="Reuse release products when packaging acceptance to avoid a second build directory")
    options = parser.parse_args()
    timestamp = datetime.datetime.now(ZoneInfo("Asia/Singapore"))
    report_path = RESULT_DIRECTORY / f"lightweight-check-{timestamp:%Y%m%d-%H%M%S}.json"
    report = {
        "generatedAt": timestamp.isoformat(), "scope": "model-free regression allowlist",
        "loadsModels": False, "launchesApp": False, "swiftConfiguration": options.configuration, "checks": [],
    }
    report["source"] = source_snapshot(ROOT)
    report["sourceRevision"] = subprocess.check_output(
        ["git", "rev-parse", "HEAD"], cwd=ROOT, text=True,
    ).strip()
    report["workingTree"] = subprocess.check_output(
        ["git", "status", "--short"], cwd=ROOT, text=True,
    ).strip()
    environment = os.environ.copy()
    environment["PYTHONPATH"] = os.pathsep.join([
        str(ROOT / "backend/src"), str(ROOT / "tests/backend"),
    ])
    environment["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"
    plans = []
    if not options.swift_only:
        plans.append(("backend-process-and-output-regressions", [
            str(ROOT / "backend/.venv/bin/python"), "-m", "unittest", "-v",
            "test_transcription_cancel", "test_karaoke.KaraokeOutputTransactionTests", "test_karaoke.KaraokeTextOutputTransactionTests",
            "test_karaoke_lifecycle.KaraokeChildLifecycleTests", "test_karaoke_lifecycle.KaraokeExclusivePublicationTests",
            "test_output_transactions.OutputPublicationTests", "test_export_transactions.ExportTransactionTests",
            "test_recording", "test_finite_inputs", "test_exporters",
            "test_audio_streams", "test_alignment.AlignmentTests",
            "test_batch",
            "test_transcription.TranscriptionTests.test_bounded_mp3_decodes_the_whole_stream_once_and_reuses_one_wav",
            "test_transcription.TranscriptionTests.test_bounded_mp3_refuses_to_mark_truncated_model_output_complete",
            "test_transcription.TranscriptionTests.test_bounded_mp3_suppresses_only_near_zero_pcm_and_keeps_tail_timeline",
            "test_transcription.TranscriptionTests.test_transcription_emits_original_timeline_segments",
            "test_transcription.TranscriptionTests.test_invalid_range_fails_before_model_loading",
            "test_transcription.TranscriptionTests.test_pause_detection_preserves_original_timeline_and_speech_preroll",
            "test_transcription.TranscriptionTests.test_no_boundary_preserves_the_complete_long_segment",
            "test_transcription.TranscriptionTests.test_pause_boundaries_are_preferred_near_target_length",
            "test_transcription.TranscriptionTests.test_model_chunks_supply_sentence_boundaries_when_no_pause_exists",
            "test_waveform.WaveformTests.test_short_overview_and_zoom_window_share_analysis_domain",
            "test_waveform.WaveformTests.test_analysis_rate_scales_for_twelve_hour_overview",
            "test_media_probe_lifecycle.MediaProbeLifecycleTests",
            "test_media_probe.MediaProbeTests.test_probe_wav_returns_audio_metadata",
            "test_media_probe.MediaProbeTests.test_module_outputs_one_json_line_for_wav", "test_playback", "test_cli", "test_backend_runtime", "test_waveform_cancel",
            "test_model_catalog", "test_model_download", "test_model_delete",
            "test_diagnostics",
            "test_runtime_metrics",
            "test_local_streaming_session",
            "test_acceptance_runners",
            "test_karaoke.KaraokeFiniteInputTests",
            "test_karaoke.KaraokeExportTests.test_ass_contains_singer_style_ruby_and_karaoke_tags",
            "test_karaoke.KaraokeExportTests.test_enhanced_lrc_contains_line_and_unit_timestamps",
            "test_karaoke.KaraokeExportTests.test_unresolved_units_do_not_create_fake_karaoke_tags",
            "test_karaoke.KaraokeExportTests.test_existing_output_requires_explicit_overwrite",
            "test_karaoke.KaraokeExportTests.test_ass_flattens_advanced_singer_style_to_representative_colours",
        ], 60))
    if not options.backend_only:
        swift_filter = "CLIProjectInterchangeTests" if options.swift_group == "cli-interchange" else SWIFT_FILTER
        swift_deadline = 30 if options.swift_group == "cli-interchange" else (300 if options.configuration == "release" else 120)
        plans.append(("swift-cli-interchange-regressions" if options.swift_group == "cli-interchange" else "swift-model-free-regressions", [
            "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift",
            "test", "--package-path", str(ROOT / "app"), "--disable-sandbox",
            "--configuration", options.configuration, "--jobs", "1", "--filter", swift_filter,
        ], swift_deadline))

    def save_report() -> None:
        RESULT_DIRECTORY.mkdir(parents=True, exist_ok=True)
        for target in (report_path, RESULT_DIRECTORY / "lightweight-check-latest.json"):
            atomic_report(target, report)

    def interrupt_check(_signal: int, _frame: object) -> None:
        raise KeyboardInterrupt

    import signal
    signal.signal(signal.SIGTERM, interrupt_check)

    for name, command, timeout in plans:
        report["pendingCheck"] = name
        save_report()
        try:
            result = run_check(name, command, timeout, environment)
        except OSError as error:
            result = {"name": name, "command": command, "status": "failed", "output": str(error)}
        report["checks"].append(result)
        report["sourceAfterCheck"] = source_snapshot(ROOT)
        report["sourcesUnchanged"] = report["source"]["fingerprint"] == report["sourceAfterCheck"]["fingerprint"]
        if not report["sourcesUnchanged"] and result["status"] == "passed":
            result["status"] = "failed"
            result["validationError"] = "Source files changed during verification; the current source has not been verified."
        report.pop("pendingCheck", None)
        save_report()
        if result["status"] != "passed":
            break
    print(report_path, flush=True)
    return 0 if len(report["checks"]) == len(plans) and all(
        check["status"] == "passed" for check in report["checks"]
    ) else 1


if __name__ == "__main__":
    raise SystemExit(main())
