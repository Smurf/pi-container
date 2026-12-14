#!/usr/bin/env python3
"""Exercise pi's TUI through the real launcher and a pseudo-terminal.

Usage: python3 tests/interactive-smoke.py [image]
Runs offline, without credentials or host workspace mounts.
"""
import array
import fcntl
import os
import pty
import select
import signal
import sys
import termios
import time

image = sys.argv[1] if len(sys.argv) > 1 else "localhost/pi-fedora45"
root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
cmd = [os.path.join(root, "pi-run.sh"), "--image", image, "--network", "none",
       "--no-env-file", "--no-provider-keys", "--pi", "--no-session"]
pid, master = pty.fork()
if pid == 0:
    os.environ["TERM"] = "xterm-256color"
    os.execvpe(cmd[0], cmd, os.environ)

fcntl.ioctl(master, termios.TIOCSWINSZ, array.array("H", [24, 80, 0, 0]))
output = bytearray()
status = None
start = time.monotonic()
actions = [(3.0, b"hello world"), (4.0, b"x" * 150),
           (5.0, b"\x7f" * 150), (6.0, b"\x15/quit\r")]
try:
    while time.monotonic() - start < 20:
        ready, _, _ = select.select([master], [], [], 0.1)
        if ready:
            try:
                data = os.read(master, 65536)
                output.extend(data)
                if len(output) > 65536:
                    del output[:-65536]
            except OSError:
                pass
        elapsed = time.monotonic() - start
        while actions and elapsed >= actions[0][0]:
            _, data = actions.pop(0)
            try:
                os.write(master, data)
            except OSError:
                pass
        done, status = os.waitpid(pid, os.WNOHANG)
        if done:
            break
        status = None
    if status is None:
        raise RuntimeError("timed out waiting for pi to exit")
    if actions or not os.WIFEXITED(status) or os.WEXITSTATUS(status) != 0:
        raise RuntimeError(f"pi exited unexpectedly: {os.waitstatus_to_exitcode(status)}")
    print("interactive smoke test passed")
except Exception as error:
    print(f"interactive smoke test failed: {error}", file=sys.stderr)
    print(output.decode(errors="replace")[-4000:], file=sys.stderr)
    sys.exit(1)
finally:
    if status is None:
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
    os.close(master)
