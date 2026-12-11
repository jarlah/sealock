#!/usr/bin/env python3
"""Run a command in a pseudo-terminal and save its output with timestamps.

usage: record.py <out.json> <cols> <rows> <command> [args...]

The recording is a JSON object {"exit", "cols", "rows", "events"} where each
event is [seconds-since-start, base64-encoded output chunk]. render.js replays
it in a terminal emulator.
"""
import base64
import fcntl
import json
import os
import pty
import select
import struct
import sys
import termios
import time


def main():
    if len(sys.argv) < 5:
        sys.exit(__doc__)
    out_path, cols, rows = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    argv = sys.argv[4:]

    pid, fd = pty.fork()
    if pid == 0:
        # Child: give the pty the requested size before sealock measures it.
        fcntl.ioctl(1, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        os.execvp(argv[0], argv)

    start = time.time()
    events = []
    while True:
        ready, _, _ = select.select([fd], [], [], 60)
        if not ready:
            break
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            break
        if not chunk:
            break
        events.append([round(time.time() - start, 4), base64.b64encode(chunk).decode()])

    _, status = os.waitpid(pid, 0)
    code = os.waitstatus_to_exitcode(status)
    with open(out_path, "w") as handle:
        json.dump({"exit": code, "cols": cols, "rows": rows, "events": events}, handle)
    duration = events[-1][0] if events else 0
    print(f"recorded {os.path.basename(out_path)}: exit {code}, {len(events)} chunks, {duration:.1f}s")
    return code


if __name__ == "__main__":
    sys.exit(main())
