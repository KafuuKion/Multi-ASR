"""Public CLI checks: only fake dispatchers and small standard-library projects."""

from __future__ import annotations

import contextlib
import copy
import io
import json
import os
from pathlib import Path
import signal
import tempfile
import unittest
from unittest import mock

from multi_asr_backend import cli
from multi_asr_backend.output_transactions import publish_file
from multi_asr_backend.project_commands import ProjectError, apply_patch, create_project, export_project, import_text, normalize_project, write_project


class PublicCLITests(unittest.TestCase):
    def call(self, arguments: list[str], *, dispatcher=None, stdin: str = "") -> tuple[int, str]:
        output = io.StringIO()
        with contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()), mock.patch("sys.stdin", io.StringIO(stdin)):
            status = cli.main(arguments, dispatcher=dispatcher)
        return status, output.getvalue()

    def project(self) -> dict:
        project = create_project(media="source.wav", language="en", duration=8)
        project["paragraphs"] = [{"id": "p1", "text": "Hello world.", "language": "en", "boundary": {"startSeconds": 0, "endSeconds": 4, "state": "aligned"}}]
        project["sentences"] = [{"id": "s1", "paragraphID": "p1", "text": "Hello world.", "language": "en", "boundary": {"startSeconds": 0, "endSeconds": 4, "state": "manual"}}]
        project["words"] = [{"id": "w1", "paragraphID": "p1", "sentenceID": "s1", "text": "Hello", "boundary": {"startSeconds": 0, "endSeconds": 1, "state": "manual"}}]
        return normalize_project(project)

    def testHelpListsFullMenuWithoutCallingDispatcher(self):
        dispatcher = mock.Mock(side_effect=AssertionError("help must not execute"))
        status, output = self.call(["--help"], dispatcher=dispatcher)
        self.assertEqual(status, 0)
        for command in ("transcribe", "align", "models", "media", "waveform", "export", "karaoke", "recording", "realtime", "project", "backend"):
            self.assertIn(command, output)
        dispatcher.assert_not_called()

    def testEveryFriendlyAliasHasAnExactProtocolMapping(self):
        for alias, backend in cli.ALIASES.items():
            self.assertEqual(cli.backend_arguments([*alias, "ARG"]), [backend, "ARG"])

    def testDryRunTranscriptionAndDownloadNeverCallDispatcher(self):
        dispatcher = mock.Mock(side_effect=AssertionError("dry-run must not execute"))
        for arguments in (["--dry-run", "transcribe", "missing.wav"], ["models", "download", "qwen3-asr-0.6b-fp16", "--dry-run"]):
            status, output = self.call(arguments, dispatcher=dispatcher)
            self.assertEqual(status, 0)
            plan = json.loads(output)
            self.assertTrue(plan["dryRun"])
            self.assertFalse(plan["executesModel"])
            self.assertFalse(plan["writes"])
        dispatcher.assert_not_called()

    def testDispatcherReceivesExplicitCommandsAndExitStatusUnchanged(self):
        dispatcher = mock.Mock(return_value=130)
        status, _ = self.call(["transcribe", "file.wav", "--start-seconds", "2"], dispatcher=dispatcher)
        self.assertEqual(status, 130)
        dispatcher.assert_called_once_with(["transcription.start", "file.wav", "--start-seconds", "2"])

    def testInvalidArgumentsReturnJSONLErrorAndNeverDispatch(self):
        dispatcher = mock.Mock()
        for arguments in (["not-a-command"], ["backend", "_transcription.worker"], ["align", "source.wav"]):
            status, output = self.call(arguments, dispatcher=dispatcher)
            self.assertEqual(status, 2)
            self.assertEqual(json.loads(output)["event"], "cli.error")
        dispatcher.assert_not_called()

    def testSIGTERMCancelsWith130AndRestoresPreviousHandler(self):
        previous = signal.getsignal(signal.SIGTERM)
        def dispatcher(_arguments):
            os.kill(os.getpid(), signal.SIGTERM)
            self.fail("SIGTERM must interrupt dispatch")
        status, output = self.call(["doctor"], dispatcher=dispatcher)
        self.assertEqual(status, 130)
        self.assertEqual(json.loads(output)["event"], "cli.canceled")
        self.assertEqual(signal.getsignal(signal.SIGTERM), previous)

    def testProjectCreateFromStdinAndInspectFullRoundTrip(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = str(Path(temporary) / "test.asrproj")
            status, _ = self.call(["project", "create", "--input", "-", "--output", output], stdin=json.dumps(self.project()))
            self.assertEqual(status, 0)
            status, result = self.call(["project", "inspect", output, "--full"])
            self.assertEqual(status, 0)
            self.assertEqual(json.loads(result)["project"], self.project_with_id(json.loads(result)["project"]["id"]))

    def project_with_id(self, identity: str) -> dict:
        result = self.project()
        result["id"] = identity
        return result

    def testProjectDryRunDoesNotReadMissingInputOrCreateOutput(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "missing" / "output.asrproj"
            status, result = self.call(["project", "create", "--input", "missing.json", "--output", str(output), "--dry-run"])
            self.assertEqual(status, 0)
            self.assertEqual(json.loads(result)["event"], "cli.plan")
            self.assertFalse(output.parent.exists())

    def testAllSupportedProjectVersionsNormalizeWithoutChangingIDsOrTimes(self):
        for version in (1, 2, 3):
            project = self.project()
            project["version"] = version
            normalized = normalize_project(project)
            self.assertEqual(normalized["version"], 3)
            self.assertEqual(normalized["paragraphs"], project["paragraphs"])
            self.assertEqual(normalized["words"], project["words"])
        legacy = normalize_project({"sourcePath": "source.wav", "segments": [{"id": "p1", "text": "Hello", "startSeconds": 2, "endSeconds": 3}], "selectionStartSeconds": 2, "selectionEndSeconds": 3})
        self.assertEqual(legacy["paragraphs"][0]["id"], "p1")
        self.assertEqual(legacy["timeline"], "original-file")

    def testSelectionTranscriptCLIExportCreateInspectRoundTrip(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            project = self.project()
            project["media"].update(durationSeconds=20, audioStreamIndex=5)
            project["selection"] = {"startSeconds": 10, "endSeconds": 18}
            for collection in ("paragraphs", "sentences", "words"):
                for item in project[collection]:
                    item["boundary"]["startSeconds"] += 12
                    item["boundary"]["endSeconds"] += 12
            original = root / "original.asrproj"
            write_project(project, original)
            previous = original
            for index, timeline in enumerate(("selection", "selection", "source")):
                transcript, restored = root / f"transcript-{index}.json", root / f"restored-{index}.asrproj"
                status, output = self.call(["project", "export", str(previous), "--output", str(transcript), "--format", "json", "--timeline", timeline])
                self.assertEqual(status, 0, output)
                payload = json.loads(transcript.read_text())
                self.assertEqual(payload["segments"][0]["startSeconds"], 2 if timeline == "selection" else 12)
                self.assertEqual(payload["audioStreamIndex"], 5)
                self.assertEqual(payload["language"], project["language"])
                status, output = self.call(["project", "create", "--input", str(transcript), "--output", str(restored)])
                self.assertEqual(status, 0, output)
                status, output = self.call(["project", "inspect", str(restored), "--full"])
                self.assertEqual(status, 0, output)
                inspected = json.loads(output)["project"]
                self.assertEqual(inspected["paragraphs"][0]["boundary"]["startSeconds"], 12)
                self.assertEqual(inspected["paragraphs"][0]["boundary"]["endSeconds"], 16)
                self.assertEqual(inspected["words"][0]["boundary"]["startSeconds"], 12)
                self.assertEqual(inspected["words"][0]["paragraphID"], inspected["paragraphs"][0]["id"])
                self.assertEqual(inspected["media"]["audioStreamIndex"], 5)
                self.assertEqual(inspected["language"], project["language"])
                self.assertEqual(inspected["paragraphs"][0]["language"], project["language"])
                self.assertEqual(inspected["selection"], project["selection"])
                previous = restored

    def testLegacySelectionRequiresValidExplicitOriginWithoutCreatingOutput(self):
        invalid = []
        legacy = {"sourcePath": "source.wav", "timeline": "selection", "segments": [{"text": "Hello", "startSeconds": 0, "endSeconds": 1}]}
        invalid.append(legacy)
        for value in (None, True, -1, "10", float("inf"), 1e308, 10 ** 400):
            invalid.append(dict(legacy, selectionStartSeconds=value))
        overflow = copy.deepcopy(legacy)
        overflow["selectionStartSeconds"] = 1e305
        overflow["segments"][0].update(startSeconds=1e305, endSeconds=1e305)
        invalid.append(overflow)
        with tempfile.TemporaryDirectory() as temporary:
            for index, payload in enumerate(invalid):
                with self.subTest(payload=payload):
                    with self.assertRaises(ProjectError):
                        normalize_project(payload)
                    output_path = Path(temporary) / f"invalid-{index}.asrproj"
                    status, output = self.call(["project", "create", "--input", "-", "--output", str(output_path)], stdin=json.dumps(payload))
                    self.assertEqual(status, 2)
                    self.assertEqual(json.loads(output)["event"], "cli.error")
                    self.assertFalse(output_path.exists())

    def testMalformedLegacyItemsAndUnknownTimelinesRaiseProjectErrors(self):
        legacy = {"sourcePath": "source.wav", "segments": [{"text": "Hello", "startSeconds": 2, "endSeconds": 3}]}
        invalid = [dict(legacy, timeline=value) for value in ("unknown", "original-file", [], {}, False)]
        for field in ("segments", "words"):
            invalid.extend(dict(legacy, **{field: value}) for value in ({}, [None], [{}], [{"text": 4}], [{"text": "Hello", "id": []}], [{"text": "Hello", "startSeconds": True}], [{"text": "Hello", "endSeconds": []}]))
        for payload in invalid:
            with self.subTest(payload=payload), self.assertRaises(ProjectError):
                normalize_project(payload)
        for timeline in (None, "source"):
            normalized = normalize_project(dict(legacy, timeline=timeline, selectionStartSeconds=2))
            self.assertEqual(normalized["paragraphs"][0]["boundary"]["startSeconds"], 2)

    def testProjectAllFormatPublicationFailureRestoresExistingFiles(self):
        with tempfile.TemporaryDirectory() as temporary:
            destination = Path(temporary) / "chosen"
            destination.mkdir()
            original = {destination / f"chosen.{suffix}": f"old {suffix}".encode() for suffix in ("txt", "timestamps.txt", "tsv", "json", "srt", "vtt")}
            for path, content in original.items():
                path.write_bytes(content)
            unrelated = destination / "keep.me"
            unrelated.write_bytes(b"unrelated")
            project_path = Path(temporary) / "input.asrproj"
            write_project(self.project(), project_path)
            published = 0
            def fail_second(staged, target, *, overwrite=False):
                nonlocal published
                if Path(target).parent == destination:
                    published += 1
                    if published == 2:
                        raise OSError("Injected final publication failure")
                publish_file(staged, target, overwrite=overwrite)
            with mock.patch("multi_asr_backend.exporters.publish_file", side_effect=fail_second):
                status, output = self.call(["project", "export", str(project_path), "--output", str(destination), "--format", "all", "--overwrite"])
            self.assertEqual(status, 2)
            self.assertEqual(json.loads(output)["error"]["code"], "output_failed")
            self.assertEqual(published, 2)
            for path, content in original.items():
                self.assertEqual(path.read_bytes(), content)
            self.assertEqual(unrelated.read_bytes(), b"unrelated")
            self.assertFalse(list(destination.glob(".multi-asr-export-*")))

    def testProjectAllFormatRealTERMCancellationRollsBackAndReturns130(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            destination = root / "chosen"
            event = export_project(self.project(), output=str(destination), export_format="all")
            original = {Path(item["path"]): Path(item["path"]).read_bytes() for item in event["files"]}
            project_path = root / "input.asrproj"
            write_project(self.project(), project_path)
            previous = signal.getsignal(signal.SIGTERM)
            canceled_targets = []
            def cancel_after_publish(staged, target, *, overwrite=False):
                publish_file(staged, target, overwrite=overwrite)
                if Path(target).parent == destination:
                    os.kill(os.getpid(), signal.SIGTERM)
                    canceled_targets.append(Path(target))
            with mock.patch("multi_asr_backend.exporters.publish_file", side_effect=cancel_after_publish):
                status, output = self.call(["project", "export", str(project_path), "--output", str(destination), "--format", "all", "--overwrite"])
            self.assertEqual(status, 130)
            self.assertEqual(json.loads(output)["event"], "cli.canceled")
            self.assertEqual(len(canceled_targets), 1)
            self.assertEqual(signal.getsignal(signal.SIGTERM), previous)
            for path, content in original.items():
                self.assertEqual(path.read_bytes(), content)
            self.assertFalse(list(destination.glob(".multi-asr-export-*")))

    def testPatchUsesStableIDsAndInvalidatesOnlyEditedParagraph(self):
        project = self.project()
        project["paragraphs"].append({"id": "p2", "text": "Again", "language": "en", "boundary": {"startSeconds": 5, "endSeconds": 7, "state": "aligned"}})
        project["words"].append({"id": "w2", "paragraphID": "p2", "sentenceID": None, "text": "Again", "boundary": {"startSeconds": 5, "endSeconds": 7, "state": "aligned"}})
        edited = apply_patch(project, [{"op": "test", "path": "/paragraphs/@p1/text", "value": "Hello world."}, {"op": "replace", "path": "/paragraphs/@p1/text", "value": "Changed."}])
        self.assertEqual(edited["paragraphs"][0]["text"], "Changed.")
        self.assertEqual(edited["words"][0]["boundary"]["state"], "stale")
        self.assertEqual(edited["sentences"][0]["boundary"]["state"], "stale")
        self.assertEqual(edited["words"][1]["boundary"]["state"], "aligned")
        self.assertEqual(project["paragraphs"][0]["text"], "Hello world.")

    def testPatchSupportsInsertDeleteMergeAndRejectsDanglingOwnership(self):
        project = self.project()
        paragraph = {"id": "p2", "text": "Again", "language": "en", "boundary": {"startSeconds": 5, "endSeconds": 7, "state": "manual"}}
        inserted = apply_patch(project, [{"op": "add", "path": "/paragraphs/-", "value": paragraph}])
        merged = apply_patch(inserted, [{"op": "replace", "path": "/paragraphs/@p1/text", "value": "Hello world. Again"}, {"op": "replace", "path": "/paragraphs/@p1/boundary/endSeconds", "value": 7}, {"op": "remove", "path": "/paragraphs/@p2"}])
        self.assertEqual(len(merged["paragraphs"]), 1)
        with self.assertRaises(ProjectError):
            apply_patch(project, [{"op": "remove", "path": "/paragraphs/@p1"}])

    def testValidationRejectsBadIDsNonFiniteTimesReversedAndOutOfOrder(self):
        invalid = []
        duplicate = self.project()
        duplicate["paragraphs"].append(copy.deepcopy(duplicate["paragraphs"][0]))
        invalid.append(duplicate)
        for value in (float("nan"), float("inf"), -1, 9):
            project = self.project()
            project["words"][0]["boundary"]["endSeconds"] = value
            invalid.append(project)
        project = self.project()
        project["sentences"][0]["paragraphID"] = "missing"
        invalid.append(project)
        for project in invalid:
            with self.assertRaises(ProjectError):
                normalize_project(project)

    def testInvalidPatchOrExistingOutputPreservesOriginalBytes(self):
        with tempfile.TemporaryDirectory() as temporary:
            target = Path(temporary) / "source.asrproj"
            write_project(self.project(), target)
            original = target.read_bytes()
            with self.assertRaises(ProjectError):
                write_project(create_project(), target)
            status, _ = self.call(["project", "edit", str(target), "--patch", "-", "--output", str(target), "--overwrite"], stdin=json.dumps([{"op": "replace", "path": "/words/@w1/boundary/startSeconds", "value": -1}]))
            self.assertEqual(status, 2)
            self.assertEqual(target.read_bytes(), original)

    def testTranscriptImportsAndExportsUseRealSmallTextOnly(self):
        with tempfile.TemporaryDirectory() as temporary:
            project = import_text(create_project(media="source.wav", duration=8), "1\n00:00:01,000 --> 00:00:02,000\n日本語\n", "srt")
            output = Path(temporary) / "output.srt"
            event = export_project(project, output=str(output), export_format="srt")
            self.assertEqual(event["event"], "export.result")
            self.assertIn("00:00:01,000 --> 00:00:02,000", output.read_text())
            self.assertIn("日本語", output.read_text())
            words = import_text(project, "start\tend\ttext\n1\t2\t日本語\n", "tsv")
            self.assertEqual(words["words"][0]["paragraphID"], words["paragraphs"][0]["id"])
            export_project(words, output=str(Path(temporary) / "output.tsv"), export_format="tsv")

    def testUntimedTextCannotProduceFakeSubtitleTimes(self):
        with tempfile.TemporaryDirectory() as temporary:
            project = import_text(create_project(), "First\nSecond\n", "txt")
            export_project(project, output=str(Path(temporary) / "output.txt"), export_format="txt")
            self.assertEqual((Path(temporary) / "output.txt").read_text(), "First\nSecond\n")
            with self.assertRaises(ProjectError):
                export_project(project, output=str(Path(temporary) / "output.srt"), export_format="srt")

    def testPartialJSONReplacesOnlyProvidedStructuresAndSelection(self):
        project = self.project()
        payload = {"words": [{"id": "replacement", "text": "Hello", "startSeconds": 1, "endSeconds": 2}]}
        imported = import_text(project, json.dumps(payload), "json")
        self.assertEqual(imported["paragraphs"], project["paragraphs"])
        self.assertEqual(imported["sentences"], project["sentences"])
        self.assertEqual(imported["words"][0]["paragraphID"], "p1")
        selection_only = import_text(project, '{"selection":{"startSeconds":1,"endSeconds":3}}', "json")
        self.assertEqual(selection_only["words"], project["words"])
        self.assertEqual(selection_only["selection"]["startSeconds"], 1)

    def testAudioStreamIndexValidationAndMediaChangesInvalidateFineTiming(self):
        for bad in (-1, True, 1.5, "1"):
            project = self.project()
            project["media"]["audioStreamIndex"] = bad
            with self.assertRaises(ProjectError):
                normalize_project(project)
        project = self.project()
        project["media"]["audioStreamIndex"] = 0
        for patch in ([{"op": "replace", "path": "/media/audioStreamIndex", "value": 2}], [{"op": "replace", "path": "/media/path", "value": "new.wav"}]):
            edited = apply_patch(project, patch)
            self.assertEqual(edited["paragraphs"][0]["text"], "Hello world.")
            self.assertEqual(edited["sentences"][0]["boundary"]["state"], "stale")
            self.assertEqual(edited["words"][0]["boundary"]["state"], "stale")

    def testKaraokeImportUnitsStylePatchAndExportRoundTrip(self):
        project = import_text(create_project(duration=8), "[00:01.00]<00:01.00>日<00:02.00>本<00:03.00>\n[00:04.00]次\n", "lrc", target="karaoke")
        self.assertEqual(len(project["karaoke"]["units"]), 2)
        unit_id = project["karaoke"]["units"][0]["id"]
        edited = apply_patch(project, [{"op": "replace", "path": "/karaoke/units/@" + unit_id + "/ruby", "value": "に"}, {"op": "replace", "path": "/karaoke/style/fontSize", "value": 48}])
        self.assertEqual(edited["karaoke"]["units"][0]["ruby"], "に")
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "karaoke.json"
            export_project(edited, output=str(output), export_format="karaoke-json")
            self.assertEqual(json.loads(output.read_text())["style"]["fontSize"], 48)
            export_project(edited, output=str(Path(temporary) / "karaoke.ass"), export_format="ass")

    def testWordAndSentenceTextEditsUpdateAuthoritativeParagraph(self):
        for path, text in (("/words/@w1/text", "Goodbye"), ("/sentences/@s1/text", "Goodbye.")):
            edited = apply_patch(self.project(), [{"op": "replace", "path": path, "value": text}])
            self.assertEqual(edited["paragraphs"][0]["text"], "Goodbye world." if path.startswith("/words") else "Goodbye.")
            self.assertEqual(edited["words"][0]["boundary"]["state"], "stale")

    def testFineTextUsesCanonicalUnicodeAndCorrectUTF16Range(self):
        project = self.project()
        project["paragraphs"][0]["text"] = "🎵cafe\u0301!"
        project["sentences"][0]["text"] = "🎵cafe\u0301!"
        project["words"][0]["text"] = "café"
        edited = apply_patch(project, [{"op": "replace", "path": "/words/@w1/text", "value": "茶"}])
        self.assertEqual(edited["paragraphs"][0]["text"], "🎵茶!")

    def testRepeatedFineTextRequiresExplicitParagraphAndNeverGuesses(self):
        project = self.project()
        project["paragraphs"][0]["text"] = "echo echo"
        project["sentences"][0]["text"] = "echo echo"
        project["words"][0]["text"] = "echo"
        word_patch = {"op": "replace", "path": "/words/@w1/text", "value": "once"}
        with self.assertRaises(ProjectError) as caught:
            apply_patch(project, [word_patch])
        self.assertEqual(caught.exception.code, "ambiguous_text_range")
        edited = apply_patch(project, [word_patch, {"op": "replace", "path": "/paragraphs/@p1/text", "value": "once echo"}])
        self.assertEqual(edited["paragraphs"][0]["text"], "once echo")

    def testKaraokeRequiredStyleAndPreviewFieldsCannotBecomeUnreadable(self):
        project = import_text(create_project(duration=8), "[00:01.00]日本語\n", "lrc", target="karaoke")
        invalid_patches = [
            {"op": "replace", "path": "/karaoke/style", "value": {}},
            {"op": "replace", "path": "/karaoke/preview", "value": {}},
            {"op": "replace", "path": "/karaoke/style/fontSize", "value": "42"},
            {"op": "replace", "path": "/karaoke/style/verticalPosition", "value": "unknown"},
            {"op": "replace", "path": "/karaoke/style/marginVertical", "value": True},
            {"op": "replace", "path": "/karaoke/preview/showsRuby", "value": 1},
            {"op": "add", "path": "/karaoke/singers/@lead/unsungStyle", "value": {}},
        ]
        for patch in invalid_patches:
            with self.assertRaises(ProjectError):
                apply_patch(project, [patch])

    def testCompleteAdvancedSingerStylesArePreservedExactly(self):
        project = import_text(create_project(duration=8), "[00:01.00]日本語\n", "lrc", target="karaoke")
        paint = {"kind": "linearGradient", "solidColorHex": "#112233", "gradientStops": [{"colorHex": "#112233", "location": 0}, {"colorHex": "#778899", "location": 1}], "angleDegrees": 45}
        state = {"fill": paint, "outline": {"width": 3, "paint": paint}, "shadow": {"distance": 2, "angleDegrees": 90, "blurRadius": 2, "gamma": 1, "paint": paint}}
        project["karaoke"]["singers"][0].update(accentColorHex="#112233", automaticallyDerivesPalette=False, unsungStyle=state, sungStyle=copy.deepcopy(state))
        self.assertEqual(normalize_project(project)["karaoke"]["singers"], project["karaoke"]["singers"])
        bad = copy.deepcopy(project)
        bad["karaoke"]["singers"][0]["sungStyle"]["fill"]["kind"] = "invalid"
        with self.assertRaises(ProjectError):
            normalize_project(bad)

    def testAllFormatExportKeepsUserChosenFilePrefix(self):
        with tempfile.TemporaryDirectory() as temporary:
            destination = Path(temporary) / "my-transcript"
            event = export_project(self.project(), output=str(destination), export_format="all")
            self.assertTrue((destination / "my-transcript.txt").is_file())
            self.assertTrue((destination / "my-transcript.srt").is_file())
            self.assertEqual(len(event["files"]), 6)

    def testMediaOptionalIdentifierIsSwiftReadableAndUnknownFieldsSurvive(self):
        project = self.project()
        project["media"]["fileIdentifier"] = "file-123"
        project["customExtension"] = {"note": "retained"}
        self.assertEqual(normalize_project(project)["customExtension"], {"note": "retained"})
        project["media"]["fileIdentifier"] = 123
        with self.assertRaises(ProjectError):
            normalize_project(project)

    def testASSImportKeepsFirstBasicStyleAndClampsUnitsToLineEnd(self):
        text = "Style: Demo,Hiragino Sans,48,&H00332211,&H00665544,&H0,&H0,-1,0,0,0,100,100,0,0,1,4,2,8,20,20,70,1\nDialogue: 0,0:00:01.00,0:00:02.00,Demo,,0,0,0,,{\\k150}日本語\n"
        project = import_text(create_project(duration=8), text, "ass", target="karaoke")
        style = project["karaoke"]["style"]
        self.assertEqual(style["fontName"], "Hiragino Sans")
        self.assertEqual(style["fontSize"], 48)
        self.assertTrue(style["isBold"])
        self.assertEqual(style["outlineWidth"], 4)
        self.assertEqual(style["shadowDepth"], 2)
        self.assertEqual(style["verticalPosition"], "top")
        self.assertEqual(style["marginVertical"], 70)
        self.assertEqual(project["karaoke"]["units"][0]["boundary"]["endSeconds"], 2)
        self.assertEqual(project["karaoke"]["units"][0]["level"], "syllable")
        with self.assertRaises(ProjectError):
            import_text(create_project(duration=8), text.replace(",48,", ",NaN,"), "ass", target="karaoke")


if __name__ == "__main__":
    unittest.main()
