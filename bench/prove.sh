#!/bin/bash
# Empirical proof that Headroom does what the README says: one pass/fail check per claim.
#
# Runs in a private state folder (HEADROOM_STATE_DIR), so it never touches what Headroom has learned
# about your real work, and never conflicts with the Headroom app. Test sizes come from how much
# memory is free when it starts, so the checks mean the same thing on a busy or a quiet Mac.
# Swap is scored per job (pages each job had to read back from disk), so other apps' swapping
# can't make Headroom look better or worse than it is.
#
# Safe by design: it never deliberately overloads the Mac. Every test is sized so that even if
# Headroom failed completely and ran everything at once, it would still fit in what macOS can free.
# It refuses to start on a busy Mac, and a watchdog stops everything if 1 GB gets written to swap.
#
# Usage: KEEP=1 bench/prove.sh 6   Keeps the watcher logs and state folder afterwards, to see why a check failed.
#        bench/prove.sh            All checks. About 20 minutes, and it works your Mac hard while it runs.
#        bench/prove.sh 6 8        Only the sections named (1 = memory checks 1-3, 4, 5, 6 = crowd checks 6a-6f and 7, 8).
#                                  Section 6 takes about 2 minutes and is safe on a busy Mac.
set -u
cd "$(dirname "$0")/.."
ROOT=$PWD
H=$ROOT/.build/release/headroom
[ -x "$H" ] && [ -x bench/hogjob ] && [ -x bench/cpujob ] || {
    echo "Build first: swift build -c release && swiftc -O bench/hogjob.swift -o bench/hogjob && swiftc -O bench/cpujob.swift -o bench/cpujob"; exit 2; }

export HEADROOM_STATE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/headroom-proof.XXXXXX")
T=$HEADROOM_STATE_DIR
cp bench/hogjob "$T/proofjob"; cp bench/hogjob "$T/smalljob"; cp bench/hogjob "$T/tool"; cp bench/cpujob "$T/tunejob"
mkdir -p "$T/agents"; cp bench/hogjob "$T/agents/claude"   # named like Claude, so Headroom treats it as an agent
GOVS=()
cleanup() {
    [ -d "$T" ] || return 0
    [ -f "$T/samplers" ] && kill $(cat "$T/samplers") 2>/dev/null
    for g in "${GOVS[@]:-}"; do [ -n "$g" ] && kill -TERM "$g" 2>/dev/null; done
    pkill -CONT -f "$T/" 2>/dev/null; pkill -f "$T/" 2>/dev/null
    [ -f "$T/aborted" ] && cat "$T/aborted"   # say why it stopped before the folder (and the reason) are gone
    if [ -n "${KEEP:-}" ]; then echo "Logs kept in $T"; else rm -rf "$T"; fi
}
# A stop (Ctrl-C, or the swap watchdog's kill) must end the run. Cleaning up and carrying on deleted the folder
# mid-run: later sections then failed on missing files, and the watchdog's reason was deleted unread.
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM
finish() { [ -f "$T/aborted" ] && cat "$T/aborted"; }

