"""Windows-only non-blocking pipe reads (typed separately for mypy)."""

from __future__ import annotations

import ctypes
import msvcrt
import os
from ctypes import wintypes
from typing import IO

_kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
_kernel32.GetFileType.argtypes = [wintypes.HANDLE]
_kernel32.GetFileType.restype = wintypes.DWORD
_kernel32.PeekNamedPipe.argtypes = [
    wintypes.HANDLE,
    ctypes.c_void_p,
    wintypes.DWORD,
    ctypes.POINTER(wintypes.DWORD),
    ctypes.POINTER(wintypes.DWORD),
    ctypes.c_void_p,
]
_kernel32.PeekNamedPipe.restype = wintypes.BOOL

_FILE_TYPE_PIPE = 3
_MAX_DRAIN_CHUNKS = 16
_DRAIN_CHUNK_BYTES = 4096


def read_available_windows(stream: IO[bytes]) -> bytes:
    handle = wintypes.HANDLE(msvcrt.get_osfhandle(stream.fileno()))
    avail = wintypes.DWORD()
    ok = _kernel32.PeekNamedPipe(
        handle,
        None,
        0,
        None,
        ctypes.byref(avail),
        None,
    )
    if not ok or avail.value == 0:
        return b""
    return stream.read(avail.value)


def stdin_pipe_closed_windows(stream: IO[bytes]) -> bool | None:
    """Check a Windows stdin pipe without leaving a blocking read pending.

    A blocking ``read(1)``/``ReadFile`` on stdin stays pending for the whole
    desktop session; on Windows that keeps the pipe's file object (and the
    UCRT fd lock) busy, so a later ``_fstat64(0)`` from another thread — e.g.
    the MinGW stdio init inside numpy's OpenBLAS DLL — waits forever.
    ``PeekNamedPipe`` never leaves I/O pending.

    If bytes are already buffered in the pipe, Windows ``PeekNamedPipe`` keeps
    returning ``True`` even after the write end closes until those bytes are
    drained. Reading only ``avail.value`` buffered bytes is non-blocking and
    exposes the subsequent ``ERROR_BROKEN_PIPE``.

    Returns ``None`` when *stream* is not backed by a Windows pipe, ``False``
    while the writing end is open, and ``True`` once it closed (EOF) or the
    handle is unusable.
    """
    fd = stream.fileno()
    handle = wintypes.HANDLE(msvcrt.get_osfhandle(fd))
    if _kernel32.GetFileType(handle) != _FILE_TYPE_PIPE:
        return None
    avail = wintypes.DWORD()
    for _ in range(_MAX_DRAIN_CHUNKS):
        ok = _kernel32.PeekNamedPipe(handle, None, 0, None, ctypes.byref(avail), None)
        if not ok:
            # ERROR_BROKEN_PIPE (109) / ERROR_PIPE_NOT_CONNECTED (233) / invalid handle.
            return True
        if avail.value == 0:
            return False
        chunk = os.read(fd, min(int(avail.value), _DRAIN_CHUNK_BYTES))
        if not chunk:
            return True
    return False
