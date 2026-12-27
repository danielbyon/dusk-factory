"""Darwin record locks for the disposable append target."""

import fcntl
import os
import struct

# Darwin's struct flock stores start, length, owner PID, type and origin.
# A zero length covers the whole file, including any later appends.
FLOCK = struct.Struct("@qqihh")


def writer_state(fd):
    """Ask which writer would prevent a read without taking a reader lock."""
    query = FLOCK.pack(0, 0, 0, fcntl.F_RDLCK, os.SEEK_SET)
    answer = fcntl.fcntl(fd, fcntl.F_GETLK, query)
    kind = FLOCK.unpack(answer)[3]
    if kind == fcntl.F_UNLCK:
        return "clear"
    if kind == fcntl.F_WRLCK:
        return "present"
    raise ValueError("unrecognized writer lock")


def reserve_writer(fd):
    fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB, 0, 0, os.SEEK_SET)
