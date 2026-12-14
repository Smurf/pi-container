import os, pty, sys, time, select, signal, array, termios, fcntl

def set_winsize(fd, rows=24, cols=80):
    buf = array.array('H', [rows, cols, 0, 0])
    try: fcntl.ioctl(fd, termios.TIOCSWINSZ, buf)
    except OSError: pass

os.environ["TERM"] = "xterm-256color"
cmd = sys.argv[1:] or ["pi"]
pid, master = pty.fork()
if pid == 0:
    try: os.execvpe(cmd[0], cmd, os.environ)
    except Exception: os._exit(127)

set_winsize(master)
output = b""
t0 = time.time()
stages = [(2.0,b"hello world"),(4.0,b"\x7f"*150),(6.0,b"more typing"),(8.0,b"\x08"*100),(10.0,b"\x03")]
sent = [False]*len(stages)
status = None
while time.time()-t0 < 14:
    r,_,_ = select.select([master],[],[],0.2)
    if master in r:
        try:
            d = os.read(master, 65536)
            if d: output += d
        except OSError: pass
    el = time.time()-t0
    for i,(t,b) in enumerate(stages):
        if el >= t and not sent[i]:
            try: os.write(master, b)
            except OSError: pass
            sent[i] = True
    wp, st = os.waitpid(pid, os.WNOHANG)
    if wp == pid:
        status = st; break
if status is None:
    print("RESULT: still running after 14s (NO crash)")
    try: os.kill(pid, signal.SIGKILL)
    except Exception: pass
    try: os.waitpid(pid,0)
    except Exception: pass
else:
    if os.WIFSIGNALED(status):
        print("RESULT: CHILD CRASHED, signal =", signal.Signals(os.WTERMSIG(status)).name)
    elif os.WIFEXITED(status):
        print("RESULT: child exited, code =", os.WEXITSTATUS(status))
# show any line mentioning error/fault/download for diagnosis
tail = output[-4000:].decode(errors="replace")
for kw in ("download", "Download", "error", "Error", "fault", "segment", "cannot", "denied", "read-only"):
    if kw in tail:
        idx = tail.rfind(kw)
        print("KW[%s]: ...%s..." % (kw, tail[max(0,idx-40):idx+60].replace("\n"," ")))
print("=== end ===")