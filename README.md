<div align="center">

# Headroom

**Keep a 16 GB Mac out of swap while AI agents work.**

<p>
  <a href="#install">Install</a> &middot;
  <a href="#what-it-does">What it does</a> &middot;
  <a href="#the-headroom-command">CLI</a> &middot;
  <a href="#disk">Disk</a> &middot;
  <a href="#safety-guarantees">Safety</a> &middot;
  <a href="#proof--benchmarks">Proof</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/hero-dark.png">
  <img src="docs/hero-light.png" width="416" alt="Headroom shows 2.6 GB free of 16 GB. One Blender job is running and five are waiting. An idle node process uses 413 MB.">
</picture>

</div>

---

You ask an AI agent to render a scene, run a test suite, or spawn subagents. It starts 8 heavy processes at once. Each wants 3 GB, your Mac has 16, and within seconds everything is swapping to disk—the cursor stutters, builds crawl, and the machine can lock up.

macOS isn't doing anything wrong: it shares memory fairly because it doesn't know which jobs could have waited. **Headroom does.** It runs as many agent jobs as truly fit and queues the rest at birth, like a ride operator letting people on when there are seats.

> [!NOTE]
> **Native macOS 14+ (Swift & SwiftUI).** No admin rights, no kernel extensions, and zero network calls—everything stays on your Mac.

---

## Install

Requires macOS 14+ and Apple's command line tools (`xcode-select --install`).

```sh
git clone https://github.com/cameronspears/headroom.git
cd headroom
./scripts/install.sh
```

This builds `Headroom.app`, copies it to `/Applications`, and registers it to start at login (and auto-restart if it ever crashes, so no waiting job is ever left paused).

**Connect your agents (optional)**

Run this command to add memory and disk warnings to the agents Headroom detects.

```sh
/Applications/Headroom.app/Contents/Resources/bin/headroom hook install
```

