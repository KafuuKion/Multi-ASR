#!/usr/bin/env python3
"""Read-only project disk/Git metadata audit; never follow links or read large files."""

from __future__ import annotations

import argparse
import collections
import datetime
import json
import os
from pathlib import Path
import subprocess


def git(root: Path, *args: str, input_text: str | None = None) -> str:
    return subprocess.check_output(
        ["git", *args], cwd=root,
        input=None if input_text is None else input_text.encode(),
    ).decode()


def audit(root: Path) -> dict:
    tracked = set(git(root, "ls-files", "-z").split("\0")) - {""}
    status = git(root, "status", "--porcelain=v1", "--untracked-files=all", "--ignored=matching").splitlines()
    seen: dict[tuple[int, int], str] = {}
    totals: dict[str, dict] = collections.defaultdict(lambda: {
        "entries": 0, "logicalBytes": 0, "allocatedBytes": 0,
        "uniqueAllocatedBytes": 0, "files": 0, "symlinks": 0, "directories": 0,
    })
    git_totals: dict[str, int] = collections.defaultdict(int)
    large, tracked_files, errors = [], [], []
    stack = [root]
    while stack:
        directory = stack.pop()
        try:
            with os.scandir(directory) as entries:
                for entry in entries:
                    path = Path(entry.path)
                    relative = str(path.relative_to(root))
                    try:
                        stat = entry.stat(follow_symlinks=False)
                    except OSError as exc:
                        errors.append({"path": relative, "error": str(exc)})
                        continue
                    allocated = stat.st_blocks * 512
                    key = (stat.st_dev, stat.st_ino)
                    unique = key not in seen
                    first_path = seen.setdefault(key, relative)
                    parts = relative.split("/")
                    top = parts[0]
                    total = totals[top]
                    total["entries"] += 1
                    total["logicalBytes"] += stat.st_size
                    total["allocatedBytes"] += allocated
                    total["uniqueAllocatedBytes"] += allocated if unique else 0
                    if top == ".git" and len(parts) > 1:
                        git_totals[parts[1]] += allocated if unique else 0
                    symlink = entry.is_symlink()
                    is_directory = entry.is_dir(follow_symlinks=False)
                    total["symlinks" if symlink else "directories" if is_directory else "files"] += 1
                    if is_directory:
                        stack.append(path)
                    elif not symlink:
                        item = {
                            "path": relative, "logicalBytes": stat.st_size,
                            "allocatedBytes": allocated, "device": stat.st_dev,
                            "inode": stat.st_ino, "hardlinkCount": stat.st_nlink,
                            "deduplicated": not unique,
                            "sameInodeAs": None if unique else first_path,
                            "tracked": relative in tracked, "category": top,
                        }
                        if stat.st_size >= 1024 * 1024 or allocated >= 1024 * 1024:
                            large.append(item)
                        if relative in tracked:
                            tracked_files.append(item)
        except OSError as exc:
            errors.append({"path": str(directory.relative_to(root)), "error": str(exc)})

    names = dict(line.partition(" ")[::2] for line in git(root, "rev-list", "--objects", "--all").splitlines())
    object_metadata = git(
        root, "cat-file", "--batch-check=%(objectname) %(objecttype) %(objectsize) %(objectsize:disk)",
        input_text="\n".join(names) + "\n",
    )
    blobs = []
    for line in object_metadata.splitlines():
        object_id, object_type, size, disk = line.split()
        if object_type == "blob":
            blobs.append({
                "object": object_id, "path": names[object_id], "logicalBytes": int(size),
                "objectDiskBytes": int(disk), "category": "reachable-history-blob",
            })
    head = []
    for line in git(root, "ls-tree", "-rl", "HEAD").splitlines():
        metadata, path = line.split("\t", 1)
        _, object_type, object_id, size = metadata.split()
        if object_type == "blob":
            head.append({"path": path, "object": object_id, "logicalBytes": int(size), "category": "HEAD-blob"})
    head_ids = {item["object"] for item in head}
    for blob in blobs:
        blob["presentInHEAD"] = blob["object"] in head_ids
    return {
        "schemaVersion": 1,
        "snapshotTime": datetime.datetime.now(datetime.timezone(datetime.timedelta(hours=8))).isoformat(),
        "root": str(root), "head": git(root, "rev-parse", "HEAD").strip(),
        "branch": git(root, "status", "--short", "--branch").strip(),
        "gitStatus": status, "gitCountObjects": git(root, "count-objects", "-v").splitlines(),
        "deduplication": {
            "scope": "project metadata; symlinks not followed; allocated bytes from st_blocks*512; same device+inode counted once",
            "apfsCloneAndCompression": "APFS shared extents and filesystem compression cannot be deduplicated by stat; category totals include directory metadata",
            "modelsContentRead": False,
            "git": "each reachable object ID counted once; HEAD and history overlap and must not be summed; objectDiskBytes is compressed representation length, not filesystem blocks",
        },
        "directoryMetadata": dict(sorted(totals.items(), key=lambda item: -item[1]["uniqueAllocatedBytes"])),
        "gitDirectoryAllocatedBytes": dict(sorted(git_totals.items(), key=lambda item: -item[1])),
        "largeFiles": sorted(large, key=lambda item: -item["allocatedBytes"]),
        "trackedWorkingTreeFiles": sorted(tracked_files, key=lambda item: -item["logicalBytes"]),
        "reachableHistoryBlobs": sorted(blobs, key=lambda item: -item["logicalBytes"]),
        "headBlobs": sorted(head, key=lambda item: -item["logicalBytes"]),
        "errors": errors,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    result = audit(root)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps({"head": result["head"], "output": str(args.output), "errors": result["errors"]}))


if __name__ == "__main__":
    main()
