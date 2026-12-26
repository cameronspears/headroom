"""Compare two release binaries with the same old estimates and short reservation.

python3 bench/prove-waits.py /path/to/old/headroom .build/release/headroom
"""
import json
import os
from pathlib import Path
import shlex
import statistics
import subprocess
import sys
import tempfile
from threading import Timer
import time


def swapouts():
    lines = subprocess.check_output(["/usr/bin/vm_stat"], text=True).splitlines()
    return int(next(s for s in lines if s.startswith("Swapouts:")).split()[1].rstrip("."))


def trial(binary, task):
    with tempfile.TemporaryDirectory(prefix="headroom-proof.") as tmp:
        root = Path(tmp)
        env = dict(os.environ, HEADROOM_STATE_DIR=tmp)
        # Deliberately mix a small check and a big job in the old program-wide history.
        names = ("headroom", "python3", "Python", "python -c", "python known.py")
        (root / "profiles.json").write_text(json.dumps({
            name: {"peak": 2048 << 20, "runs": 5} for name in names}))
        (root / "known.py").write_text("print('done')")
        commands = {"check": shlex.quote(str(binary)) + " check 0.01",
                    "stdin": "python3 - < known.py", "inline": "python3 -c 'print(123)'",
                    "known": "python3 known.py"}
        deadline = time.monotonic() + 600
        while True:
            status = json.loads(subprocess.check_output([binary, "status", "--json"], env=env))["status"]
            free = status["availableBytes"]
            if free >= 3 << 30 and status["pressure"] == "normal":
                break
            if time.monotonic() >= deadline:
                sys.exit("Wait for 3 GB free and normal memory pressure.")
            time.sleep(2)
        # A real reservation file, without allocating gigabytes. Runner ignores it
        # after ten seconds, so an eight-second-old one expires in two seconds.
        (root / "batches").mkdir()
        reservation = dict(pid=os.getpid(), label="test", total=1, running=1, done=0, failed=0,
                           reserved=free - (1280 << 20), updated=time.time() - 978307200 - 8)
        before = swapouts()
        (root / "batches/other.json").write_text(json.dumps(reservation))
        start = time.monotonic()
        with subprocess.Popen([binary, "run", "--", commands[task]], cwd=tmp, env=env,
                              stdout=subprocess.PIPE, text=True) as child:
            timer = Timer(8, child.terminate)
            timer.start()
            try:
                for line in child.stdout:
                    if "[1/1] started" in line:
                        delay = time.monotonic() - start
                        break
                else:
                    raise RuntimeError("No start recorded")
                if child.wait(timeout=5):
                    raise RuntimeError("Job failed")
            finally:
                timer.cancel()
        # Same observation time for each version, including early completions.
        time.sleep(max(0, start + 3 - time.monotonic()))
        pages = swapouts() - before
        print(binary.parent.name, task, free >> 20, "MiB free", round(delay*1000, 3),
              "ms to start", pages, "pages swapped out", flush=True)
        return delay, pages


if __name__ == "__main__":
    binaries = [Path(arg).resolve() for arg in sys.argv[1:]]
    if len(binaries) not in (1, 2) or len(set(binaries)) != len(binaries):
        sys.exit("Pass one or two headroom binaries.")
    tasks = ("check", "stdin", "inline", "known")
    runs = {b: {t: [] for t in tasks} for b in binaries}
    for i in range(3):
        for task in tasks:
            for b in binaries[::1 if i % 2 == 0 else -1]:
                runs[b][task].append(trial(b, task))
    totals = []
    for b, results in runs.items():
        medians = {t: statistics.median(d for d, _ in rows) for t, rows in results.items()}
        pages = sum(p for rows in results.values() for _, p in rows)
        print(b, "median ms", {t: round(s*1000, 2) for t, s in medians.items()}, "swap pages", pages)
        totals.append((medians, pages))
    if len(totals) == 2:
        (old, old_pages), (new, new_pages) = totals
        if not all(new[t] < 0.5 and old[t] >= 1.8 for t in tasks[:-1]) or min(old["known"], new["known"]) < 1.8:
            sys.exit("No clear improvement or known heavy job started early.")
        if new_pages > old_pages:
            sys.exit("More swap writes on this Mac during the new runs.")
