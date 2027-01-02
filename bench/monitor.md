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

## Whole app and learned profiles

Another 30 seconds of proc_pid_rusage on the installed app averaged 42.7 ms CPU/s, about 4.3% of one core. An overlapping 24 s sample at 5 ms intervals found 4,040 of 4,227 main-thread samples in the event loop's Mach wait. Of the rest, 118 were in the periodic governor tick, including 34 in admission (12 in batch discovery), 32 in process discovery, 19 in profile saves and 10 in job usage reads. AppKit layout included 18 samples in SwiftUI rendering. There was no recurring shell launch in these stacks. Sampling may perturb the app, and these are stack counts, not precise CPU shares.

At 10 ticks/s, the original 0.332 ms/tick difference is about 8% of that whole-process CPU budget. The installed app's workload, enforcement, accumulated profiles, extra birth ticks and rendering differ from the benchmark. No whole-app gain is claimed. The disk log had no run in the hour ending around 20:52 local time. Only 25 hooks were logged in an hour. Twelve private Codex hooks checking pwd with 331 synthetic heavy entries averaged 3.34 ms child CPU and took 4.14 ms median wall including launch. At that observed rate hooks contributed little steady-state CPU.

### Save cost

The live file held 2,406 keys, 331 over the hook threshold and 1,114 with speed data. Use these commands for a synthetic file of that shape and for replay checks.

```sh
nice -n 10 python3 bench/profiles.py /path/to/ef9b803 .
swiftc Sources/HeadroomCore/*.swift scripts/test-profiles.swift -o .build/test-profiles
HEADROOM_STATE_DIR=$(mktemp -d) .build/test-profiles
```

Each row summarizes six runs per build. Caller time combines recording and submitting the save with draining it after one 100 ms sleep, excluding sleep. Immediate drain measures the whole path through atomic file replacement and hook publication without that sleep. CPU includes background work. Times in ms.

| Completions | Caller median [range], old → new | Immediate drain wall, old → new | Immediate drain CPU, old → new |
|---|---|---|---|
| 1 | 20.34 [19.80–21.71] → 0.50 [0.47–0.57] | 20.05 → 19.42 | 19.86 → 19.31 |
| 24 | 29.56 [28.21–34.55] → 0.50 [0.48–0.53] | 29.02 → 19.65 | 28.80 → 19.35 |

The burst previously spent about 9 ms rebuilding a lowercase index 24 times. The new index tracks spellings and consults current peaks for collisions. Actual JSON work still costs roughly 19 ms. The governor now submits the pending changes to a worker and picks up a completed merge on a subsequent tick. Local measurements remain visible immediately. Other writers' updates become visible on adoption. A failed lock or write retains all pending changes. On success, newer local changes replay on top of the merge. Batches still save synchronously. Quit releases paused jobs before draining an in-flight write.

### Scheduling delays are separate

During one hour of observation, 87 completed enforce-mode decisions logged 733 summed waiting seconds, including tests and overlapping waits. The median was 2 s and the longest 108 s. A single historical batch named head recorded 3,401,456,800 bytes and 8.53 cores. The 22 holds labeled head in that hour logged 71 total waiting seconds. The historical command itself is unknown.

Two pairs of private scoped trials with /usr/bin/head reading one line from a pipe and a simulated 1 GiB budget reproduced the effect. Without history the worker stayed running. With that peak the governor recorded a stop both times and resumed it on quit. This suggests misattribution can delay small tools much longer than CPU overhead alone. No profile was cleared and no previously heavy command was exempted from admission. Changing attribution requires identifying which step incurred a batch peak without losing protection for a genuinely heavy step.

### Final combined branch recheck

The earlier six-run table covers the governor-only change. A fresh three-pair comparison of both changes against ef9b803 found 11 live jobs throughout. Median per-run mean CPU was 0.803 → 0.639 ms/tick for discovered work, 0.083 → 0.044 for fixed running workers and 0.087 → 0.080 for fixed workers with four waiting. Full scans of synthetic jobs again varied with unrelated churn. Empty was 0.530 → 0.524, four waiting 1.130 → 0.996 and all running 0.693 → 0.888 ms. The last case reversed direction compared with the earlier run. These scan cases do not justify a universal speedup claim.

## Compound command attribution

The runner starts a shell for each input line and samples its descendants by parent PID. The earlier runner labeled this combined peak, CPU, duration and speed with the heaviest known program on the line, falling back to the first program. In a private release run of `head -c 1 input && python3 worker.py`, a 40 MiB allocation in the second step recorded 48,218,712 bytes against head. In `python3 worker.py | head -1` a prior 4 MiB estimate for head was enough to win over the unknown producer and receive a 49,087,280 byte peak. Nested shell commands and quoted and unquoted command substitutions reproduced the issue too. This demonstrates a mechanism. The old 3.4 GB record does not identify the original command.

For recognized multi-program commands, Headroom now records the tree measurement under an ordered group of normalized program kinds. The key includes a short digest of those names so that long labels and repeated kinds remain distinct. The hook checks the group and its members. Individual peaks remain admission floors. A first-time group reserves at least the unknown-job budget and joins the measurement queue even if it starts with a familiar probe. Anonymous inputs continue to require measurement. The runner still charges a single program for its own descendants. The tests found no evidence that unrelated processes outside the sampled tree contributed.

The parser is a heuristic. Different argument lists, pipeline operators and conditionals can share the same ordered program kinds. It cannot recover every operation hidden in dynamic shell code. Existing ambiguous records remain in force, including the observed head estimate. No automatic migration, reset or special exemption is applied. A real standalone measurement may still update that program through ordinary learning.

### Repeat the proof

Use a release CLI from 81cc92a as the first argument. The test runs one small worker at a time, checks which key actually learned its peak and scales just that private entry to 1 GiB. A peer reservation expires after about 1.5 s. The unknown-work case uses a peer measurement instead. Add `--observed` to replay 3,401,456,800 bytes when the Mac has enough room after the peer exits. Real memory pressure or inadequate room can extend admission waits.

```sh
python3 bench/prove-attribution.py /path/to/previous/headroom .build/release/headroom
swiftc Sources/HeadroomCore/*.swift scripts/test-attribution.swift -o .build/test-attribution
HEADROOM_STATE_DIR=$(mktemp -d) .build/test-attribution
```

| 1 GiB replay, time to start | Previous | Candidate |
|---|---:|---:|
| Standalone head after learning the group, median of three | 1,529 ms | 10 ms |
| Same heavy group | 1,532 ms | 1,522 ms |
| Pipeline containing a known heavy worker | 1,522 ms | 1,521 ms |
| Standalone head with a legacy heavy record | 1,521 ms | 1,521 ms |
| Unknown worker beside a small probe while a peer measures | 7 ms | 1,521 ms |

The last four rows are individual safety checks. At the historical 3.4 GB estimate, the standalone comparison ranged from 1.53 to 8.05 s before and 6.2 to 9.2 ms after across three trials. The legacy record still waited 1.52 s. The historical estimate was close to the available budget, so the 1 GiB replay isolates the reservation more reliably. The regular wait suite also passed with zero swap pages during its runs.
