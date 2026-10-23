"""Bounded acceptance commands and verifiable local package source metadata."""

from __future__ import annotations

import hashlib
import json
import os
import signal
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable


@dataclass(frozen=True)
class ProcessIdentity:
    pid: int
    ppid: int
    pgid: int
    started: str

    def matches(self, other: "ProcessIdentity | None") -> bool:
        return other is not None and (self.pid, self.pgid, self.started) == (other.pid, other.pgid, other.started)


def process_snapshot(timeout: float = 3) -> dict[int, ProcessIdentity]:
    """Read only process metadata; zombies have already stopped executing."""
    completed = subprocess.run(
        ["/bin/ps", "-axo", "pid=,ppid=,pgid=,stat=,lstart="],
        capture_output=True, text=True, check=True, timeout=timeout,
    )
    result = {}
    for line in completed.stdout.splitlines():
        fields = line.split(maxsplit=4)
        if len(fields) != 5 or "Z" in fields[3]:
            continue
        try:
            pid, ppid, pgid = map(int, fields[:3])
        except ValueError:
            continue
        result[pid] = ProcessIdentity(pid, ppid, pgid, fields[4])
    return result


class CommandProcessTree:
    """Remember descendants while they are attributable to this invocation.

    A detached process is still a descendant. Signals target recorded PIDs only,
    after checking their start identity again, never an entire shared group.
    """

    def __init__(self, process: subprocess.Popen[str], *, snapshot_reader: Callable[[], dict[int, ProcessIdentity]] | None = None) -> None:
        self.process = process
        self.snapshot_reader = snapshot_reader
        self.identities: dict[int, ProcessIdentity] = {}
        self.tracking_errors: list[str] = []
        self.term_pids: list[int] = []
        self.kill_pids: list[int] = []

    def capture(self) -> dict[int, ProcessIdentity]:
        try:
            snapshot = (self.snapshot_reader or process_snapshot)()
        except (OSError, subprocess.SubprocessError) as error:
            if not self.tracking_errors:
                self.tracking_errors.append(str(error))
            return {}
        root = snapshot.get(self.process.pid)
        if self.process.pid not in self.identities and root is not None and self.process.poll() is None:
            self.identities[root.pid] = root
        attributable = {
            pid for pid, identity in self.identities.items()
            if identity.matches(snapshot.get(pid))
        }
        while True:
            additions = [item for item in snapshot.values() if item.ppid in attributable and item.pid not in attributable]
            if not additions:
                break
            for item in additions:
                self.identities[item.pid] = item
                attributable.add(item.pid)
        return snapshot

    def live_descendants(self) -> list[ProcessIdentity]:
        snapshot = self.capture()
        return [
            identity for pid, identity in self.identities.items()
            if pid != self.process.pid and identity.matches(snapshot.get(pid))
        ]

    def signal_recorded(self, identities: list[ProcessIdentity], sig: signal.Signals) -> None:
        snapshot = self.capture()
        for identity in reversed(identities):
            if not identity.matches(snapshot.get(identity.pid)):
                continue
            try:
                os.kill(identity.pid, sig)
                (self.kill_pids if sig == signal.SIGKILL else self.term_pids).append(identity.pid)
            except ProcessLookupError:
                pass

    def finish(self, grace: float, *, terminate_root: bool) -> None:
        # Give the supervisor its normal cancellation path before touching its workers.
        self.capture()
        if terminate_root and self.process.poll() is None:
            self.process.terminate()
            deadline = time.monotonic() + grace
            while self.process.poll() is None and time.monotonic() < deadline:
                self.capture()
                time.sleep(0.05)
        descendants = self.live_descendants()
        self.signal_recorded(descendants, signal.SIGTERM)
        deadline = time.monotonic() + grace
        while self.live_descendants() and time.monotonic() < deadline:
            time.sleep(0.05)
        self.signal_recorded(self.live_descendants(), signal.SIGKILL)
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait()
        deadline = time.monotonic() + min(1.0, grace)
        while self.live_descendants() and time.monotonic() < deadline:
            time.sleep(0.05)
        if self.live_descendants():
            self.tracking_errors.append("Recorded descendants remained alive after bounded cleanup.")