PASS=0; FAIL=0; SKIP=0
SECTIONS=" ${*:-1 4 5 6 8} "
want() { [[ "$SECTIONS" == *" $1 "* ]]; }
pass() { echo "PASS  $*"; PASS=$((PASS + 1)); }
fail() { echo "FAIL  $*"; FAIL=$((FAIL + 1)); }
skip() { echo "SKIP  $*"; SKIP=$((SKIP + 1)); }
kfree_mb() { "$H" status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["status"]["headroomBytes"] // 1048576)'; }
free_mb() { "$H" status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["status"]["availableBytes"] // 1048576)'; }
swap_mb() { vm_stat | awk '/Swapouts/{gsub(/\./,"",$2); print int($2*16/1024)}'; }
now() { python3 -c 'import time; print(time.time())'; }
RESERVE=1024

# Samples the combined resident memory of processes whose path contains $1, every 0.2 s, into $2 (max MB).
sample_rss() {
    local pat=$1 out=$2; echo 0 > "$out"
    ( while :; do
        mb=$(ps -axo rss=,comm= | awk -v p="$pat" 'index($2,p){s+=$1} END{print int(s/1024)}')
        [ "$mb" -gt "$(cat "$out")" ] && echo "$mb" > "$out"
        sleep 0.2
      done ) > /dev/null 2>&1 &
    echo $! >> "$T/samplers"; echo $!
}
# Samples paused (T state) processes whose command contains $1, every 0.5 s, into $2:
# "most paused at once" and "longest any one job stayed paused, in seconds".
sample_paused() {
    echo "0 0" > "$2"
    python3 - "$1" "$2" <<'PY' > /dev/null 2>&1 &
import os, subprocess, sys, time
pat, out = sys.argv[1], sys.argv[2]
since, best, longest = {}, 0, 0
while True:
    n, t = 0, time.time()
    for line in subprocess.run(["ps", "-axo", "pid=,stat=,command="], capture_output=True, text=True).stdout.splitlines():
        parts = line.split(None, 2)
        if len(parts) < 3 or pat not in parts[2]: continue
        if parts[1].startswith("T"):
            n += 1; since.setdefault(parts[0], t); longest = max(longest, int(t - since[parts[0]]))
        else:
            since.pop(parts[0], None)
    best = max(best, n)
    open(out + ".tmp", "w").write(f"{best} {longest}")
    os.replace(out + ".tmp", out)
    time.sleep(0.5)
PY
    echo $! >> "$T/samplers"; echo $!
}

echo "Headroom proof. Private state: $T"
FREE=$(free_mb); ROOM=$((FREE - RESERVE)); KFREE=$(kfree_mb)
PRESSURE=$("$H" status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["status"]["pressure"])')
# Sections 1, 4 and 5 use real free memory. Section 6 uses a pretend limit and tiny jobs, so it runs on a busy Mac too.
if { want 1 || want 4 || want 5; } && { [ "$PRESSURE" != normal ] || [ "$KFREE" -lt 4096 ]; }; then
    echo "Not running: your Mac is too busy to test safely (macOS says ${KFREE} MB can be freed, pressure ${PRESSURE})."
    echo "Close some apps or sessions and try again. It needs at least 4 GB that macOS can free."
    exit 3
fi
# The most any test may ask for at once, even if Headroom did nothing: 60% of what macOS can free.
SAFE=$(( KFREE * 6 / 10 ))
# What Headroom itself would plan into (same rule as Governor.plannable). Tests must ask for more than
# this, or there'd be nothing for Headroom to hold back.
PLAN=$(( FREE * 8 / 10 - RESERVE ))
S=$(( SAFE / 8 )); [ $S -gt 1500 ] && S=1500

# Watchdog: if 1 GB gets written to swap during the proof, stop every test process and give up.
SWAP0=$(swap_mb)
( while :; do
    if [ $(( $(swap_mb) - SWAP0 )) -gt 1024 ]; then
        echo "STOPPED: 1 GB was written to swap, so the proof stopped itself to protect your Mac." > "$T/aborted"
        pkill -CONT -f "$T/"; pkill -f "$T/"; kill $$; exit
    fi
    sleep 0.25
  done ) > /dev/null 2>&1 &
echo $! >> "$T/samplers"
GB=$(python3 -c "print(max($S, 100)/1024)")
echo "Truly free: ${FREE} MB. macOS can free: ${KFREE} MB. Most any test asks for: ${SAFE} MB. Headroom plans into: ${PLAN} MB. Job size: ${S} MB"
echo

# ---------------------------------------------------------------------------------------------
if want 1; then
echo "1-3. Memory: 8 jobs that need far more than is free"
    for i in 1 2 3 4 5 6 7 8; do echo "$T/proofjob $GB"; done > "$T/batch.txt"
    room1=$(( $(free_mb) - RESERVE ))
    sw=$(swap_mb); t0=$(now)
    rss=$(sample_rss proofjob "$T/rss1"); "$H" run < "$T/batch.txt" > "$T/run1.log" 2>&1; kill $rss
    sw1=$(( $(swap_mb) - sw )); t1=$(python3 -c "print(max(1, $(now) - $t0))")
    room2=$(( $(free_mb) - RESERVE ))
    sw=$(swap_mb); t0=$(now)
    rss=$(sample_rss proofjob "$T/rss2"); "$H" run < "$T/batch.txt" > "$T/run2.log" 2>&1; kill $rss
    sw2=$(( $(swap_mb) - sw )); t2=$(python3 -c "print(max(1, $(now) - $t0))")

    python3 - "$T" "$S" "$room1" "$room2" "$PLAN" "$sw1" "$t1" "$sw2" "$t2" <<'PY' > "$T/memory.txt"
import re, sys, glob
T, S, room1, room2, plan = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
sw1, secs1, sw2, secs2 = int(sys.argv[6]), float(sys.argv[7]), int(sys.argv[8]), float(sys.argv[9])
rate = lambda mb, s: round(mb / s * 60)
def runinfo(name):
    text = open(f"{T}/{name}").read()
    done = re.findall(r"done in (\S+), peak ([\d.]+) (MB|GB), (\d+) pages", text)
    peaks = [float(p) * (1024 if u == "GB" else 1) for _, p, u, _ in done]
    faults = sum(int(f) for *_, f in done)
    fin = re.search(r"finished (\d+) of (\d+) in (\S+)", text)
    learned = re.search(r"Learned: ([\d.]+) (MB|GB)", text)
    lp = float(learned.group(1)) * (1024 if learned.group(2) == "GB" else 1) if learned else None
    return len(done), faults, max(peaks or [0]), fin.group(3) if fin else "?", lp
n1, f1, p1, t1, _ = runinfo("run1.log")
n2, f2, p2, t2, learned = runinfo("run2.log")
rss1 = int(open(f"{T}/rss1").read()); rss2 = int(open(f"{T}/rss2").read())
pages_per_job = S * 64  # 16 KB pages
out = []
stressed = 8 * S > plan + S   # more than Headroom would plan into, so it has to hold some back
ok1 = n1 == 8 and n2 == 8 and f1 + f2 < pages_per_job * 0.02
verdict = ("PASS" if stressed else "SKIP") if ok1 else "FAIL"
out.append(verdict + f"  1 no swap: 8 jobs needing {8 * S} MB in all, more than the {plan} MB Headroom plans into. headroom run finished {n1}/8 and {n2}/8 in {t1} and {t2}; "
           f"its jobs read {f1} and {f2} pages back from disk (a job is {pages_per_job} pages). Whole Mac swap while it ran: {rate(sw1, secs1)} and {rate(sw2, secs2)} MB/min, including other apps."
           + ("" if stressed else " Not a real test: there was room for all 8 anyway."))
ok2 = learned is not None and p1 > 0 and abs(learned - p1) / p1 <= 0.10
out.append(("PASS" if ok2 else "FAIL") + f"  2 learning: second run planned with {learned and round(learned)} MB per job; true peak was {round(p1)} MB.")
allow1 = max(room1, 0) + S * 1.1; allow2 = max(room2, 0) + S * 1.1
ok3 = rss1 <= allow1 and rss2 <= allow2
out.append(("PASS" if ok3 else "FAIL") + f"  3 budget: batch memory peaked at {rss1} MB and {rss2} MB; allowed {round(allow1)} and {round(allow2)} MB "
           f"(room at start plus one job, which may always run alone).")
print("\n".join(out))
PY
    while read -r line; do
        verdict=${line%%  *}; rest=${line#*  }
        case $verdict in PASS) pass "$rest";; FAIL) fail "$rest";; SKIP) skip "$rest";; esac
    done < "$T/memory.txt"
    [ "$(grep -cE '^(PASS|FAIL|SKIP)' "$T/memory.txt")" -eq 3 ] || fail "1-3: the checks themselves crashed (see above), so nothing was proven"
