# Headroom

**Keep a 16 GB Mac out of swap while AI agents work.**

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/hero-dark.png">
    <img src="docs/hero-light.png" width="360" alt="Headroom's menu bar panel. 2.6 GB free, a memory map of apps, agent jobs, squeezed and free memory, one leftover holding 413 MB with a Stop leftovers button, and six blender jobs: 1 running, 5 waiting.">
  </picture>
</p>

You ask Claude to render a scene. It decides to start 8 Blender processes at once. Each wants 3 GB, your Mac has 16, and within seconds everything is swapping to disk. The cursor stutters, the renders crawl, and sometimes the whole machine locks up.

macOS isn't doing anything wrong. It shares memory fairly between every process, because it can't know which ones could have waited. Headroom does know: the jobs an agent starts are batch work. So it runs as many as truly fit and queues the rest, like a ride operator letting people on when there are seats.

## What it does

- **Shows what's really using memory.** One number for how much is truly free, and a map of your whole 16 GB: apps, agent jobs, squeezed and free. Memory is grouped by project and app, not as 40 rows called `node`.
- **Runs batches the smart way.** `headroom run` takes a list of commands and starts each one only when there's room. Nothing has to be paused, so nothing swaps.
- **Finds the fastest batch size.** It records how long jobs take at each batch size and picks the fastest. Running 8 renders at once is often slower than 2 or 3, even with memory to spare, because they fight over the chip.
- **Learns each kind of job.** After one run it knows Blender needs about 3 GB, so next time it lets in exactly as many as fit, before anything overshoots.
- **Catches what slips past.** Jobs an agent starts without `headroom run` are watched too. When they won't fit, the newest ones wait until there's room.
- **Tells the agent.** A Claude Code hook warns Claude before it launches something heavy: "Blender peaks at about 3 GB per process. About 2 can run at once right now."
- **Cleans up leftovers.** Dev servers and test browsers whose terminal or agent session is gone get stopped with one click, or automatically when memory gets tight.

## Status