def run_command(
    command: list[str], *, cwd: Path, timeout: float,
    env: dict[str, str] | None = None, termination_grace: float = 3.0,
    poll_interval: float = 0.15,
) -> dict[str, Any]:
    """Run one command; record output and limit cancellation cleanup as well."""
    started = time.monotonic()
    result: dict[str, Any] = {"command": command, "timeoutSeconds": timeout, "terminationGraceSeconds": termination_grace}
    try:
        process = subprocess.Popen(
            command, cwd=cwd, env=env, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, text=True, errors="replace", start_new_session=True,
        )
    except OSError as error:
        return {**result, "status": "failed", "exitCode": None, "elapsedSeconds": round(time.monotonic() - started, 3), "output": str(error)}
    tree = CommandProcessTree(process)
    output = ""
    status = "failed"
    try:
        while True:
            tree.capture()
            remaining = timeout - (time.monotonic() - started)
            if remaining <= 0:
                status = "timeout"
                break
            try:
                output, _ = process.communicate(timeout=min(poll_interval, remaining))
                status = "passed" if process.returncode == 0 else "failed"
                break
            except subprocess.TimeoutExpired:
                continue
    except KeyboardInterrupt:
        status = "interrupted"
    finally:
        tree.finish(termination_grace, terminate_root=status in {"timeout", "interrupted"})
        try:
            output, _ = process.communicate(timeout=termination_grace)
        except subprocess.TimeoutExpired:
            # A process escaping between snapshots may still own a pipe. Never
            # signal an unattributed PID or block indefinitely waiting for it.
            tree.tracking_errors.append("Output pipe remained open after recorded descendants stopped.")
            if process.stdout is not None:
                process.stdout.close()
    if tree.tracking_errors and status == "passed":
        status = "failed"
    return {
        **result, "status": status, "exitCode": process.returncode,
        "elapsedSeconds": round(time.monotonic() - started, 3), "output": output,
        "cleanup": {"recordedPIDs": sorted(tree.identities), "terminatedPIDs": tree.term_pids, "killedPIDs": tree.kill_pids, "trackingErrors": tree.tracking_errors},
    }


def atomic_report(path: Path, report: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + ".tmp")
    temporary.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    temporary.replace(path)


def source_snapshot(root: Path) -> dict[str, Any]:
    def git(*arguments: str) -> bytes:
        return subprocess.check_output(["git", "-C", str(root), *arguments])

    head_revision = git("rev-parse", "HEAD").decode().strip()
    # Reports and documentation may be saved after packaging. Only changes to
    # the sources represented by this fingerprint make the package stale.
    source_paths = (
        "app", "backend/src", "backend/model_catalog.json", "backend/python-runtime.json",
        "backend/pyproject.toml", "backend/uv.lock", "scripts",
    )
    revision = git("rev-list", "-1", "HEAD", "--", *source_paths).decode().strip()
    if not revision:
        raise ValueError("No committed revision exists for the packaged source paths.")
    dirty = bool(git("status", "--porcelain=v1", "--untracked-files=normal", "--", *source_paths).strip())
    paths = git(
        "ls-files", "--cached", "--others", "--exclude-standard", "-z", "--",
        *source_paths,
    ).split(b"\0")
    digest = hashlib.sha256()
    for raw_path in sorted(set(paths) - {b""}):
        path = root / os.fsdecode(raw_path)
        digest.update(raw_path + b"\0")
        if path.is_symlink():
            digest.update(b"symlink\0" + os.fsencode(os.readlink(path)))
        elif path.is_file():
            digest.update(b"file\0" + path.read_bytes())
        else:
            digest.update(b"missing\0")
        digest.update(b"\0")
    return {"revision": revision, "shortRevision": revision[:12], "headRevision": head_revision,
            "dirty": dirty, "fingerprint": digest.hexdigest()}


def validate_bundle_source(plist: dict[str, Any], source: dict[str, Any]) -> None:
    if plist.get("MultiASRSourceRevision") not in {source["revision"], source["shortRevision"]}:
        raise ValueError("Packaged source revision differs from the current source revision.")
    if type(plist.get("MultiASRSourceDirty")) is not bool or plist["MultiASRSourceDirty"] != source["dirty"]:
        raise ValueError("Packaged dirty-tree marker differs from the current working tree.")
    if plist.get("MultiASRSourceFingerprint") != source["fingerprint"]:
        raise ValueError("Packaged source content differs from the current source files.")