fi
echo

# ---------------------------------------------------------------------------------------------
if want 4; then
echo "4. Two batches at once don't double-book memory"
ROOM=$(( $(free_mb) - RESERVE ))
    for i in 1 2 3 4; do echo "$T/proofjob $GB"; done > "$T/half.txt"
    rss=$(sample_rss proofjob "$T/rss4")
    "$H" run < "$T/half.txt" > "$T/a.log" 2>&1 & A=$!
    "$H" run < "$T/half.txt" > "$T/b.log" 2>&1 & B=$!
    wait $A $B; kill $rss
    peak=$(cat "$T/rss4"); allow=$(( ROOM + S * 22 / 10 ))
    done_n=$(cat "$T/a.log" "$T/b.log" | grep -c ' done in ')
    if [ "$done_n" -eq 8 ] && [ "$peak" -le "$allow" ]; then
        pass "4 shared: both batches finished ($done_n/8 jobs); combined memory peaked at $peak MB, allowed $allow MB (room plus one lone job per batch)"
    else
        fail "4 shared: $done_n/8 jobs finished; combined memory peaked at $peak MB, allowed $allow MB"
    fi
fi
echo

# ---------------------------------------------------------------------------------------------
if want 5; then
echo "5. Finds the fastest batch size (ground truth first)"
WORK=2000000000
for b in 1 2 3 4 5; do for i in $(seq 12); do echo "$T/tunejob 4 $WORK"; done | "$H" run > "$T/tune-$b.log" 2>&1; done
CHOSEN=$(python3 -c "
import json; d = json.load(open('$T/profiles.json')).get('tunejob', {}).get('speed', {})
r = {int(k): int(k) / v['seconds'] for k, v in d.items()}
print(min(k for k in r if r[k] >= 0.9 * max(r.values())) if d else 1)")
SIZES=$(printf '%s\n' 1 2 3 4 6 "$CHOSEN" | sort -un)
: > "$T/sweep.txt"
for round in 1 2 3; do
    for k in $(printf '%s\n' $SIZES | sort -R); do   # shuffled, so slow drift can't favour one size
        n=$(( k * 2 )); start=$(now)
        for i in $(seq $n); do echo "$T/tunejob 4 $WORK"; done | xargs -P $k -I{} sh -c '{}'
        echo "$k $(python3 -c "print($n / ($(now) - $start))")" >> "$T/sweep.txt"
    done
done
python3 - "$T" <<'PY' > "$T/tune.txt"
import json, statistics, sys
T = sys.argv[1]
rates = {}
for line in open(f"{T}/sweep.txt"):
    k, r = line.split(); rates.setdefault(int(k), []).append(float(r))
med = {k: statistics.median(v) for k, v in rates.items()}
best = max(med, key=med.get)
d = json.load(open(f"{T}/profiles.json")).get("tunejob", {}).get("speed", {})
rate = {int(k): int(k) / v["seconds"] for k, v in d.items()}  # same rule as Profiles.fastest: smallest within 10% of the fastest
chosen = min(k for k in rate if rate[k] >= 0.9 * max(rate.values())) if d else None
table = "  ".join(f"{k}: {med[k]:.2f} jobs/s (range {min(rates[k]):.2f}-{max(rates[k]):.2f})" for k in sorted(med))
if chosen is None: print(f"FAIL  5 tuning: learned nothing. Medians: {table}")
elif chosen not in med: print(f"SKIP  5 tuning: picked {chosen} at a time, which the sweep didn't measure. Medians: {table}")
elif med[chosen] >= 0.8 * med[best]:
    print(f"PASS  5 tuning: after 5 batches it picked {chosen} at a time: {med[chosen] / med[best]:.0%} of the best measured ({best}). Medians of 3 shuffled runs: {table}")
else:
    print(f"FAIL  5 tuning: picked {chosen} at a time: {med[chosen] / med[best]:.0%} of the best ({best}). Medians of 3 shuffled runs: {table}")
PY
while read -r line; do verdict=${line%%  *}; rest=${line#*  }
    case $verdict in PASS) pass "$rest";; FAIL) fail "$rest";; SKIP) skip "$rest";; esac