Early, and honest about it. Seeing memory, cleaning up leftovers, `headroom run` and the hook are ready to use, and every claim has a passing check (see [proof](#proof)). **Pausing jobs that were started some other way is off by default:** Headroom starts in watch mode, where it decides and logs but never pauses anything. Turn on full control once its log looks right on your own work. The first live version paused small tools that Claude was waiting on, and a later log showed it would still have paused small tools whose names had a big past. Both are fixed: the watcher now judges only what a job is using right now (see [what it will never do](#what-it-will-never-do)). Watch mode is how you check that on your Mac before trusting it. Until then, use `headroom run` for heavy batches.

**Whether the watcher should pause anything at all is being decided by measurement.** For a week, Headroom records every swap episode, how each would-pause decision turned out, and how often the hook is followed. The rules were set before any data came in: pausing is removed if it would have made even one wrong call (a process that lived under 2 minutes or stayed under 512 MB), or handled fewer than 1 swap episode a day. Otherwise it's kept and switched on. `headroom report` shows the numbers and the verdict.

## Install

You need macOS 14 or later and Apple's command line tools (`xcode-select --install`).

```sh
git clone https://github.com/cameronspears/headroom.git
cd headroom
./scripts/install.sh
```

This builds Headroom, puts it in Applications, and sets it to start at login. If it ever crashes, macOS restarts it within seconds, so a paused job is never left frozen.

Then connect it to Claude Code:

```sh
/Applications/Headroom.app/Contents/Resources/bin/headroom hook install
```

This adds one entry to `~/.claude/settings.json` and keeps a backup of the original as `settings.json.before-headroom`. New Claude Code sessions pick it up.

Headroom isn't notarized by Apple yet, which is why you build it yourself instead of downloading it.

## Run a batch

Pipe one command per line into `headroom run`:

```sh
printf '%s\n' 'encode a.mov' 'encode b.mov' 'encode c.mov' 'encode d.mov' | headroom run
```

Real output, the second time it saw this job. The first time, it ran 1 to learn its size:

```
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

Each job's output goes to its own log file. The exit code is 0 only if every job succeeded. `-j 4` caps the batch size, `-- command` runs a single command once there's room, and Ctrl-C stops the batch and everything its jobs started. Several batches from different Claude sessions share memory fairly: each one publishes what it's about to use, so they don't double-book the same free memory.

The first time it sees a kind of job, it runs 1 to learn its size and how many cores it uses, then lets in as many as fit. After that, it starts from the fastest batch size it has measured. Once per batch it tries one more or one fewer, if the batch is big enough to tell, so it keeps improving. `headroom learned` shows what it knows:

```
411 MB, 1.0 cores, 3s  encode  (8 runs)
    1 at a time: 2s each · 2 at a time: 3s each (fastest)
```

Here 2 at a time wins: each job takes a little longer, but two finish together.

The Claude Code hook tells Claude about `headroom run` whenever it's about to start several jobs in parallel.

## Try it in watch mode first

Out of the box, Headroom only watches. Every decision goes to `~/Library/Logs/Headroom.log`:

```
2026-12-01T03:48:31Z Would pause blender (303 MB) — waiting to see how much memory the first one needs
2026-12-01T03:48:35Z Learned: blender needs about 1.2 GB
```

When the decisions look right for your work, open **Settings…** from the panel and turn on **Hold back agent jobs**.

## The `headroom` command

For terminals, scripts and agents. It lives at `/Applications/Headroom.app/Contents/Resources/bin/headroom`.

| Command | What it does |
|---|---|
| `headroom` | Free memory, pressure, and the biggest projects and apps |
| `headroom leftovers` | Leftovers, and why each one counts as one |
| `headroom stop <pid>` | Stop one leftover and everything it started |
| `headroom clean` | Stop every leftover |
| `headroom run` | Run commands from stdin (one per line) as many at a time as fit, at the fastest batch size. `-j N` caps it, `-- cmd` runs one command |
| `headroom check 3` | Exit with 1 if less than 3 GB is free or memory is under pressure. Put it before a heavy build |
| `headroom report` | The measurement that decides whether the watcher should ever pause anything: swap episodes, how each would-pause turned out, how often the hook speaks and is followed, and the verdict |
| `headroom learned` | Peak memory, CPU cores, run time and speed at each batch size, for each kind of job |
| `headroom govern` | Run the governor in a terminal instead of the app (`--watch` to only log, `--scope <pid>` for one process tree) |
| `headroom hook install` | Connect to Claude Code (`uninstall` to remove) |
| `--json` | Machine-readable output |

## How it decides

**Which processes are agent work.** Anything below Claude Code (or Codex, Gemini CLI, Cursor's agent, or opencode) in the process tree. Jobs an agent starts in the background with `&` or `nohup` lose their parent almost at once. Headroom still catches them, because they keep the process group of the shell that started them. Apps you open yourself are always their own group leader, so they never match.

**How much memory is free.** Headroom counts memory that's truly free or instantly droppable: free pages, speculative and purgeable pages, and file cache. macOS's own figure is more optimistic, because it assumes it can squeeze other apps further. Headroom plans into 80% of the truly free memory, because using all of it still makes macOS push other apps into swap. It also subtracts any memory macOS has squeezed out of other apps since a batch began, since that memory appeared by pushing someone else out. A reserve of 1 GB (or a sixteenth of your memory, if that's more) is never planned into.

**`headroom run`: jobs start only when they fit.** It knows the exact command, so it can trust what it learned last time: if a job needs 3 GB and 3 GB isn't there, the job doesn't start yet. The first time it sees a job, it runs 1 to learn its size. It also learns how many cores each job uses and how fast each batch size finishes.

**The watcher: what it does with jobs started some other way.** It judges only what each job is using right now, never what its name has used before. One program name covers very different work: `node` runs a 5 MB script one minute and an 865 MB build the next. So a past peak can't tell it whether this copy is big.
1. **Copies are measured first.** When several copies of a program grow at once, any later copy that passes 256 MB waits until the first one shows how big it gets. Then as many as fit are let in.
2. **The swap brake.** If memory won't fit what's growing, or the kernel starts writing pages to swap, it pauses the newest big job that's still growing, and waits a few seconds before resuming anything.

Pausing uses `SIGSTOP`, and resuming uses `SIGCONT`. Resuming happens oldest first, so jobs that have waited longest go next.

**What it learns.** Peak memory, CPU cores, run time, and seconds per job at each batch size, for each kind of job (the program, plus the script name for interpreters like `node` or `python`). It keeps the largest peak it has ever seen, so a run that was cut short can't teach it a job is small. It's stored in `~/Library/Application Support/Headroom/profiles.json`, with a history of every heavy job in `history.jsonl`. Nothing leaves your Mac.

**What it costs.** One check takes about 0.6 ms of CPU, 10 times a second. The whole app uses about 1% of one core and 30 MB of memory.

## What it will never do

- **Pause anything small.** Only jobs using 256 MB or more right now can wait, whatever their name has used before. Claude waits on small tools and hooks, and freezing one stalls a whole session.
- **Make anything wait more than 2 minutes.** After that, it's let back in regardless.
- **Hold back a big job that's running alone.** One is always allowed to run.
- **Leave anything frozen.** Quitting, turning off full control, or a crash releases every waiting job. On restart, Headroom releases anything a crashed copy left paused. If jobs are waiting when you choose Quit, it asks first, because releasing them all at once can itself cause swapping.
- **Touch apps you opened, or other users' processes.** No admin rights, no kernel extensions.

## Proof

`bench/prove.sh` checks every claim above with a pass or fail, on your own Mac. It's safe by design: it never deliberately overloads memory, every test is sized so it would still fit even if Headroom did nothing, it won't start on a busy Mac, and a watchdog stops everything if 1 GB gets written to swap. It runs in a private folder, so it never touches what Headroom has learned about your real work.

Results on a 16 GB M4 MacBook Air with several other agent sessions running:

| Check | Result |
|---|---|
| 1. `headroom run` doesn't swap | 16 jobs of 1.4 GB: they read 69 and 54 pages back from disk, out of 90,432 per job |
| 2. It learns job sizes | Planned 1,434 MB per job; the true peak was 1,434 MB |
| 3. It stays within its budget | Peaked at 2.8 GB, under the 3.4 GB allowed |
| 4. Two batches don't double-book | 8 of 8 jobs finished within the shared budget |
| 5. It finds the fastest batch size | Chose 6 at a time, the best of 1, 2, 3, 4 and 6 measured 3 times each in shuffled order |
| 6a. Watch mode pauses nothing | 0 paused |
| 6b. Small jobs are never paused | 0 of 8 paused |
| 6d. Even with a misleading history | 0 of 8 tiny jobs paused, although their name had a learned peak of 2 GB |
| 6c. Big jobs that don't fit wait | 8 jobs needing 8.4 GB with 4.4 GB to plan into: up to 3 waited, all finished, 8 pages read back, 0 MB swapped, longest wait 1 s |
| 7. A crash never leaves jobs frozen | After a hard crash, the next copy released every waiting job |
| 8. The hook speaks only when it matters | Silent on ordinary commands, and on `node` although node once used 900 MB; advice on parallel launches; warns about a program known to need 3 GB |

For comparison, starting the same 8 jobs of check 1 all at once pushed the Mac's swap to about 25 GB a minute within seconds. The proof no longer does that, because doing it repeatedly crashed the test Mac.

```sh
swift build -c release
swiftc -O bench/hogjob.swift -o bench/hogjob
swiftc -O bench/cpujob.swift -o bench/cpujob
bench/prove.sh          # all checks, about 20 minutes
bench/prove.sh 6 8      # only some sections
```

On a quiet Mac, some checks report SKIP: when there's room for everything, there's nothing for Headroom to hold back, and the proof says so instead of passing.

## Limits

- **macOS only,** Apple silicon tested.
- **It can't make one job faster.** It stops jobs fighting each other. The win is that work finishes instead of thrashing.
- **A waiting job can outlast a foreground command's timeout.** The hook tells Claude to run long jobs in the background for that reason.
- **One program counts as one kind of job,** whatever its inputs. A small render and a huge render of the same program share what Headroom learns, and it keeps the largest size it has seen. That errs on the side of caution: the small one may run fewer at a time than it could.
- **Speed tuning needs a Mac with spare cores.** When other work already uses every core, there's no faster batch size to find. On a test Mac that was fully busy, 6 Blender renders took the same time however they were scheduled.
- **Agents are recognised by name.** Claude Code, Codex, Gemini CLI, Cursor's agent and opencode for now. Others need one line in `Governor.swift`.

## Questions

**Why not just buy more memory?** That helps until the agent starts 16 jobs instead of 8. Headroom makes whatever memory you have go further, and it's free.

**Does it need admin rights?** No. It only pauses processes that belong to you.

**Does it send data anywhere?** No. There's no network code in it.

## Working on Headroom

```sh
swift build -c release                        # builds the app and the command
.build/release/headroom bench-tick            # cost of one governor check
.build/release/headroom bench-report          # cost of one full memory scan
dist/Headroom.app/Contents/MacOS/Headroom --hero --snapshot out.png   # draw the panel to an image
```

The design follows a written set of rules: colour roles in light and dark (`Sources/HeadroomBar/Theme.swift`), every text and mark pair passing WCAG contrast in both themes, status shown with a word and an icon shape as well as colour, and nothing smaller than 12 pt.

## License

MIT
