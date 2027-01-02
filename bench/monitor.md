# Governor tick measurements

Baseline ef9b803, Apple M4 (10 cores, 16 GiB), macOS 26.6.2 (25G83), arm64 Swift 6.1.2. Other agents were working throughout. No memory load generator or machine-wide tuning.

## Where the time went

The installed 0.1.3 (4) process used 41.3 and 38.7 ms of CPU per second in two 30-second windows. Its physical footprint was about 45–51 MiB. Interrupt wakeups averaged 16.2 and 13.8/s. Disk reads averaged 15.2 and 0 KiB/s and writes 22 and 28 KiB/s. There was no second resident Headroom executable in the process snapshots. Seven separately attributed Codex plug-in helpers held about 330 MiB with zero measured CPU growth over five seconds.

Two short stack samples pointed to repeated admission estimates, history work and batch directory reads. In the second, 21 main timer samples were in decisions, 15 in process discovery and 12 in a profile save. The save decoded the full profile file under the shared writer lock. These sample counts are directional. Profile saves can still be expensive. A warm report took 1.96–2.50 ms including 0.35–0.45 ms for its process snapshot. Reports run every 20 s in the background and every 2 s with the panel open. This excludes actual rendering.

A native loop on this machine measured 8–18 µs CPU per two-call UID PID listing, 87–215 µs for BSD information on 457–458 PIDs and 7–14 µs for 24 repeated self rusage queries. Those warm costs suggest a floor of tens of microseconds for a quiet 24-job sample before Swift bookkeeping. Different PIDs, churn, scheduling and colder cores cost more. The 100 ms safety timer, immediate fork/exec notifications with 20 ms spacing, full refresh every tenth scan and pressure source are unchanged.

## Reproduce

From the candidate checkout with a separate baseline tree:

```sh
nice -n 10 python3 bench/monitor.py /path/to/ef9b803 .
swift build -c release -j 2
python3 scripts/test-recovery.py .build/release/headroom
```

Use only trusted trees. The script compiles temporary copies with swiftc -O and whole-module optimization. Both run in watch mode with fresh private state. The harness removes the priority change that even a watch-only tick would otherwise make. It never runs an enforcing governor. The separate recovery test scopes enforcement to its own children, records two holds, kills its disposable watcher and checks that a new watcher releases both.

Fixed runs measure 200 consecutive ticks without process discovery. Scan runs measure 30 ticks spaced by 100 ms plus work, including the live process scan. Synthetic cases replace its result with zero or 24 workers in six groups and read the benchmark process's own kernel usage for each worker. The 24-worker cases seed 256 finished crowds, a 32-sample history for each kind and synthetic 100 MiB tree peaks. Four waiting jobs use a simulated 1 MiB budget. The -1 case keeps the actual discovered jobs. No UI, fork callbacks or production history are loaded. The harness checks learning, waiting, progress, PID reuse and reparenting and requires a lower median CPU cost on the fixed running workload. The kernel observations and the simulated jobs serve different purposes.

## Results

Two passes, three runs per build per pass, alternating order within each pass. CPU and wall times in ms per tick. Brackets show the range of run means. Each p95 is the median of six within-run percentiles.

| Workload | Baseline CPU | Candidate CPU | Mean wall, old → new | p95 wall, old → new |
|---|---|---|---|---|
| fixed, 24 jobs, 4 waiting | 0.091 [0.089–0.096] | 0.084 [0.081–0.090] | 0.092 → 0.085 | 0.122 → 0.111 |
| fixed, 24 jobs, 0 waiting | 0.089 [0.085–0.125] | 0.045 [0.044–0.055] | 0.090 → 0.046 | 0.125 → 0.050 |
| scan, 24 jobs, 4 waiting | 0.838 [0.612–1.029] | 0.826 [0.682–1.047] | 0.862 → 0.840 | 1.931 → 2.147 |
| scan, 24 jobs, 0 waiting | 0.894 [0.600–0.942] | 0.651 [0.606–0.812] | 0.915 → 0.688 | 2.093 → 2.179 |
| scan, 0 jobs, 0 waiting | 0.535 [0.383–0.591] | 0.472 [0.384–0.669] | 0.554 → 0.553 | 1.817 → 1.706 |
| Discovered jobs | 1.145 [0.913–1.530] | 0.813 [0.614–0.964] | 1.195 → 0.828 | 2.815 → 1.971 |

Live discovery found 18–26 jobs. Median end RSS was 11.0 versus 10.8 MiB, with 30 versus 30 interrupt wakeups per 30 ticks.

All six discovered-job pairs used less CPU in the candidate, about 29% less at the median. At ten ticks/s that saves about 3.3 ms of CPU per second, or 0.33 percentage points of one core in this harness. The larger fixed-workload gain isolates the cost of computing estimates with no admission pending. When a job waits, settled sizes augment only the relevant groups and history is rebuilt only on actual expiry. The waiting and empty full-scan ranges overlap substantially. The two synthetic 24-job scan cases had higher median p95 wall times, so these measurements do not establish a general tail-latency improvement.

The installed app was never replaced. Full production CPU savings, real pressure handling, live panel interaction and the launchd handoff still need a coordinated check with an empty queue. The installer releases waiting jobs and re-registers the disk agent if installed.