done < "$T/tune.txt"
grep -qE '^(PASS|FAIL|SKIP)' "$T/tune.txt" || fail "5: the check itself crashed, so nothing was proven"
echo
fi

# ---------------------------------------------------------------------------------------------
if want 6; then
echo "6. Crowds: many copies started at once"
# Every check here gives the watcher a pretend memory limit (HEADROOM_TEST_BUDGET_MB) and uses copies a
# few MB each, so it proves the same decisions a real 48-agent swarm gets without filling real memory.
# Even if Headroom did nothing at all, a whole crowd stays under 40% of what's truly free.
# A crowd waits for its watcher to say it's ready (up to 15 s), then a moment more. A fixed 1 s head start
# wasn't enough on a busy Mac: the watcher first saw copies already over 1 s old, which by design it never holds.
gov_ready() { local n=0; until grep -q "^Governing" "$T/gov-$1.log" 2>/dev/null || [ $n -ge 75 ]; do sleep 0.2; n=$((n + 1)); done; sleep 0.3; }
start_crowd() { # $1 = name (its watcher's log name; "-free" for none), $2 = count, rest = command. All start at once under one parent; prints its pid.
    local name=$1 n=$2; shift 2
    ( case $name in *-free) sleep 1;; *) gov_ready "$name";; esac
      now > "$T/start-$name"   # timings run from here, however long the watcher took to start
      for i in $(seq "$n"); do "$@" >> "$T/done-$name" 2>&1 & done; wait ) > /dev/null 2>&1 & echo $!
}
govern() { # $1 = budget MB, $2 = log name, rest = govern options
    local mb=$1 name=$2; shift 2
    HEADROOM_TEST_BUDGET_MB=$mb "$H" govern "$@" > "$T/gov-$name.log" 2>&1 & echo $! >> "$T/samplers"; echo $!
}
# Gives up after 5 minutes, so a copy left frozen fails its check instead of hanging the whole run.
wait_for() { local n=0; while kill -0 "$1" 2>/dev/null && [ $n -lt 1500 ]; do sleep 0.2; n=$((n + 1)); done; }
finished() { grep -c "job done" "$T/done-$1" 2>/dev/null || echo 0; }
# Watches processes whose path contains $1: most stopped at once, longest any stayed stopped (s), and the
# biggest any was (MB) at the moment it was first seen stopped: near zero means it was held at birth.
watch_stops() {
    echo "0 0 0" > "$2"
    python3 - "$1" "$2" <<'PY' > /dev/null 2>&1 &
import os, subprocess, sys, time
pat, out = sys.argv[1], sys.argv[2]
since, best, longest, at_stop = {}, 0, 0, 0
while True:
    n, t = 0, time.time()
    for line in subprocess.run(["ps", "-axo", "pid=,stat=,rss=,command="], capture_output=True, text=True).stdout.splitlines():
        parts = line.split(None, 3)
        if len(parts) < 4 or pat not in parts[3]: continue
        if parts[1].startswith("T"):
            n += 1
            if parts[0] not in since: since[parts[0]] = t; at_stop = max(at_stop, int(parts[2]) // 1024)
            longest = max(longest, int(t - since[parts[0]]))
        else: since.pop(parts[0], None)
    best = max(best, n)
    open(out + ".tmp", "w").write(f"{best} {longest} {at_stop}"); os.replace(out + ".tmp", out)
    time.sleep(0.2)
PY
    echo $! >> "$T/samplers"; echo $!
}
CROWD_MAX=$(( FREE * 4 / 10 )); [ $CROWD_MAX -gt 1200 ] && CROWD_MAX=1200
if [ $CROWD_MAX -lt 300 ]; then skip "6: under 750 MB truly free, too little to test even tiny crowds safely"; else
N=24
EACH=$(( CROWD_MAX / N ))                     # MB per copy if all ran at once
AG=$(python3 -c "print(round($EACH * 0.6 / 1024, 4))"); TL=$(python3 -c "print(round($EACH * 0.4 / 1024, 4))")
BUDGET=$(( EACH * 5 ))                        # room for about 4 copies, with the 20% margin Headroom adds
echo "Crowds of $N, about $EACH MB per copy, so $(( EACH * N )) MB if all ran at once. Pretend limit: $BUDGET MB."

# 6a. The swarm from the field: 24 agents start at once; each loads for a second, runs a compiler-like tool,
# then waits a moment. They must all finish, together never exceed the limit, and agents are only ever held
# at birth, never frozen mid-task.
t0=$(now); "$T/agents/claude" "$AG" 2 1 -- "$T/tool" "$TL" > /dev/null; ONE=$(python3 -c "print($(now) - $t0)")
rss=$(sample_rss "$T/" "$T/rss6a")
P=$(start_crowd 6a $N "$T/agents/claude" "$AG" 2 1 -- "$T/tool" "$TL"); G=$(govern $BUDGET 6a --scope $P)
mon=$(watch_stops "$T/agents/claude" "$T/s6a"); t0=$(now)
wait_for $P; secs=$(python3 -c "print(round($(now) - $(cat "$T/start-6a"), 1))"); kill $mon $rss $G 2>/dev/null
read maxp longest at_stop < "$T/s6a"; peak=$(cat "$T/rss6a"); done_n=$(finished 6a)
midtask=$(grep -c "Paused claude" "$T/gov-6a.log"); allow=$(( BUDGET + EACH * 13 / 10 ))
ideal=$(python3 -c "import math; print(round(math.ceil($N / max(1, $BUDGET // ($EACH * 6 // 5))) * $ONE, 1))")
detail="$done_n/$(( N * 2 )) agent+tool runs finished in ${secs}s (one alone takes $(python3 -c "print(round($ONE, 1))")s; perfect packing would take about ${ideal}s). Combined memory peaked at $peak MB, allowed $allow MB (limit plus one copy). Up to $maxp waited at once; biggest when held: $at_stop MB of $EACH; frozen mid-task: $midtask"
if [ "$done_n" -eq $(( N * 2 )) ] && [ "$peak" -le "$allow" ] && [ "$maxp" -gt 0 ] && [ "$midtask" -eq 0 ] && [ "$at_stop" -le $(( EACH / 3 + 2 )) ]; then
    pass "6a swarm: $detail"; else fail "6a swarm: $detail"; sed 's/^/      /' "$T/gov-6a.log" | head -15; fi

# 6b. A crowd of shells, each starting the real work (how xargs -P and parallel scripts look). The cost of a
# copy is its whole tree, so holding the shell holds the work.
MB6=$(python3 -c "print(round($EACH / 1024, 4))")
rss=$(sample_rss "$T/proofjob" "$T/rss6b")
P=$(start_crowd 6b 16 sh -c "$T/proofjob $MB6 1 0.3"); G=$(govern $BUDGET 6b --scope $P)
wait_for $P; kill $rss $G 2>/dev/null; peak=$(cat "$T/rss6b"); done_n=$(finished 6b); allow=$(( BUDGET + EACH * 13 / 10 ))
[ "$done_n" -eq 16 ] && [ "$peak" -le "$allow" ] \
    && pass "6b nested: 16/16 shells finished; their programs peaked at $peak MB together, allowed $allow MB" \
    || fail "6b nested: $done_n/16 finished; their programs peaked at $peak MB together, allowed $allow MB"

# 6c. A crowd of tiny jobs on a Mac with room barely notices Headroom.
t0=$(now); P=$(start_crowd 6c-free $N "$T/smalljob" 0.001 0.5); wait_for $P; free_t=$(python3 -c "print(round($(now) - $(cat "$T/start-6c-free"), 2))")
P=$(start_crowd 6c $N "$T/smalljob" 0.001 0.5); G=$(govern 2048 6c --scope $P); t0=$(now)
wait_for $P; gov_t=$(python3 -c "print(round($(now) - $(cat "$T/start-6c"), 2))"); kill $G 2>/dev/null
held=$(grep -c "Holding" "$T/gov-6c.log")
python3 -c "import sys; sys.exit(0 if $gov_t <= $free_t + 1.0 else 1)" \
    && pass "6c tiny crowd: $N copies took ${gov_t}s with Headroom, ${free_t}s without (allowed: 1s more); $held held briefly until the first showed its size" \
    || fail "6c tiny crowd: $N copies took ${gov_t}s with Headroom, ${free_t}s without; $held held"

# 6f. Once a kind of job is known to be tiny, its copies are never held, even with no room at all.
# Two waves under one watcher with a 1 MB limit: the first teaches it the size, the second must all start at once.
( gov_ready 6f; for i in $(seq 12); do "$T/smalljob" 0.001 0.5 & done; wait
  wc -l < "$T/gov-6f.log" > "$T/mark6f"; for i in $(seq 12); do "$T/smalljob" 0.001 0.5 >> "$T/done-6f" 2>&1 & done; wait ) > /dev/null 2>&1 &
P=$!; G=$(govern 1 6f --scope $P); wait_for $P; kill $G 2>/dev/null
late=$(tail -n +$(( $(cat "$T/mark6f") + 1 )) "$T/gov-6f.log" | grep -c "Holding"); done_n=$(finished 6f)
# One may still be caught in the instant before it becomes the program (it is still a copy of the shell then).
[ "$late" -le 1 ] && [ "$done_n" -eq 12 ] && pass "6f known-tiny jobs: $late of 12 held, with a 1 MB limit and no room (11 before the rule)" \
    || fail "6f known-tiny jobs: $late of 12 held ($done_n finished)"

# 6d. A lone job is never touched, however far over the limit it is.
P=$(start_crowd 6d 1 "$T/proofjob" "$MB6" 2); G=$(govern 1 6d --scope $P); mon=$(watch_stops "$T/proofjob" "$T/s6d")
wait_for $P; kill $mon $G 2>/dev/null; read maxp _ _ < "$T/s6d"
[ "$maxp" -eq 0 ] && pass "6d lone job: not paused, although it used $EACH MB against a 1 MB limit" || fail "6d lone job: paused"

# 6e. Watch mode holds nothing, even a crowd far over the limit.
P=$(start_crowd 6e 12 "$T/smalljob" "$MB6" 1); G=$(govern 1 6e --watch --scope $P); mon=$(watch_stops "$T/smalljob" "$T/s6e")
wait_for $P; kill $mon $G 2>/dev/null; read maxp _ _ < "$T/s6e"; would=$(grep -c "Would hold" "$T/gov-6e.log")
[ "$maxp" -eq 0 ] && [ "$would" -gt 0 ] && pass "6e watch mode: 0 held; the log shows $would it would have held" \
    || fail "6e watch mode: $maxp held, $would logged"

# 7. Crash recovery: kill the watcher hard while copies wait; the next copy lets them go.
P=$(start_crowd 7 12 "$T/smalljob" "$MB6" 3); G=$(govern 1 7 --scope $P)
for _ in $(seq 40); do ps -axo stat=,command= | grep "$T/smalljob" | grep -q '^T' && break; sleep 0.25; done
frozen=$(ps -axo stat=,command= | grep "$T/smalljob" | grep -c '^T')
kill -9 $G; sleep 0.5
G2=$(govern 4096 7b --watch --scope $P); gov_ready 7b
still=$(ps -axo stat=,command= | grep "$T/smalljob" | grep -c '^T')
wait_for $P; kill $G2 2>/dev/null
if [ "$frozen" -gt 0 ] && [ "$still" -eq 0 ]; then pass "7 crash recovery: $frozen copies waiting; after a hard crash the next copy released all of them"
else fail "7 crash recovery: $frozen were waiting, $still still stopped after restart"; fi
fi
echo
fi

# ---------------------------------------------------------------------------------------------
if want 8; then
echo "8. Hook, and what headroom run says when a job can't run or hangs"
# A missing program is named in headroom's own words; a hang is stopped at its limit, with nothing left behind.
cd "$T" && out=$(echo 'no-such-tool-xyz 1' | "$H" run 2>&1); cd "$ROOT"
echo "$out" | grep -q "didn't start: command not found" \
    && pass "8b missing command: said so plainly instead of only 'exit 127'" || fail "8b missing command: $(echo "$out" | grep -a '\[1/1\]' | tail -1)"
t0=$(now); cd "$T" && out=$("$H" run --timeout 2 -- "sh -c 'trap \"\" TERM; sleep 9876'" 2>&1); cd "$ROOT"; took=$(python3 -c "print(round($(now) - $t0))")
left=$(pgrep -f "sleep 9876" | wc -l | tr -d ' '); pkill -f "sleep 9876"
echo "$out" | grep -q "stopped after" && [ "$left" = 0 ] && [ "$took" -lt 15 ] \
    && pass "8c hang: stopped ${took}s in, past its 2s limit, though it ignored the polite stop; nothing left running" \
    || fail "8c hang: took ${took}s, $left left running"
# A job that exits 0 without writing its results file isn't trusted; one that writes it is.
touch -t 202601010000 "$T/results.json"
cd "$T" && stale=$("$H" run --expect "$T/results.json" -- true 2>&1); fresh=$("$H" run --expect "$T/results.json" -- "echo ok > results.json" 2>&1); cd "$ROOT"
echo "$stale" | grep -q "didn't write" && echo "$fresh" | grep -q "1 of 1.*0 failed" \
    && pass "8d stale results: a job that left an old results file failed; one that wrote it passed" || fail "8d stale results: $(echo "$stale" | tail -1) / $(echo "$fresh" | tail -1)"
# Work done twice is found: the same command on the same code in two worktrees shares a key, an edit changes it,
# and reading the code never writes git's index (another agent's git may be waiting on its lock).
( cd "$T" && git init -q cv1 && cd cv1 && echo one > f && git add f && git -c user.name=p -c user.email=p@p commit -qm x && cd .. && git clone -q cv1 cv2 ) 
idx=$(stat -f %m "$T/cv2/.git/index"); big='python3 -c "b=bytearray(200<<20); b[::4096]=b\"x\"*len(b[::4096]); import time; time.sleep(1)"'
reps() { "$H" report | sed -n "s/^Repeats: \([0-9]*\) of.*/\1/p"; }; r0=$(reps)
for d in cv1 cv2 edit; do [ $d = edit ] && { echo two > "$T/cv2/f"; echo one > "$T/cv2/f"; echo new > "$T/cv2/ç.txt"; d=cv2; }; (cd "$T/$d" && "$H" run -- "$big" >/dev/null 2>&1); done
codes=$(grep -o '"code":"[0-9a-f]*"' "$T/history.jsonl" | tail -3 | cut -d'"' -f4 | tr '\n' ' ')
set -- $codes
[ "$#" = 3 ] && [ "$1" = "$2" ] && [ "$2" != "$3" ] && [ "$idx" = "$(stat -f %m "$T/cv2/.git/index")" ] && [ "$(reps)" = "$(( ${r0:-0} + 1 ))" ] \
    && pass "8e repeats: same command on the same code in two worktrees counted as 1 repeat; a new file changed the key; git's index untouched" \
    || fail "8e repeats: codes='$codes' index $( [ "$idx" = "$(stat -f %m "$T/cv2/.git/index")" ] && echo untouched || echo WRITTEN ) repeats before ${r0:-0}, after $(reps), expected one more"
hook() { printf '{"tool_input":{"command":%s}}' "$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1")" | "$H" hook; }
rm -f "$T/hook-warned"
python3 - "$T" <<'PY'
import json, os, sys
p = os.path.join(sys.argv[1], "profiles.json")
d = json.load(open(p)) if os.path.exists(p) else {}
d["node"] = {"peak": 900 << 20, "runs": 5}; d["bigrender"] = {"peak": 3 << 30, "runs": 5}
d["-n"] = {"peak": 3 << 30, "runs": 5}  # a flag learned as a job name, before names were checked
json.dump(d, open(p, "w"))
PY
plain=$(hook "ls -la"); par=$(hook "for f in a b c; do ./render \$f & done; wait"); viarun=$(hook "printf 'a\nb\n' | headroom run")
generic=$(hook "node build.js"); specific=$(hook "./bigrender scene.blend"); flag=$(hook "sed -n 1,20p notes.txt")
said=$(hook "echo bigrender is done; grep bigrender notes.txt")   # named, but not run
if [ -z "$plain" ] && [ -z "$par" ] && [ -z "$viarun" ] && [ -z "$generic" ] && [ -z "$flag" ] && [ -z "$said" ] && [[ "$specific" == *"3.0 GB"* ]]; then
    pass "8 hook: silent on ordinary commands, parallel launches (the watcher handles those), headroom run, 'sed -n' (though '-n' was once learned as a 3 GB job), 'node' despite node once using 900 MB, and a heavy program's name in an argument; warns about a program known to need 3 GB"
else fail "8 hook: plain='${plain:0:50}' parallel='${par:0:50}' via-run='${viarun:0:50}' generic='${generic:0:50}' flag='${flag:0:50}' named='${said:0:50}' specific='${specific:0:50}'"; fi
# Job names: wrappers and their flags are skipped, inline code is one kind of job, flags are never names.
names=$(for c in "nice -n 19 blender -b x.blend" "cd out && FOO=1 time -p ./bigrender a" "node -e 'console.log(1); x()'" \
    "python3 -m pytest -q" "xargs -P 8 -n 1 ffmpeg -i" "node -r ts-node/register build.ts" \
    "cargo build > out.log 2>&1" "while true; do pytest -x; done"; do "$H" bench-name "$c"; done | tr '\n' '|')
[ "$names" = "blender|bigrender|node -e|python pytest|ffmpeg|node build.ts|cargo|pytest|" ] \
    && pass "8f job names: nice -n 19 blender is blender, inline code is 'node -e', python -m pytest is pytest, redirections and loops see through" || fail "8f job names: $names"
echo
fi

finish
echo "$PASS passed, $FAIL failed, $SKIP skipped."
[ $FAIL -eq 0 ]
