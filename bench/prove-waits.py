"""Compare two release binaries with the same old estimates and short reservation.

python3 bench/prove-waits.py /path/to/old/headroom .build/release/headroom
python3 bench/prove-waits.py --overlap /path/to/old/headroom .build/release/headroom
"""
import json
import mmap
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


def overlap(binary, reader):
    """Measure real process footprints. Only the other batch's reservation is synthetic."""
    with tempfile.TemporaryDirectory(prefix="headroom-proof.") as tmp:
        root = Path(tmp)
        env = dict(os.environ, HEADROOM_STATE_DIR=tmp)
        def snapshot():
            return json.loads(subprocess.check_output([reader, "status", "--json"], env=env))
        status = snapshot()["status"]
        if status["availableBytes"] < 3 << 30 or status["pressure"] != "normal":
            sys.exit("Wait for 3 GB free and normal pressure before benchmarking.")
        size = 160 << 20
        (root / "profiles.json").write_text(json.dumps({"python render.py": {"peak": size, "runs": 5}}))
        (root / "render.py").write_text(
            "import os, time, pathlib\n"
            "block = os.urandom(1 << 20) * 160\n"
            "pathlib.Path('worker').write_text(str(os.getpid()))\n"
            "time.sleep(1.25)\n")
        # Model a second batch that already holds 160 MiB and reserves space
        # for its next step. Its current allocation is released after 1.25 s.
        # Explicit unmap, since the Python allocator can retain freed blocks.
        block = mmap.mmap(-1, size, flags=mmap.MAP_PRIVATE | mmap.MAP_ANON)
        chunk = os.urandom(1 << 20)
        for _ in range(size // len(chunk)):
            block.write(chunk)
        (root / "batches").mkdir()
        reserve = root / "batches/other.json"
        reserve.write_text(json.dumps(dict(pid=os.getpid(), label="test", total=1,
            running=1, done=0, failed=0, updated=time.time() - 978307200,
            reserved=status["availableBytes"] - (512 << 20))))
        before = swapouts()
        peak, samples, released = 0, 0, None
        start = time.time()
        with subprocess.Popen([binary, "run", "-j", "2"], cwd=tmp, env=env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as batch:
            try:
                batch.stdin.write("python3 render.py\nhead -c 1 render.py > checked\n")
                batch.stdin.close()
                while batch.poll() is None:
                    elapsed = time.time() - start
                    if elapsed > 10:
                        raise TimeoutError("Batch did not make progress")
                    if released is None and elapsed >= 1.25:
                        block.close()
                        released = time.time()
                        reserve.unlink()
                    mem = {m["proc"]["pid"]: m["proc"]["footprint"]
                           for g in snapshot()["groups"] for m in g["members"]}
                    worker = (root / "worker")
                    pid = int(worker.read_text() or "0") if worker.exists() else 0
                    if mem.get(pid, 0) >= size:
                        samples += 1
                    peak = max(peak, mem[os.getpid()] + mem.get(pid, 0) + mem.get(batch.pid, 0))
                    time.sleep(.06)
            finally:
                if batch.poll() is None:
                    batch.terminate()
            log = batch.stdout.read()
            assert batch.returncode == 0 and samples >= 3 and released is not None, log
        assert (root / "checked").read_text() == "i"
        delay = (root / "checked").stat().st_mtime - start
        written = swapouts() - before
        print(binary, "peak bytes", peak, "check ms", int(delay * 1000),
              "swap pages", written, "free MiB", status["availableBytes"] >> 20, flush=True)
        return peak, delay


def compare_overlap(old, new):
    results = {old: [], new: []}
    for pair in [(old, new), (new, old), (old, new)]:
        for binary in pair:
            results[binary].append(overlap(binary, new))
    peaks, delays = zip(*[(statistics.median(m), statistics.median(t))
                          for m, t in (zip(*rows) for rows in results.values())])
    print("Median peak bytes", peaks, "saved", peaks[0] - peaks[1], "median check seconds", delays)
    assert peaks[0] - peaks[1] > 128 << 20 and delays[0] > 1 and delays[1] < .5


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
    if len(sys.argv) == 4 and sys.argv[1] == "--overlap":
        compare_overlap(*(Path(arg).resolve() for arg in sys.argv[2:]))
        sys.exit(0)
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
