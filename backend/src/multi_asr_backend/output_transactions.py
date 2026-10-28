"""Publish complete staged files without an unchecked no-overwrite rename."""

from __future__ import annotations

import ctypes
import errno
import os
from pathlib import Path
import sys


# Apple SDK sys/stdio.h and rename(2): RENAME_EXCL atomically rejects an
# existing destination. Availability is still a per-filesystem capability.
RENAME_EXCL = 0x00000004
_UNSUPPORTED = {errno.ENOSYS, errno.EINVAL, errno.ENOTSUP, errno.EOPNOTSUPP}


def _darwin_rename_exclusive(staged: Path, target: Path) -> None:
    library = ctypes.CDLL(None, use_errno=True)
    try:
        rename = library.renamex_np
    except AttributeError as error:
        raise OSError(errno.ENOSYS, "renamex_np is unavailable", str(target)) from error
    rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    if rename(os.fsencode(staged), os.fsencode(target), RENAME_EXCL) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), str(target))


def publish_file(staged: str | Path, target: str | Path, *, overwrite: bool = False) -> None:
    """Atomically publish one staged file on its destination filesystem.

    A successful exclusive publication may leave the staged hardlink behind;
    the caller owns staging cleanup. Unsupported exclusive operations fail
    safely, rather than falling back to a replace that could overwrite a file
    created after an existence check.
    """

    staged, target = Path(staged), Path(target)
    if overwrite:
        os.replace(staged, target)
        return
    if sys.platform == "darwin":
        try:
            _darwin_rename_exclusive(staged, target)
            return
        except OSError as error:
            if error.errno not in _UNSUPPORTED:
                raise
    try:
        os.link(staged, target, follow_symlinks=False)
    except OSError as error:
        if error.errno in _UNSUPPORTED:
            raise OSError(
                errno.ENOTSUP,
                "Destination filesystem does not support atomic exclusive publication; choose another destination or explicitly allow overwrite.",
                str(target),
            ) from error
        raise
