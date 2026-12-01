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
# Usage: bench/prove.sh            All checks. About 20 minutes, and it works your Mac hard while it runs.
#        bench/prove.sh 6 8        Only the sections named (1 = memory checks 1-3, 4, 5, 6 = watcher checks 6-7, 8).
set -u
cd "$(dirname "$0")/.."
ROOT=$PWD
H=$ROOT/.build/release/headroom
[ -x "$H" ] && [ -x bench/hogjob ] && [ -x bench/cpujob ] || {
    echo "Build first: swift build -c release && swiftc -O bench/hogjob.swift -o bench/hogjob && swiftc -O bench/cpujob.swift -o bench/cpujob"; exit 2; }

export HEADROOM_STATE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/headroom-proof.XXXXXX")
T=$HEADROOM_STATE_DIR
cp bench/hogjob "$T/proofjob"; cp bench/hogjob "$T/smalljob"; cp bench/cpujob "$T/tunejob"
GOVS=()
cleanup() {
    [ -f "$T/samplers" ] && kill $(cat "$T/samplers") 2>/dev/null
    for g in "${GOVS[@]:-}"; do [ -n "$g" ] && kill -TERM "$g" 2>/dev/null; done
    pkill -CONT -f "$T/" 2>/dev/null; pkill -f "$T/" 2>/dev/null
    rm -rf "$T"
}
trap cleanup EXIT INT TERM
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
if [ "$PRESSURE" != normal ] || [ "$KFREE" -lt 4096 ]; then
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
print(max(d, key=lambda k: int(k) / d[k]['seconds']) if d else 1)")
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
chosen = int(max(d, key=lambda k: int(k) / d[k]["seconds"])) if d else None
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
echo "6. Watcher safety"
start_batch() { # $1 = command, $2 = count: starts them all at once under one parent, prints the parent pid
    ( sleep 1; for i in $(seq "$2"); do $1 > /dev/null 2>&1 & done; wait ) > /dev/null 2>&1 & echo $!
}
govern() { "$H" govern "$@" > "$T/gov-$RANDOM.log" 2>&1 & echo $! >> "$T/samplers"; echo $!; }
wait_for() { while kill -0 "$1" 2>/dev/null; do sleep 0.5; done; }

# 6a. Watch mode never pauses anything.
P=$(start_batch "$T/proofjob $GB" 6); G=$(govern --watch --scope $P); mon=$(sample_paused proofjob "$T/p6a")
wait_for $P; kill $mon $G 2>/dev/null; read maxp _ < "$T/p6a"
[ "$maxp" -eq 0 ] && pass "6a watch mode: 0 jobs paused" || fail "6a watch mode: $maxp jobs were paused"

# 6b. Small jobs (under 256 MB) are never paused, even with full control on.
P=$(start_batch "$T/smalljob 0.1" 8); G=$(govern --scope $P); mon=$(sample_paused smalljob "$T/p6b")
wait_for $P; kill $mon $G 2>/dev/null; read maxp _ < "$T/p6b"
[ "$maxp" -eq 0 ] && pass "6b small jobs: 0 of 8 paused" || fail "6b small jobs: $maxp paused"

# 6d. A tiny job is never paused, even when its name once belonged to something huge. One program name
# covers very different work (node runs a 5 MB script one minute and an 865 MB build the next).
python3 - "$T" <<'PY'
import json, os, sys
p = os.path.join(sys.argv[1], "profiles.json")
d = json.load(open(p)) if os.path.exists(p) else {}
d["smalljob"] = {"peak": 2 << 30, "runs": 5}
json.dump(d, open(p, "w"))
PY
P=$(start_batch "$T/smalljob 0.05" 8); G=$(govern --scope $P); mon=$(sample_paused smalljob "$T/p6d")
wait_for $P; kill $mon $G 2>/dev/null; read maxp _ < "$T/p6d"
[ "$maxp" -eq 0 ] && pass "6d misleading history: 0 of 8 tiny jobs paused, although their name had a learned peak of 2 GB" \
                  || fail "6d misleading history: $maxp tiny jobs paused because their name once used 2 GB"

