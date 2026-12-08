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

- **Shows what's really using memory.** One number for how much is truly free, and a map of your whole 16 GB: apps, agent jobs, squeezed and free. Memory is grouped by project and app, not as 40 rows called `node`. Each Claude chat is listed by the name you gave it, with everything it started counted in, so you can see which chat to close.
- **Closes finished chats.** A Claude chat keeps about 200 MB after its work is done, and chats pile up: one 16 GB Mac had 31 finished chats holding 6.7 GB, idle for 11 to 27 hours. Headroom closes a chat 30 minutes after it finishes, if nothing it started is still running and no background agent of it has written anything in that time. The Claude app reopens it, history and all, the moment you click it. Chats in a terminal are never closed, since nothing would reopen them.
- **Runs batches the smart way.** `headroom run` takes a list of commands and starts each one only when there's room. Nothing has to be paused, so nothing swaps.
- **Finds the fastest batch size.** It records how long jobs take at each batch size and picks the fastest. Running 8 renders at once is often slower than 2 or 3, even with memory to spare, because they fight over the chip.
- **Learns each kind of job.** After one run it knows Blender needs about 3 GB, so next time it lets in exactly as many as fit, before anything overshoots.
- **Holds back crowds.** What fills a 16 GB Mac is rarely one huge job. It's a crowd: an agent starts 48 copies of Claude, 8 Blenders or a pool of test workers at once, each modest, together far more than fits. Headroom spots copies started together and lets each extra one start only when there's memory for it. The rest wait from birth, before they've taken anything.
- **Tells the agent.** A Claude Code hook warns Claude when memory is tight, or before it launches a program known to be heavy: "Blender peaks at about 3 GB per process. About 2 can run at once right now."
- **Keeps the disk from filling up.** Every agent works in its own copy of your repo, and those copies are mostly the same bytes. `headroom disk` stores identical files once, gives new worktrees a shared `node_modules`, and trims package caches. It never deletes your files. See [Disk](#disk).
- **Cleans up leftovers.** Dev servers and test browsers whose terminal or agent session is gone get stopped with one click, or automatically when memory gets tight. Automatic stops only take ones whose starter has closed and that have sat idle 10 minutes; one in a deleted folder whose starter is still open is listed for you to decide. Services launchd runs on purpose (launch agents, `brew services`) never count.

## Status

Early, and honest about it. Every claim below has a passing check (see [proof](#proof)), and crowd holding is on by default.

**How it got here, from measurement.** Headroom used to pause big jobs midway through when memory ran short. A day of logs on a 16 GB Mac with a dozen agent sessions showed that was the wrong idea: 89 of its 101 would-pause calls hit a tool or quick task that Claude was waiting on, and the swapping it never touched came from crowds. One script started 48 copies of `claude -p`, each about 200 MB, and none was big enough to notice. So it was rebuilt around crowds: it never pauses a lone job, and holds extra copies of a crowd at birth.

**Whether that solved it is being measured.** Headroom records every stretch of swapping and how much memory belonged to agent work, Claude sessions, the Claude app and everything else when it began. The rules were set before the new data came in. After 7 days: solved if agent work was under 25% of memory when swapping began, swap written per day fell by at least 75%, and the safety net never paused a quick task by mistake. That last rule has already been decided: the safety net paused quick tasks 13 times in its first day, so it was removed. `headroom report` shows the numbers and the verdict.

**Next: work done twice.** The Mac's chip sat 94% idle over 3 days while jobs queued for memory, so the fastest job is one that doesn't run. Agents ran the TypeScript checker 2,235 times, often on worktrees with identical code. Headroom now records which exact code each heavy job ran on (the commit plus every uncommitted change, read without touching git's index), and `headroom report` counts the repeats. If repeats are common, the next step is replaying a stored result instead of running the job again, the way [Bazel's shared cache](https://bazel.build/remote/caching) does.

## Install

You need macOS 14 or later and Apple's command line tools (`xcode-select --install`).

```sh
git clone https://github.com/cameronspears/headroom.git
cd headroom
./scripts/install.sh
```

This builds Headroom, puts it in Applications, and sets it to start at login. If it ever crashes, macOS restarts it within seconds, so a paused job is never left frozen. Turning "Keep Headroom running" off in Settings quits it, after a warning if jobs are waiting; it can only be turned on from the Applications folder.

Then connect it to Claude Code:

```sh
/Applications/Headroom.app/Contents/Resources/bin/headroom hook install
```

This adds one entry to `~/.claude/settings.json` and keeps a backup of the original as `settings.json.before-headroom`. If the file can't be read or isn't valid JSON, it changes nothing and says so. New Claude Code sessions pick it up.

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

A job that runs 3 times longer than its kind usually takes (at least 2 minutes) is stopped, with everything it started, and the batch says so: a hung job can't keep an agent waiting forever. `--timeout 600` sets the limit yourself, and works on a Mac where GNU `timeout` doesn't exist. A command that can't start says "command not found" in Headroom's own output, not only in its log. `--expect results.json` fails a job that exits 0 without writing that file, so an old results file can't pass for a fresh one. Each job's output goes to its own log file, kept for 14 days. Jobs run without a terminal, so one that asks for input (an ssh passphrase, `sudo`) fails at once instead of waiting forever. The exit code is 0 only if every job succeeded, so a stopped batch never looks like a success. `-j 4` caps the batch size (1 or more), `-- command` runs a single command once there's room (`-- "make && make test"` as one shell line, or `-- program arg1 arg2` with each argument kept exactly), and Ctrl-C or closing the terminal stops the batch and everything its jobs started. A finished job's slot is refilled the moment it exits: 200 tiny jobs take about 0.1 s. Several batches from different Claude sessions share memory fairly: each one publishes what it's about to use, so they don't double-book the same free memory.

The first time it sees a kind of job, it runs 1 to learn its size and how many cores it uses, then lets in as many as fit. After that, it starts from the fastest batch size it has measured. Once per batch it tries one more or one fewer, if the batch is big enough to tell, so it keeps improving. `headroom learned` shows what it knows:

```
411 MB, 1.0 cores, 3s  encode  (8 runs)
    1 at a time: 2s each · 2 at a time: 3s each (fastest)
```

Here 2 at a time wins: each job takes a little longer, but two finish together.

## Watch it work

Every decision goes to `~/Library/Logs/Headroom.log`. Each log stops at 8 MB and starts over, keeping the one before as `Headroom.log.1`, so none grows without end:

```
2026-12-02T03:50:08Z Holding claude (5 MB) — waiting for room: 24 copies of claude started at once
2026-12-02T03:50:12Z Started claude — room for it now
```

To only watch, open **Settings…** from the panel and turn off **Hold back crowds**. It then logs what it would do and holds nothing.

## The `headroom` command

For terminals, scripts and agents. It lives at `/Applications/Headroom.app/Contents/Resources/bin/headroom`.

| Command | What it does |
|---|---|
| `headroom` | Free memory, pressure, and the biggest projects and apps |
| `headroom chats` | Every open Claude chat, what it holds, and which are finished. `--close` closes the finished ones now |
| `headroom leftovers` | Leftovers, and why each one counts as one |
| `headroom stop <pid>` | Stop one leftover and everything it started |
| `headroom clean` | Stop the leftovers of the project you're in (`--all` for every one) |
| `headroom run` | Run commands from stdin (one per line) as many at a time as fit, at the fastest batch size. `-j N` caps it, `--timeout S` stops a job after S seconds, `--expect FILE` fails a job that didn't write FILE, `--label NAME` names its logs, `-- cmd` runs one command. Unknown options are refused |
| `headroom check 3` | Exit with 1 if less than 3 GB is free or memory is under pressure. Put it before a heavy build |
| `headroom report` | Work done twice: heavy jobs that ran the same command on the exact same code as an earlier one, in any worktree. Then whether crowd holding solved swapping: swap episodes before and after, who was using memory when each began, how long held copies waited, and the verdict |
| `headroom learned` | Peak memory, CPU cores, run time and speed at each batch size, for each kind of job |
| `headroom disk` | Free disk space, what sharing saves, and the biggest repos. `share`, `adopt` and `trim` run one part now; `install` runs them on their own. See [Disk](#disk) |
| `headroom govern` | Run the governor in a terminal instead of the app (`--watch` to only log, `--scope <pid>` for one process tree) |
| `headroom hook install` | Connect to Claude Code (`uninstall` to remove) |
| `--json` | Machine-readable output, for `status`, `leftovers`, `chats` and `disk status` |

## Disk

Memory isn't the only thing a crowd of agents uses up. Each agent session gets its own worktree, a full copy of the repo, and often its own `node_modules` and build folders. On one Mac, 145 worktrees held about 109 GB, nearly all of it identical to the main checkout.

`headroom disk` fixes that without deleting anything:

- **Identical files are stored once.** It finds files that match byte for byte and swaps each copy for an APFS clone. Every file keeps its own path, dates, permissions and attributes. If one is edited later, macOS gives it its own copy again, and the others don't change.
- **New worktrees start shared.** When a worktree appears with no `node_modules`, it gets a clone of the main checkout's (or another worktree's), but only if their lockfiles match exactly. That takes about 0 bytes and a few seconds, where an install takes a gigabyte and minutes.
- **Package caches are trimmed weekly** with each tool's own command: `pnpm store prune`, `uv cache prune`, `npm cache verify`, `brew cleanup`. Only if less than 10% of the disk is free does it empty whole caches (npm, bun, pip, Go's build cache).
- **Agents are told when the disk is nearly full** (under 10 GB or 5% free), through the same Claude Code hook, at most once every 30 minutes.

```sh
headroom disk install            # every hour, and the moment a new worktree appears
headroom disk watch ~/code       # add a folder of repos (default: ~/Projects)
headroom disk                    # free space, what sharing saves, the biggest repos
headroom disk share --dry-run    # count what could be shared; changes nothing
```

It runs as its own short job at the lowest priority, apart from the memory watcher, and does nothing when there's nothing new. A second run skips files that already share storage without reading them.

What it will never do:

- **Delete a worktree, a branch or a file of yours.** Finished worktrees are removed in the Claude app, under Settings > System > Storage.
- **Replace a file without comparing every byte first,** or one that changed while it worked (its size, dates or permissions), or one a program has open.
- **Touch a file you don't own,** or one that is locked or has an access list.
- **Touch `.git`,** files changed in the last 24 hours, hard links, files under 64 KB, or anything outside the folders it watches.

`bench/prove-disk.sh` checks most of these on throwaway files: identical copies, open files, files one byte different, `.git`, recent changes, hard links and small files. Others' files, locked files and access lists are refused in the code but not yet in the proof.

## How it decides

**Which processes are agent work.** Anything below Claude Code (or Codex, Gemini CLI, Cursor's agent, or opencode) in the process tree, including agents that agents or scripts start, like `claude -p`. Your own sessions never count: each has a parent to itself (the Claude app gives every session its own wrapper, every terminal tab has its own shell), while a script's swarm is many agents under one parent. Jobs an agent starts in the background with `&` or `nohup` lose their parent almost at once. Headroom still catches them, because they keep the process group of the shell that started them. Apps you open yourself are always their own group leader, so they never match.

**How much memory is free.** Headroom counts memory that's truly free or instantly droppable: free pages, purgeable pages and file cache: Activity Monitor's free plus cached files, with speculative pages counted once (they were counted three times, about 2 GB too much). macOS's own figure is more optimistic, because it assumes it can squeeze other apps further. Headroom plans into 80% of the truly free memory, because using all of it still makes macOS push other apps into swap. It also subtracts any memory macOS has squeezed out of other apps since a batch began, since that memory appeared by pushing someone else out. A reserve of 1 GB (or a sixteenth of your memory, if that's more) is never planned into.

**`headroom run`: jobs start only when they fit.** It knows the exact command, so it can trust what it learned last time: if a job needs 3 GB and 3 GB isn't there, the job doesn't start yet. The first time it sees a job, it runs 1 to learn its size. It also learns how many cores each job uses and how fast each batch size finishes.

**The watcher: crowds.** A crowd is several copies of one program started by one parent: a script's 48 agents, `xargs -P`, a pool of workers. A copy's cost is its whole tree, so an agent counts together with the compiler it runs.
1. **Extra copies start only when they fit.** The first copy always runs. Each further copy starts if the memory it will need is free; otherwise it waits from birth, before it has taken anything, and starts oldest first as room appears. What a copy needs comes from copies of the same crowd that have settled or finished, plus a 20% margin. Until one has shown its size, each new copy counts as 256 MB. Copies already running keep their expected growth reserved.
2. **Tiny jobs are never held.** If copies of a kind of job have finished under 32 MB, time after time in the last hour (`git`, `tail`, a small script), new ones start at once. Holding them keeps nothing free and stalls whoever is waiting. Only finished copies count as proof: one still running may be about to grow.
3. **Every crowd keeps moving.** A crowd with nothing running always gets one copy back. Once a copy has waited 10 minutes, its crowd lets one more in each minute even if memory is short (not while the Mac is writing to swap), so a crowd beside a job that never ends, like a dev server, doesn't wait forever.
4. **A brake, not a safety net.** If the Mac starts writing to swap, no new copies start for a few seconds. Nothing already running is ever paused. There used to be a safety net that paused the newest growing copy when memory looked short. By the rule set before the data came in (one wrong pause and it goes), it was removed: 13 of its 14 pauses froze a compile or script an agent was waiting on, and none came within 2 minutes of the Mac swapping.

Holding uses `SIGSTOP` on the copy and anything it started, and starting uses `SIGCONT` on exactly those.

**What it learns.** Peak memory, CPU cores, run time, and seconds per job at each batch size, for each kind of job (the program, plus the script name for interpreters like `node` or `python`, and the subcommand for `git`, since a 2 MB `git status` and a 1.2 GB repack aren't the same job). Its size estimate works like a peak meter: a bigger run raises it at once, and each smaller run lowers it a tenth of the way. A run cut short can't teach it a job is small, and one rare 1.2 GB `git` repack no longer marks every git command as heavy. Jobs under 32 MB aren't saved to disk, except kinds that `headroom run` has timed at several batch sizes. The watcher still remembers the last hour of them in memory, so a new crowd of small jobs isn't mistaken for big ones and held. It's stored in `~/Library/Application Support/Headroom/profiles.json`, with a history of every heavy job in `history.jsonl`. Nothing leaves your Mac.

**What it costs.** One check takes about half a millisecond of CPU, 10 times a second. The Claude Code hook adds about 3 ms to each command an agent runs, most of it the cost of starting any program.

## What it will never do

- **Pause a lone job.** However big. Freezing work that's already running frees no memory; it only stalls whoever is waiting on it.
- **Hold your own sessions or their tool calls.** Claude waits on each tool call, so those are never part of a crowd.
- **Freeze an agent mid-task.** Agents in a crowd wait only at birth, before they've started talking to anyone.
- **Leave anything frozen.** Quitting, turning off crowd holding, or a crash releases every waiting job. On restart, Headroom releases anything a crashed copy left paused. If jobs are waiting when you choose Quit, it asks first, because releasing them all at once can itself cause swapping.
- **Close a chat that's working or still has something running.** Only chats whose last turn ended 30 minutes ago and whose transcript (subagents included) has been quiet as long, with no background task, watcher or dev server left under them, and only chats the Claude app can reopen.
- **Touch apps you opened, or other users' processes.** No admin rights, no kernel extensions.

## Proof

`bench/prove.sh` checks every claim above with a pass or fail, on your own Mac. It's safe by design: it never deliberately overloads memory, every test is sized so it would still fit even if Headroom did nothing, the batch checks won't start on a busy Mac, and a watchdog stops everything if 1 GB gets written to swap. The crowd checks give the watcher a pretend memory limit and use copies of a few dozen MB, so they prove the same decisions a real swarm gets, safely, even on a busy Mac. It runs in a private folder, so it never touches what Headroom has learned about your real work.

Results on a 16 GB M4 MacBook Air with several other agent sessions running:

| Check | Result |
|---|---|
| 1. `headroom run` doesn't swap | 16 jobs of 1.4 GB: they read 69 and 54 pages back from disk, out of 90,432 per job |
| 2. It learns job sizes | Planned 1,434 MB per job; the true peak was 1,434 MB |
| 3. It stays within its budget | Peaked at 2.8 GB, under the 3.4 GB allowed |
| 4. Two batches don't double-book | 8 of 8 jobs finished within the shared budget |
| 5. It finds the fastest batch size | Chose 6 at a time, the best of 1, 2, 3, 4 and 6 measured 3 times each in shuffled order |
| 6a. A swarm of 24 agents waits its turn | Each loads, runs a compiler-like tool, then waits. Limit 250 MB, 1,200 MB if all ran at once: all 48 runs finished, memory peaked at 297 MB (allowed 315), up to 23 waited, every one held at birth (9 MB at most), none frozen mid-task. 33 s, against about 22 s for perfect packing |
| 6b. Crowds of shells are judged by what they start | 16 `sh -c` copies: all finished, their programs peaked at 164 MB, allowed 315 |
| 6c. A tiny crowd barely notices | 24 tiny copies: 0.7 s with Headroom, 0.9 s without |
| 6d. A lone job is never touched | Not paused, although it used 50 MB against a 1 MB limit |
| 6e. Watch mode holds nothing | 0 held; the log shows the 11 it would have held |
| 7. A crash never leaves jobs frozen | After a hard crash, the next copy released all 9 waiting copies |
| 8. The hook speaks only when it matters | Silent on ordinary commands, parallel launches and `node` (although node once used 900 MB); warns about a program known to need 3 GB |

For comparison, starting the same 8 jobs of check 1 all at once pushed the Mac's swap to about 25 GB a minute within seconds. The proof no longer does that, because doing it repeatedly crashed the test Mac.

```sh
swift build -c release
swiftc -O bench/hogjob.swift -o bench/hogjob
swiftc -O bench/cpujob.swift -o bench/cpujob
bench/prove.sh          # all checks, about 20 minutes
bench/prove.sh 6 8      # only some sections; 6 (crowds) takes 2 minutes and is safe on a busy Mac
```

On a quiet Mac, some checks report SKIP: when there's room for everything, there's nothing for Headroom to hold back, and the proof says so instead of passing.

## Limits

- **macOS only,** Apple silicon tested.
- **It can't make one job faster.** It stops jobs fighting each other. The win is that work finishes instead of thrashing.
- **A waiting copy can outlast a foreground command's timeout.** A script with a short timeout per copy may see a held copy time out.
- **It can't stop your apps from swapping.** If the Claude app, open sessions and browsers alone fill memory, crowds wait, but those apps still swap. `headroom report` shows how much of each swap came from them.
- **A copy that stays small, then suddenly grows, can fool it once.** Its size is guessed from copies that look settled. If they all jump later, the copies already started overshoot; the next crowd of that kind uses the bigger size.
- **One program counts as one kind of job,** whatever its inputs. A small render and a huge render of the same program share what Headroom learns, and the estimate leans toward the largest recent size. That errs on the side of caution: the small one may run fewer at a time than it could.
- **Speed tuning needs a Mac with spare cores.** When other work already uses every core, there's no faster batch size to find. On a test Mac that was fully busy, 6 Blender renders took the same time however they were scheduled.
- **Agents are recognised by name.** Claude Code, Codex, Gemini CLI, Cursor's agent and opencode for now. Others need one line in `Governor.swift`.

## Questions

**Why not just buy more memory?** That helps until the agent starts 16 jobs instead of 8. Headroom makes whatever memory you have go further, and it's free.

**Does it need admin rights?** No. It only pauses processes that belong to you.

**Does it send data anywhere?** No. There's no network code in it.

## Working on Headroom

```sh
swift build -c release                        # builds the app and the command
scripts/bundle.sh                             # wraps them as dist/Headroom.app
HEADROOM_STATE_DIR=$(mktemp -d) .build/release/headroom bench-tick   # cost of one governor check (beside the running app)
.build/release/headroom bench-report          # cost of one full memory scan
dist/Headroom.app/Contents/MacOS/Headroom --hero --snapshot out.png   # draw the panel to an image (agent jobs show as standing by)
```

The design follows a written set of rules: colour roles in light and dark (`Sources/HeadroomBar/Theme.swift`), every text and mark pair passing WCAG contrast in both themes, status shown with a word and an icon shape as well as colour, and nothing smaller than 12 pt.

## License

MIT
