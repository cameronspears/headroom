"""Compare two release CLIs with private profiles, fake reservations and a 40 MiB worker."""
import argparse
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile
import time

args = argparse.ArgumentParser(description=__doc__)
args.add_argument("before", type=Path)
args.add_argument("after", type=Path)
args.add_argument("--observed", action="store_true", help="replay the 3.4 GB observation instead of 1 GiB")
options = args.parse_args()
before, after = options.before.resolve(), options.after.resolve()
if before == after:
    args.error("Use two distinct release binaries")
read = "head -c 1 input"
chain = read + " && python3 worker.py"
pipe = "python3 worker.py | head -1"
large = 3401456800 if options.observed else 1 << 30


def exercise(binary, command, seed=None, replay=None, measuring=False):
    with tempfile.TemporaryDirectory(prefix="headroom-proof.") as tmp:
        root = Path(tmp)
        env = dict(os.environ, HEADROOM_STATE_DIR=tmp, HOME=tmp, CODEX_HOME=tmp)
        def call(*args, data=None):
            return subprocess.check_output([binary, *args], cwd=root, env=env, text=True, input=data)
        status = json.loads(call("status", "--json"))["status"]
        if status["pressure"] != "normal" or status["availableBytes"] < 3 << 30:
            sys.exit("Need normal pressure and 3 GiB available for these comparisons.")
        (root / "input").write_text("example\n")
        (root / "worker.py").write_text(
            "import time\nblock=bytearray(40 << 20)\ntime.sleep(.72)\nprint('done')\n")
        profiles = root / "profiles.json"
        if seed:
            profiles.write_text(json.dumps({k: {"peak": v, "runs": 1} for k, v in seed.items()}))
        if replay:
            # Discover which key receives a real process-tree measurement, then replay
            # a large observation under that exact key without allocating gigabytes.
            call("run", "--", replay)
            learned = json.loads(profiles.read_text())
            key, = [k for k, entry in learned.items() if entry["peak"] >= 40 << 20]
            if binary == before:
                assert key == "head", learned
            else:
                assert key.startswith("batch ") and "speed" in learned[key], learned
                assert "python worker.py" not in learned and "head" not in learned
            learned[key]["peak"] = large
            profiles.write_text(json.dumps(learned))
            if binary == after:
                payload = lambda cmd: json.dumps({"tool_input": {"command": cmd}})
                assert "peaks at" in call("hook", "--codex", data=payload(replay))
                assert "peaks at" not in call("hook", "--codex", data=payload(read))
        # A peer batch constrains available room, or owns the first measurement, for ~1.5 s.
        reservation = dict(pid=os.getpid(), total=1, done=0, failed=0, running=1, label="fixture",
                           updated=time.time()-978307200-8.5, reserved=status["availableBytes"]-(1280 << 20))
        if measuring:
            reservation.update(measuring=os.getsid(0) + 1, reserved=0)
        batches = root / "batches"
        batches.mkdir(exist_ok=True)
        (batches / "other.json").write_text(json.dumps(reservation))
        start = time.monotonic()
        with subprocess.Popen([binary, "run", "--", command], cwd=root, env=env,
                              stdout=subprocess.PIPE, text=True) as proc:
            delay = None
            for line in proc.stdout:
                if "[1/1] started" in line:
                    delay = time.monotonic()-start
            assert proc.wait() == 0 and delay is not None
        return delay


for case, params in [("standalone", dict(command=read, replay=chain)),
                      ("whole command", dict(command=chain, replay=chain)),
                      ("known member", dict(command=pipe, seed={"python worker.py": large})),
                      ("legacy", dict(command=read, seed={"head": large})),
                      ("unknown beside probe", dict(command=chain, seed={"head": 1 << 20}, measuring=True))]:
    results = {before: [], after: []}
    for trial in range(3 if case == "standalone" else 1):
        for binary in ([before, after] if trial % 2 == 0 else [after, before]):
            results[binary].append(exercise(binary, **params))
    old, new = map(statistics.median, results.values())
    print(case, "before/after seconds", *results.values(), flush=True)
    if case == "standalone":
        assert old > 1.2 and new < .5
    else:
        assert new > 1.2