# 6c. Big jobs that don't fit Headroom's plan wait their turn, all finish without swapping, and none waits
# over 2 minutes. Judged by each job's own pages read back from disk, as in check 1.
# Big enough to be governed (over 256 MB), and never more in total than the safe ceiling.
BIGMB=$(( S > 400 ? S : 400 )); BIG=$(python3 -c "print($BIGMB / 1024)")
COUNT=$(( SAFE / BIGMB )); [ $COUNT -gt 12 ] && COUNT=12
guard() { wait_for "$1"; }   # the proof-wide watchdog is the safety net
rm -f "$T/cut" "$T"/w-*.txt
P=$( ( sleep 1; for i in $(seq $COUNT); do /usr/bin/time -l "$T/proofjob" "$BIG" > /dev/null 2> "$T/w-$i.txt" & done; wait ) > /dev/null 2>&1 & echo $! )
G=$(govern --scope $P); mon=$(sample_paused proofjob "$T/p6c"); sw=$(swap_mb); t0=$(now)
guard $P; kill $mon $G 2>/dev/null; read maxp longest < "$T/p6c"
secs=$(python3 -c "print(max(1, $(now) - $t0))"); rate=$(python3 -c "print(round(($(swap_mb) - $sw) / $secs * 60))")
finished=$(grep -l 'page faults' "$T"/w-*.txt 2>/dev/null | wc -l | tr -d ' ')
faults=$(cat "$T"/w-*.txt 2>/dev/null | awk '/page faults/{s+=$1} END{print s+0}')
limit=$(( BIGMB * 64 * COUNT / 50 ))   # 2% of all the jobs' pages
detail="$COUNT jobs needing $(( COUNT * BIGMB )) MB, Headroom plans into $PLAN MB. Up to $maxp waited at once; $finished finished in $(python3 -c "print(round($secs))")s; their own pages read back from disk: $faults (2% limit: $limit); whole Mac swap $rate MB/min; longest wait ${longest}s"
if [ $(( COUNT * BIGMB )) -le $(( PLAN + BIGMB )) ]; then skip "6c big jobs: not a real test, there was room for them all. $detail"
elif [ "$maxp" -eq 0 ]; then fail "6c big jobs: nothing was held back although they didn't fit. $detail"
elif [ "$finished" -eq "$COUNT" ] && [ "$faults" -le "$limit" ] && [ "$longest" -le 125 ]; then pass "6c big jobs: $detail"
else fail "6c big jobs: $detail"; fi

# 7. Crash recovery: kill the watcher hard while jobs wait; the next copy lets them go.
if false; then :; else
    P=$(start_batch "$T/proofjob $BIG" $COUNT); G=$(govern --scope $P)
    for _ in $(seq 40); do ps -axo stat=,command= | grep "$T/proofjob" | grep -q '^T' && break; sleep 0.25; done
    frozen=$(ps -axo stat=,command= | grep "$T/proofjob" | grep -c '^T')
    kill -9 $G; sleep 0.5
    G2=$(govern --watch --scope $P); sleep 2
    still=$(ps -axo stat=,command= | grep "$T/proofjob" | grep -c '^T')
    guard $P; kill $G2 2>/dev/null
    if [ "$frozen" -gt 0 ] && [ "$still" -eq 0 ]; then pass "7 crash recovery: $frozen paused jobs; after a hard crash the next copy released all of them"
    elif [ "$frozen" -eq 0 ]; then skip "7 crash recovery: nothing was paused to begin with (there was room for all $COUNT)"
    else fail "7 crash recovery: $still of $frozen still paused after restart"; fi
fi
echo
fi

# ---------------------------------------------------------------------------------------------
if want 8; then
echo "8. Hook"
hook() { printf '{"tool_input":{"command":%s}}' "$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1")" | "$H" hook; }
rm -f "$T/hook-warned"
python3 - "$T" <<'PY'
import json, os, sys
p = os.path.join(sys.argv[1], "profiles.json")
d = json.load(open(p)) if os.path.exists(p) else {}
d["node"] = {"peak": 900 << 20, "runs": 5}; d["bigrender"] = {"peak": 3 << 30, "runs": 5}
json.dump(d, open(p, "w"))
PY
plain=$(hook "ls -la"); par=$(hook "for f in a b c; do ./render \$f & done; wait"); viarun=$(hook "printf 'a\nb\n' | headroom run")
generic=$(hook "node build.js"); specific=$(hook "./bigrender scene.blend")
if [ -z "$plain" ] && [[ "$par" == *"run"* ]] && [ -z "$viarun" ] && [ -z "$generic" ] && [[ "$specific" == *"3.0 GB"* ]]; then
    pass "8 hook: silent on ordinary commands, on headroom run, and on 'node' despite node once using 900 MB; suggests headroom run for a parallel launch; warns about a program known to need 3 GB"
else fail "8 hook: plain='${plain:0:50}' parallel='${par:0:50}' via-run='${viarun:0:50}' generic='${generic:0:50}' specific='${specific:0:50}'"; fi
echo
fi

finish
echo "$PASS passed, $FAIL failed, $SKIP skipped."
[ $FAIL -eq 0 ]
