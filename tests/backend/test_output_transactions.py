"""Small real files and injected filesystem capabilities; no model or media IO."""

from __future__ import annotations

import errno
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from multi_asr_backend.output_transactions import publish_file


class OutputPublicationTests(unittest.TestCase):
    def test_exclusive_publication_preserves_existing_destination(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source, target = root / "staged", root / "target"
            source.write_bytes(b"new")
            target.write_bytes(b"old")
            with self.assertRaises(FileExistsError):
                publish_file(source, target)
            self.assertEqual(source.read_bytes(), b"new")
            self.assertEqual(target.read_bytes(), b"old")

    def test_real_exclusive_publication_and_explicit_replacement(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source, target = root / "staged", root / "target"
            source.write_bytes(b"new")
            publish_file(source, target)
            self.assertEqual(target.read_bytes(), b"new")
            if source.exists():
                source.unlink()
            source.write_bytes(b"replacement")
            publish_file(source, target, overwrite=True)
            self.assertEqual(target.read_bytes(), b"replacement")

    def test_darwin_exclusive_rename_does_not_require_hardlinks(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source, target = root / "staged", root / "target"
            source.write_bytes(b"new")
            # Simulate a filesystem that accepts exclusive rename but not links.
            with (
                patch("multi_asr_backend.output_transactions.sys", SimpleNamespace(platform="darwin")),
                patch("multi_asr_backend.output_transactions._darwin_rename_exclusive", side_effect=lambda a, b: os.rename(a, b)) as rename,
                patch("multi_asr_backend.output_transactions.os.link", side_effect=OSError(errno.ENOTSUP, "unsupported")) as link,
            ):
                publish_file(source, target)
            rename.assert_called_once()
            link.assert_not_called()
            self.assertEqual(target.read_bytes(), b"new")

    def test_unsupported_exclusive_rename_uses_safe_link_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source, target = root / "staged", root / "target"
            source.write_bytes(b"new")
            with (
                patch("multi_asr_backend.output_transactions.sys", SimpleNamespace(platform="darwin")),
                patch("multi_asr_backend.output_transactions._darwin_rename_exclusive", side_effect=OSError(errno.ENOTSUP, "unsupported")),
            ):
                publish_file(source, target)
            self.assertEqual(target.read_bytes(), b"new")

    def test_unsupported_filesystem_does_not_fall_back_to_overwrite(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source, target = root / "staged", root / "target"
            source.write_bytes(b"new")
            target.write_bytes(b"concurrent file")
            with (
                patch("multi_asr_backend.output_transactions.sys", SimpleNamespace(platform="darwin")),
                patch("multi_asr_backend.output_transactions._darwin_rename_exclusive", side_effect=OSError(errno.ENOTSUP, "unsupported")),
                patch("multi_asr_backend.output_transactions.os.link", side_effect=OSError(errno.ENOTSUP, "unsupported")),
                patch("multi_asr_backend.output_transactions.os.replace", side_effect=AssertionError("Unsafe fallback")),
            ):
                with self.assertRaises(OSError) as raised:
                    publish_file(source, target)
            self.assertEqual(raised.exception.errno, errno.ENOTSUP)
            self.assertEqual(target.read_bytes(), b"concurrent file")

    def test_exclusive_collision_does_not_attempt_a_second_publication(self) -> None:
        with (
            patch("multi_asr_backend.output_transactions.sys", SimpleNamespace(platform="darwin")),
            patch("multi_asr_backend.output_transactions._darwin_rename_exclusive", side_effect=FileExistsError(errno.EEXIST, "exists")),
            patch("multi_asr_backend.output_transactions.os.link", side_effect=AssertionError("Collision must be retained")),
        ):
            with self.assertRaises(FileExistsError):
                publish_file("staged", "target")
