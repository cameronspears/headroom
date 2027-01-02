"""Exercise the CLI's scoped governor with three private sleepers and a fake budget."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(prefix="headroom-proof.") as tmp:
    root = Path(tmp)
    env = dict(os.environ, HEADROOM_STATE_DIR=tmp, HEADROOM_TEST_BUDGET_MB="1")
    sleeper = root / "worker"
    subprocess.run(["clang", "-x", "c", "-", "-o", sleeper], text=True, check=True,
                   input="#include <unistd.h>\nint main(void){sleep(3); return 0;}\n")

    def governor(*args):
        return subprocess.Popen([binary, "govern", "--scope", str(os.getpid()), *args], env=env)

    workers = []
    watcher = governor()
    try:
        time.sleep(0.6)
        assert watcher.poll() is None
        for _ in range(3):
            workers.append(subprocess.Popen([sleeper]))
        stopped = set()
        deadline = time.monotonic() + 2
        while len(stopped) < 2 and time.monotonic() < deadline:
            time.sleep(0.03)
            for child in workers:
                pid, status = os.waitpid(child.pid, os.WNOHANG | os.WUNTRACED)
                if pid and not os.WIFSTOPPED(status):
                    child.returncode = os.waitstatus_to_exitcode(status)
                    raise RuntimeError("Worker exited before the hold check")
                if pid:
                    stopped.add(pid)
        assert len(stopped) == 2, stopped
        assert {row[0] for row in json.loads((root / "paused.json").read_text())} == stopped
        watcher.kill()
        watcher.wait()
        watcher = governor("--watch")
        for child in workers:
            assert child.wait(timeout=6) == 0
        assert watcher.poll() is None
        print("Both stopped workers completed after scoped crash recovery.")
    finally:
        try:
            if watcher.poll() is None:
                watcher.terminate()
                watcher.wait(timeout=5)
        finally:
            for child in workers:
                if child.poll() is None:
                    child.send_signal(signal.SIGCONT)
                    child.wait(timeout=5)