Headroom supports [Codex](https://developers.openai.com/codex/hooks/), [Claude Code](https://code.claude.com/docs/en/hooks), and [Antigravity](https://antigravity.google/docs/hooks/). It keeps the first copy of each settings file with the suffix `.before-headroom`. The warnings leave commands and permissions unchanged.

For Codex alone, use `headroom hook install --codex`. In Codex, type `/hooks` to review the Bash hook before you trust it. Headroom uses `$CODEX_HOME/hooks.json` or `~/.codex/hooks.json`. To remove just the Codex hook, run `headroom hook uninstall --codex`.

---

## What it does

Headroom lists the shared Codex service once and groups plugin helpers by name. It leaves Codex chats and connected helpers running. Automatic cleanup checks that the app that started a Creative Production helper has quit, its input and output pipes are closed and empty, and it has no child processes. Headroom waits for 10 quiet minutes and checks again before closing the helper.

If macOS hides memory pressure or swap use from an agent, Headroom reads the menu bar app’s most recent figures. After 5 seconds without an update, the figures expire. If pressure is unknown, `headroom check` tells the agent to wait.

- **CPU alerts.** If a process uses at least 80% of one CPU core for 5 minutes, Headroom flags it in the menu bar and sends one notification. The panel lists up to 3 busy processes. The warning clears when the load falls or the process exits. CPU alerts never pause or stop a job.
- **Test browsers.** Headroom groups Chrome and Chromium sessions that use remote debugging and a temporary profile. Their helpers count toward the same total. This changes only how Headroom reports memory use.
- **Free memory.** The menu bar shows how much memory is free. Click the number to see which jobs, chats, apps, and projects use the most.
- **Starts jobs as memory becomes available.** If memory use spikes, Headroom delays new jobs and checks again. Work in progress keeps running.
- **Runs batches at peak speed (`headroom run`):** Learns each job's peak memory, CPU cores, and fastest batch size—because running 2 or 3 renders at once often finishes faster than 8 fighting over the chip.
- **Closes finished Claude chats:** Closes idle Claude desktop chats 30 minutes after they finish (and only when nothing they started is still running). Clicking a closed chat in Claude reopens it with its full history in ~1.5 s. Terminal chats are never closed.
- **Cleans up leftovers:** Stops orphaned dev servers and test browsers whose terminal or session closed—with one click in the panel, via `headroom clean`, or automatically when memory gets tight.
- **Keeps your disk from filling up (`headroom disk`):** Deduplicates identical files across agent git worktrees using APFS clones, shares `node_modules` for new worktrees in seconds, and trims package caches—without deleting your files.
- **Agent warnings.** Headroom warns about low memory, low disk space, and commands that previously used a lot of memory. It also reminds agents to run one browser benchmark or Playwright worker at a time.

---

## Run a batch

Pipe one command per line into `headroom run`:

```sh
printf '%s\n' 'encode a.mov' 'encode b.mov' 'encode c.mov' 'encode d.mov' | headroom run
```

Real output on the second run (on the first run, Headroom runs 1 job to measure its size):

```text
headroom: 4 jobs (encode). Learned: 411 MB, 0.9 cores, 2s each. Plan: 1 at a time, about 10s.
headroom: trying 2 at a time to see if it's faster than 1
headroom: [1/4] started (1 running)
headroom: [2/4] started (2 running)
headroom: [1/4] done in 2s, peak 411 MB
headroom: [2/4] done in 2s, peak 411 MB
headroom: [3/4] started (1 running)
headroom: [4/4] started (2 running)
headroom: [3/4] done in 4s, peak 411 MB
headroom: [4/4] done in 3s, peak 411 MB
headroom: finished 4 of 4 in 9s, 0 failed. Logs: ~/Library/Logs/Headroom/runs/...
```

| Flag | What it does |
| :--- | :--- |
| `-j N` | Cap batch concurrency at `N` (1 or more) |
| `--timeout S` | Stop a hung job (and everything it started) after `S` seconds |
| `--expect FILE` | Require a new or updated file. For several jobs, use `--expect 'result-{job}.json'` for result-1.json, result-2.json, and so on. |
| `--label NAME` | Name the batch in the menu bar panel and logs |
| `-- cmd ...` | Run a single command once memory fits |

Headroom reserves 16 MiB for a new short check like `git status` and at least 256 MiB for other new jobs. Across batches, it measures one unfamiliar job at a time. Jobs with known sizes can still run together. To see the measurements, run `headroom learned`.

Jobs run without a terminal, so prompts fail fast. Headroom keeps each job’s log for 14 days.

---

## The `headroom` command

Lives at `/Applications/Headroom.app/Contents/Resources/bin/headroom`.

| Command | What it does |
| :--- | :--- |
| `headroom` | Free memory, pressure, biggest projects/apps, and disk summary |
| `headroom run` | Run commands from stdin at the fastest batch size that fits |
| `headroom check <GB>` | Exit 1 if less than `<GB>` is free or memory is under pressure |
| `headroom leftovers` | List orphaned processes and why each counts as a leftover |
| `headroom clean [--all]` | Stop leftovers in the current project (`--all` for everywhere) |
| `headroom stop <pid>` | Stop one leftover and its entire child process tree |
| `headroom chats [--close]` | Show Claude chats, active Antigravity chats, and shared Codex memory. `--close` closes only finished Claude chats. |
| `headroom disk` | Free disk space, APFS clone savings, and biggest repos (`share`, `adopt`, `trim`, `watch`, `install`) |
| `headroom learned` | Peak memory, CPU cores, and speed per batch size for each learned job |
| `headroom history [hours]` | Show peak CPU use, test browser memory, swap writes, and disk activity. The default is 3 hours. |
| `headroom report` | Memory held by Codex helpers Headroom closed in the last 24 hours, memory spikes, and swap writes |
| `headroom govern [--watch]` | Run the governor in a terminal (`--watch` logs without holding; `--scope <pid>` limits to one tree) |
| `headroom hook install` | Add warnings for detected agents. Use `uninstall` to remove them or add `--codex` to change Codex alone. |
| `--json` | Machine-readable output for `status`, `history`, `leftovers`, `chats`, and `disk status` |

---

## Performance history

Run `headroom history 24` for the past day. Add `--json` to see individual samples. The menu bar app samples about every 20 seconds. Headroom skips comparisons across gaps longer than 65 seconds.

CPU use for the whole Mac tops out at 100%. For a process, 100% means one busy core. Headroom compares processes present in both samples, so it can miss short jobs and system services. Disk activity includes reads and writes. Logical writes include data that may stay in a cache.

Headroom stores process names locally. It leaves out command arguments, paths, and chat titles. The two performance logs in `~/Library/Logs/Headroom` use about 16 MiB combined at most.

## Disk

Headroom checks new worktrees right away. It schedules a full scan every 6 hours. A new worktree can trigger that scan up to 10 minutes early. [See how disk sharing works](DESIGN.md).

When free space drops below 10 GB or 5% of the disk, whichever is larger, the first agent to check gets a warning. Other agents stay quiet until free space falls below half or a quarter of that limit. Once space recovers to 1 GB above the limit, the next shortage gets a fresh warning.

Separate Git worktrees can contain gigabytes of identical files and dependencies. On one Mac, 145 worktrees held **109 GB**, almost all of it identical to the main checkout.

Headroom keeps your files and worktrees intact. To preview disk savings, run `headroom disk share --dry-run`.

```sh
headroom disk install            # runs every 6 hours and when a new worktree appears
headroom disk watch ~/code       # add a folder of repos (default: ~/Projects)
headroom disk                    # free space, clone savings, and biggest repos
headroom disk share --dry-run    # preview what can be shared; changes nothing
```

- **APFS clones for identical files:** Byte-for-byte matches are stored once on disk while keeping separate paths, timestamps, and permissions. An edit affects only that copy.
- **Instant shared `node_modules`:** New worktrees with matching lockfiles get a cloned `node_modules` in seconds (~0 bytes) instead of a fresh 1 GB install.
- **Weekly cache trims:** Runs each tool's own cleanup (`pnpm store prune`, `uv cache prune`, `npm cache verify`, `brew cleanup`).
- **Strict guardrails:** Never deletes a worktree, branch, or user file; never touches `.git`, open files, hard links, files under 64 KB, files modified in the last 24 hours, or anything outside watched folders.

---

## Safety guarantees

Headroom is designed to be boringly safe to leave running all day:

- **Queue heavy jobs.** Even the only job in a batch can wait up to 10 minutes for memory if it usually needs at least 150 MB. In parallel batches, short checks can start while a heavy job waits. Use `-j 1` to keep the original order.
- **Keep active work running.** Headroom leaves agents and their direct tool calls alone. To limit how many agents start together, launch them with `headroom run`. Jobs have no time limit unless you set `--timeout`.
- **Never leaves anything frozen.** Quitting, toggling watch-only mode, or a crash releases every waiting job immediately (and quitting warns you first if jobs are queued).
- **Never closes an active chat.** Only Claude desktop chats quiet for 30+ minutes with zero running child processes.
- **Never touches your apps or other users' processes.** No `sudo`, no kernel extensions, no network traffic.
- **Watch only.** Turn off **Queue extra jobs** in Settings. The menu bar app lets jobs start and logs which ones would have waited in `~/Library/Logs/Headroom.log` (up to 8 MB).

---

## Proof & benchmarks

When a batch command runs several programs, Headroom learns their combined memory use separately. It still checks each known program’s estimate. [See the attribution test and legacy profile behavior](bench/monitor.md#compound-command-attribution).

For [watcher CPU measurements and recovery checks](bench/monitor.md), use `python3 bench/monitor.py /path/to/baseline .`. The comparison runs in private state and removes priority changes from both test builds.

To compare two release builds, run [the wait test](bench/prove-waits.py) with the older one first.

```sh
python3 bench/prove-waits.py /path/to/old/headroom .build/release/headroom
python3 bench/prove-waits.py --overlap /path/to/old/headroom .build/release/headroom
```

The first test gives both builds the same 2 GB memory estimates. For 2 seconds, it tells Headroom that only 1.25 GB is free without filling RAM. It times a memory check and 2 short Python scripts. A fourth job, a named script with a 2 GB estimate, should still wait. The test runs each case 3 times and counts swap writes across the Mac for 3 seconds per run.

`--overlap` measures how much memory two 160 MB tasks use together and how long a small file check waits. Both tasks allocate real memory. The test simulates a memory reservation for 1.25 seconds and reports the median peak memory use and check time across 3 runs per build.

`bench/prove.sh` verifies every core claim safely on your own Mac (in an isolated temp state folder, with a 1 GB swap watchdog).

<details>
<summary><strong>See all 12 verified checks (16 GB M4 MacBook Air)</strong></summary>

| Check | Result |
| :--- | :--- |
| 1. `headroom run` avoids swap | 16 jobs of 1.4 GB read only 69 and 54 pages back from disk (out of 90,432 per job) |
| 2. Learns job memory | Planned 1,434 MB per job; true peak was 1,434 MB |
| 3. Stays within budget | Peaked at 2.8 GB under a 3.4 GB budget |
| 4. Two batches don't double-book | 8 of 8 jobs finished within the shared budget |
| 5. Finds fastest batch size | Picked 6 at a time (best of 1, 2, 3, 4, 6 measured 3x shuffled) |
| 6a. Active agents keep running | 4 test agents and 4 direct tool calls finished without a pause under a simulated 1 MB limit |
| 6b. Shell crowds judged by children | 16 `sh -c` copies finished; children peaked at 164 MB (allowed 315) |
| 6c. Tiny crowds barely notice | 24 tiny copies: 0.7 s with Headroom vs 0.9 s without |
| 6d. Lone jobs untouched | 50 MB job against a 1 MB limit: never paused |
| 6e. Watch mode holds nothing | 0 held; log recorded all 11 it would have held |
| 7. Crash recovery | After a hard kill, the next copy released all 9 waiting jobs |
| 8. Hook stays quiet until needed | Silent on normal commands and `node`; warns on a known 3 GB program |

Run the suite yourself:

```sh
swift build -c release
swiftc -O bench/hogjob.swift -o bench/hogjob
swiftc -O bench/cpujob.swift -o bench/cpujob
bench/prove.sh 6 8      # fast crowd + hook checks (~2 min, safe on a busy Mac)
bench/prove.sh          # full suite (~20 min)
```

</details>

<details>
<summary><strong>How it decides (memory math, crowds, learning, and overhead)</strong></summary>

- **Agent detection:** Tracks processes under Claude Code, Codex, Gemini CLI, Antigravity, Cursor's agent, and opencode—including backgrounded jobs (`&`, `nohup`) via process group. Apps you open yourself are always their own group leader and never match.
- **Truly free memory:** Counts free + purgeable + droppable file cache (speculative pages counted once, avoiding macOS's ~2 GB double-count). Plans into 80% of truly free memory, subtracts any newly compressed/swapped memory, and protects a reserve of 1 GB (or 1/16 of total RAM).
- **Worker estimates.** Headroom adds 20% to each measured peak. When memory pressure is normal, it can use a worker’s own history and the size of matching workers in the same group. This keeps a large server from making every small worker wait.
- **When jobs wait.** Headroom allows for memory growth before starting more copies. The copy that’s waited longest gets the first chance to start. A job growing by at least 256 MB per second triggers a warning across batches if it could fill the remaining space within 2 seconds.
- **What it learns:** Peak memory, CPU cores, duration, and throughput per batch size, stored locally in `~/Library/Application Support/Headroom/profiles.json` and `history.jsonl`.
- **Overhead:** ~0.5 ms CPU per check (10 Hz); ~3 ms per Claude Code hook call.

</details>

<details>
<summary><strong>Limits & FAQ</strong></summary>

- **macOS only** (Apple silicon tested).
- **Can't stop your own apps from swapping** if browsers and desktop apps alone fill RAM—`headroom report` shows how much came from apps vs agent work.
- **Memory estimates.** Headroom tracks how much memory each named Python script uses. It budgets at least 256 MB for a new Python one-liner or a script read from standard input. A large script won’t set the estimate for an unrelated one-liner.
- **Why not just buy more RAM?** More RAM helps until an agent spawns 16 jobs instead of 8. Headroom makes whatever RAM you have go further, for free.

</details>

---

## The menu bar panel

Click the number in the menu bar, then the memory bar to see what’s using memory and how much disk space your Mac is using as extra memory. The bar fills as memory frees up. When **Queue extra jobs** is on, the marker shows when new jobs may start to wait. They can wait sooner if macOS has to compress more data.

The menu bar, panel, and Settings use [Spears Sans](https://github.com/cameronspears/spears-sans). Each digit takes up the same space, so numbers stay aligned as they change. The panel follows your Mac’s appearance and Reduce Motion settings.

---

## Working on Headroom

```sh
swift build -c release                                                          # build app + CLI
./scripts/bundle.sh                                                             # package dist/Headroom.app
HEADROOM_STATE_DIR=$(mktemp -d) .build/release/headroom bench-tick              # benchmark one governor tick
.build/release/headroom bench-report                                            # benchmark one memory scan
dist/Headroom.app/Contents/MacOS/Headroom --hero --demo --snapshot out.png      # render README hero screenshot
```

## License

MIT. Bundled Spears Sans fonts are licensed under the SIL Open Font License 1.1 (`Sources/HeadroomBar/Resources/Fonts/OFL.txt`).
