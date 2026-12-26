#!/bin/sh
# Proves `headroom disk` is safe, on throwaway files in a private folder. Never touches real projects.
# Usage: bench/prove-disk.sh   (after `swift build -c release`)
set -u
cd "$(dirname "$0")/.."
H="$PWD/.build/release/headroom"
T=$(mktemp -d "$HOME/.headroom-disk-proof.XXXXXX")   # in the home folder, so it's on the same APFS volume as real work
trap 'rm -rf "$T"' EXIT
export HEADROOM_STATE_DIR="$T/state"; mkdir -p "$T/state"
R="$T/projects/app"; W="$R/.claude/worktrees"
mkdir -p "$R/.git" "$W/one/sub" "$W/two" "$R/node_modules/pkg"
printf '{"roots":["%s"],"minBytes":65536,"quietHours":24}' "$T/projects" > "$T/state/disk.json"
fails=0
ok() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; fails=$((fails + 1)); fi; }
old() { touch -t 202601010000 "$@"; }
sum() { shasum -a 256 "$1" | cut -d' ' -f1; }
block() { "$H" disk block "$1"; }

dd if=/dev/urandom of="$R/big.bin" bs=1m count=8 2>/dev/null
cp "$R/big.bin" "$W/one/big.bin"; cp "$R/big.bin" "$W/two/renamed.bin"
cp "$R/big.bin" "$W/one/sub/almost.bin"; printf 'x' | dd of="$W/one/sub/almost.bin" bs=1 seek=5000000 conv=notrunc 2>/dev/null
cp "$R/big.bin" "$R/.git/object.bin"
cp "$R/big.bin" "$W/two/linked.bin"; ln "$W/two/linked.bin" "$W/two/linked2.bin"
head -c 1000 "$R/big.bin" > "$R/small.txt"; cp "$R/small.txt" "$W/one/small.txt"
chmod 640 "$W/one/big.bin"; xattr -w user.note mine "$W/one/big.bin"; xattr -w user.src theirs "$R/big.bin"
old "$R"/*.bin "$R/small.txt" "$W"/one/*.bin "$W/one/small.txt" "$W"/one/sub/*.bin "$W"/two/*.bin "$R/.git/object.bin"
touch -t 202602020000 "$W/one/big.bin"
cp "$R/big.bin" "$W/two/fresh.bin"   # changed just now: must be left alone
cp "$R/big.bin" "$W/two/open.bin"; old "$W/two/open.bin"   # held open by a program while sharing runs: must be left alone
born=$(stat -f %B "$W/one/big.bin")
want=$(sum "$R/big.bin"); almost=$(sum "$W/one/sub/almost.bin")
b_git=$(block "$R/.git/object.bin"); b_fresh=$(block "$W/two/fresh.bin"); b_link=$(block "$W/two/linked.bin"); b_almost=$(block "$W/one/sub/almost.bin"); b_open=$(block "$W/two/open.bin")

out=$("$H" disk share --dry-run | tail -1)
ok "dry run finds the 3 copies and changes nothing" 'echo "$out" | grep -q "^Dry run, nothing changed: 3 files" && [ "$(block "$W/one/big.bin")" != "$(block "$R/big.bin")" ]'
( exec 3>>"$W/two/open.bin"; exec sleep 30 ) & holder=$!; sleep 0.3
"$H" disk share >/dev/null
kill $holder 2>/dev/null; wait $holder 2>/dev/null
ok "identical copies now share storage" '[ "$(block "$W/one/big.bin")" = "$(block "$R/big.bin")" ] && [ "$(block "$W/two/renamed.bin")" = "$(block "$R/big.bin")" ]'
ok "every byte is the same as before" '[ "$(sum "$W/one/big.bin")" = "$want" ] && [ "$(sum "$W/two/renamed.bin")" = "$want" ] && [ "$(sum "$R/big.bin")" = "$want" ]'
ok "its own date, permissions and attributes are kept" '[ "$(stat -f "%Sm %Lp" -t %Y%m%d "$W/one/big.bin")" = "20260202 640" ] && [ "$(xattr -p user.note "$W/one/big.bin")" = mine ] && ! xattr -p user.src "$W/one/big.bin" 2>/dev/null'
ok "its creation date is kept" '[ "$(stat -f %B "$W/one/big.bin")" = "$born" ]'
ok "a file a program has open is left alone (its writes would go to a copy nobody sees)" '[ "$(block "$W/two/open.bin")" = "$b_open" ]'
ok "a file one byte different is untouched" '[ "$(sum "$W/one/sub/almost.bin")" = "$almost" ] && [ "$(block "$W/one/sub/almost.bin")" = "$b_almost" ]'
ok ".git is never touched" '[ "$(block "$R/.git/object.bin")" = "$b_git" ]'
ok "a file changed in the last day is left alone" '[ "$(block "$W/two/fresh.bin")" = "$b_fresh" ]'
ok "hard-linked files are left alone" '[ "$(block "$W/two/linked.bin")" = "$b_link" ] && [ "$(stat -f %l "$W/two/linked.bin")" = 2 ]'
ok "small files are left alone" '[ "$(block "$W/one/small.txt")" != "$(block "$R/small.txt")" ]'
ok "no temp files left behind" '[ -z "$(find "$T/projects" -name ".headroom-clone-*")" ]'
out=$("$H" disk share | tail -1)
ok "once the program closes it, the next run shares it" 'echo "$out" | grep -q "^Stored 1 identical" && [ "$(block "$W/two/open.bin")" = "$(block "$R/big.bin")" ]'
out=$("$H" disk share | tail -1)
ok "a third run finds nothing to do" 'echo "$out" | grep -q "^Stored 0 identical"'
echo changed >> "$W/one/big.bin"
ok "editing a shared file changes only that file" '[ "$(sum "$R/big.bin")" = "$want" ] && [ "$(sum "$W/two/renamed.bin")" = "$want" ]'

# New worktrees start with shared node_modules, only when the lockfile matches exactly.
dd if=/dev/urandom of="$R/node_modules/pkg/lib.bin" bs=1m count=2 2>/dev/null
echo '{}' > "$R/package.json"; echo 'lock v1' > "$R/package-lock.json"
rm -rf "$R/.git"; git init -q "$R"; echo node_modules > "$R/.gitignore"; mkdir -p "$W/three"; echo 'lock v1' > "$W/three/package-lock.json"
for w in one two three; do cp "$R/package.json" "$W/$w/"; git init -q "$W/$w"; done
echo node_modules/ > "$W/one/.gitignore"; echo node_modules > "$W/two/.gitignore"   # both ways people write it
cp "$R/package-lock.json" "$W/one/"; echo 'lock v2' > "$W/two/package-lock.json"
"$H" disk adopt >/dev/null
ok "a new worktree gets node_modules that shares storage" '[ "$(block "$W/one/node_modules/pkg/lib.bin")" = "$(block "$R/node_modules/pkg/lib.bin")" ]'
ok "a worktree with a different lockfile gets nothing" '[ ! -e "$W/two/node_modules" ]'
ok "the temporary clone never appears in the worktree" '[ -z "$(find "$W" -maxdepth 2 -name ".headroom-clone-*")" ]'
ok "a worktree where git doesn't ignore node_modules gets nothing" '[ ! -e "$W/three/node_modules" ]'
hook() { echo '{"tool_input":{"command":"ls"}}' | HEADROOM_TEST_DISK_FREE_MB=$1 "$H" hook; }
limit=$(python3 -c 'import os; s = os.statvfs(os.path.expanduser("~")); print(max(10240, s.f_blocks * s.f_frsize // 20 >> 20))')
low=$((3 * limit / 4))
ok "one agent gets the first low disk warning" 'hook "$low" | grep -q "Disk is nearly full"'
old "$T/state/disk-warned"
ok "the same shortage stays quiet after 30 minutes" '! hook "$low" | grep -q "Disk is nearly full"'
ok "crossing half the limit warns again" 'hook $((limit / 3)) | grep -q "Disk is nearly full"'
ok "crossing a quarter of the limit warns again" 'hook $((limit / 6)) | grep -q "Disk is nearly full"'
ok "a small recovery keeps the warning quiet" '! hook $((limit + 128)) | grep -q "Disk is nearly full" && ! hook "$low" | grep -q "Disk is nearly full"'
ok "after recovery a fresh shortage warns again" '! hook $((limit + 2048)) | grep -q "Disk is nearly full" && hook "$low" | grep -q "Disk is nearly full"'
ok "status reads back" '"$H" disk | grep -q "Sharing saves about"'
[ $fails = 0 ] && echo "All disk checks passed." || echo "$fails disk checks failed."
exit $fails
