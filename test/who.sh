#!/bin/bash
# Verifies `agentboard who`: which agents held a branch, live or gone, here and on
# a peer; the branch history that answers for the gone ones (written on claim,
# hold, each observed write, and when sweep drops a session); its keep window;
# and a PR turned into its branch through gh.
#
# Self-contained: two throwaway boards stand in for two machines (the peer's
# export is piped into the other's import, as the relay does), a throwaway repo
# with worktrees, and a fake gh on PATH.
#
#   ~/agent-board/test/who.sh
set -uo pipefail

AB=${AB:-$HOME/agent-board/bin/agentboard}
BIN=$(cd "$(dirname "$AB")" && pwd -P)
T=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/agentboard-who.XXXXXX")" && pwd -P)
A="$T/alpha"; B="$T/beta"
mkdir -p "$A/bin" "$B/bin" "$T/cc" "$T/stub"
for b in "$A" "$B"; do
  for f in agentboard agentboard-peer deploylock; do ln -s "$BIN/$f" "$b/bin/$f"; done
done
export AGENT_BOARD_CC_SESSIONS="$T/cc"
cat > "$A/machines.local" <<'EOF'
[local]
label = alpha

[peer]
label = beta
EOF
cat > "$B/machines.local" <<'EOF'
[local]
label = beta

[peer]
label = alpha
EOF

FAKES=()
cleanup() { for p in ${FAKES+"${FAKES[@]}"}; do kill "$p" 2>/dev/null; done; rm -rf "$T"; }
trap cleanup EXIT

pass=0; fail=0
want() {     # want <label> <expected substring> <actual>
  case "$3" in *"$2"*) pass=$((pass+1)); printf '  ok    %s\n' "$1" ;;
    *) fail=$((fail+1)); printf '  FAIL  %s\n          wanted: %s\n          got:    %s\n' "$1" "$2" "$(printf '%s' "$3" | tr '\n' '|')" ;;
  esac
}
wantnot() {  # wantnot <label> <forbidden substring> <actual>
  case "$3" in *"$2"*) fail=$((fail+1)); printf '  FAIL  %s\n          must not contain: %s\n          got: %s\n' "$1" "$2" "$(printf '%s' "$3" | tr '\n' '|')" ;;
    *) pass=$((pass+1)); printf '  ok    %s\n' "$1" ;;
  esac
}
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); printf '  ok    %s\n' "$1"; else fail=$((fail+1)); printf '  FAIL  %s (want [%s] got [%s])\n' "$1" "$3" "$2"; fi; }

ab() { AGENT_BOARD_DIR="$1" "$AB" "${@:2}"; }
fake() {   # fake <board> <dir> <name> <scope> -> pid of a live stand-in agent working in <dir>
  { trap - EXIT; exec sleep 3000; } </dev/null >/dev/null 2>&1 &
  local p=$!
  disown "$p" 2>/dev/null
  FAKES+=("$p")
  ab "$1" claim --pid "$p" --agent codex --cwd "$2" --name "$3" --scope "$4" >/dev/null
  printf '%s' "$p"
}
gone() { kill "$1" 2>/dev/null; wait "$1" 2>/dev/null; while kill -0 "$1" 2>/dev/null; do sleep 0.1; done; }
hrows() { cat "$1"/history/*.tsv 2>/dev/null | grep -c . || true; }
carry() { ab "$B" export | ab "$A" import --origin beta >/dev/null; }   # what one relay pass does

R="$T/app"
mkdir -p "$R"; git -C "$R" init -q -b main
git -C "$R" config user.email t@t; git -C "$R" config user.name t
printf 'x\n' > "$R/README.md"; git -C "$R" add README.md; git -C "$R" commit -qm init
git -C "$R" worktree add -q -b feat/one "$T/app-one"
git -C "$R" worktree add -q -b feat/two "$T/app-two"
RB="$T/peer-app"
mkdir -p "$RB"; git -C "$RB" init -q -b feat/peer
git -C "$RB" config user.email t@t; git -C "$RB" config user.name t
printf 'x\n' > "$RB/README.md"; git -C "$RB" add README.md; git -C "$RB" commit -qm init

echo 'a live session on the branch'
X=$(fake "$A" "$T/app-one" north-willow 'TID-1 · the first feature')
out=$(cd "$T" && ab "$A" who feat/one); rc=$?
want 'names the agent'                 'north-willow (codex)' "$out"
want 'says which machine and repo'     'alpha  app-one' "$out"
want 'says it is live'                 '  live  last seen today' "$out"
want 'gives its scope'                 'scope: TID-1 · the first feature' "$out"
check 'exits 0 on a match' "$rc" 0
check 'the claim wrote one history row' "$(hrows "$A")" 1
ab "$A" claim --pid "$X" --agent codex --cwd "$T/app-one" --name north-willow >/dev/null
check 'a claim again in the same place writes no new row' "$(hrows "$A")" 1

echo
echo "a write in a worktree records that worktree's branch"
ab "$A" claim --pid $$ --agent claude --cwd "$R" --name writer --scope 'TID-2 · second' >/dev/null
printf 'y\n' > "$T/app-two/two.txt"
(cd "$R" && ab "$A" editing "$T/app-two/two.txt" >/dev/null)
out=$(cd "$T" && ab "$A" who feat/two)
want 'the writer is found on the branch it wrote on' 'writer (claude)  alpha  app-two  live  last seen' "$out"
wantnot 'and is not said to have moved to its claim branch' 'now on main' "$out"
wantnot 'its claim directory does not decide it'     'north-willow' "$out"
out=$(cd "$T" && ab "$A" who main)
want 'and its claim on main is there too'           'writer (claude)' "$out"

echo
echo 'a session that moved on'
sleep 1   # a second later than north-willow, so newest-first has an order to test
Y=$(fake "$A" "$T/app-one" slate-reed 'TID-1 · review')
ab "$A" claim --pid "$Y" --agent codex --cwd "$T/app-two" --name slate-reed >/dev/null
out=$(cd "$T" && ab "$A" who feat/one)
want 'is still listed on the branch it left' 'slate-reed (codex)  alpha  app-one  live, now on feat/two' "$out"
want 'next to the one that stayed'           'north-willow' "$out"

echo
echo 'a session that has gone'
gone "$X"
ab "$A" sweep >/dev/null 2>&1
[ -f "$A/sessions/$X.md" ] && { fail=$((fail+1)); echo '  FAIL  sweep left the session file'; }
out=$(cd "$T" && ab "$A" who feat/one)
want 'is still found, from the history' 'north-willow (codex)  alpha  app-one  retired' "$out"
want 'with its scope'                    'scope: TID-1 · the first feature' "$out"
want 'sweep wrote its last row' 'gone' "$(cat "$A"/history/*.tsv)"
check 'newest first: the live one leads' "$(printf '%s\n' "$out" | head -1 | grep -c slate-reed)" 1

echo
echo 'a peer: live, then gone'
Z=$(fake "$B" "$RB" far-heron 'TID-9 · over there')
carry
out=$(cd "$T" && ab "$A" who feat/peer)
want "the peer's live session is found"  'far-heron (codex)  beta  peer-app  live' "$out"
want 'with its scope'                     'scope: TID-9 · over there' "$out"
gone "$Z"
ab "$B" sweep >/dev/null 2>&1
carry
out=$(cd "$T" && ab "$A" who feat/peer)
want "once gone there, it comes from the peer's history" 'far-heron (codex)  beta  peer-app  retired' "$out"
check 'the mirror carries the history' "$(grep -c far-heron "$A/remote/beta/history.tsv")" 1
printf '1\n' > "$A/remote/beta/synced"
out=$(cd "$T" && ab "$A" who feat/peer)
want 'a stale mirror still answers' 'far-heron' "$out"

echo
echo 'no match, and the keep window'
out=$(cd "$T" && ab "$A" who feat/nobody 2>&1); rc=$?
check 'one line' "$(printf '%s\n' "$out" | grep -c .)" 1
want 'says no session held it, and the retention' 'No board session held branch feat/nobody in the last 30 days' "$out"
check 'exits 1' "$rc" 1
out=$(cd "$T" && AGENT_BOARD_HISTORY_KEEP_DAYS=7 ab "$A" who feat/nobody 2>&1)
want 'the retention is the setting' 'in the last 7 days' "$out"
want 'and the day history starts here' "here it starts on $(date +%F)" "$out"
old=$(date -v-40d +%F 2>/dev/null || date -d '-40 days' +%F)
printf '%s\t4242\t-\tOld\told-fern\tcodex\tapp\tfeat/old\tancient\tseen\n' "$(( $(date +%s) - 40*86400 ))" > "$A/history/$old.tsv"
out=$(cd "$T" && ab "$A" who feat/old 2>&1)
want 'a row past the window is not used' 'No board session held branch feat/old' "$out"
ab "$A" sweep >/dev/null 2>&1
[ -f "$A/history/$old.tsv" ] && { fail=$((fail+1)); echo '  FAIL  sweep kept a history day past the window'; } \
  || { pass=$((pass+1)); echo '  ok    sweep drops a history day past the window'; }

out=$(cd "$T" && AGENT_BOARD_DIR="$T/empty" "$AB" who feat/nobody 2>&1)
want 'a board with no history says so' 'here it has no rows yet' "$out"

echo
echo 'a branch held for weeks stays fast'
now=$(date +%s)
for i in $(seq 1 1000); do
  printf '%s\t%s\t-\tBusy\tlong-haul\tcodex\tapp\tfeat/long\tthe long one\tseen\n' "$(( now - i * 600 ))" "$(( 50000 + i % 3 ))"
done > "$A/history/$(date +%F).long.tsv"
mv "$A/history/$(date +%F).long.tsv" "$A/history/$(date -v-1d +%F 2>/dev/null || date -d '-1 day' +%F).tsv"
t0=$(date +%s)
out=$(cd "$T" && ab "$A" who feat/long)
t1=$(date +%s)
check 'a thousand rows make one line per session' "$(printf '%s\n' "$out" | grep -c 'long-haul')" 3
yes_() { if eval "$2"; then pass=$((pass+1)); printf '  ok    %s\n' "$1"; else fail=$((fail+1)); printf '  FAIL  %s\n' "$1"; fi; }
yes_ "in under 3 seconds (took $(( t1 - t0 ))s)" '[ $(( t1 - t0 )) -lt 3 ]'

echo
echo 'read only'
sum() { find "$A/sessions" "$A/history" "$A/remote" -type f -exec cksum {} + 2>/dev/null | sort; }
s1=$(sum); (cd "$T" && ab "$A" who feat/one >/dev/null; ab "$A" who feat/nobody >/dev/null 2>&1); s2=$(sum)
check 'who changes nothing on the board' "$s2" "$s1"

echo
echo 'a PR, through gh'
cat > "$T/stub/gh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/gh.log"
case "\$*" in
  "pr view 186 "*|"pr view https://example.test/o/app/pull/186 "*) echo feat/one ;;
  *) echo 'GraphQL: Could not resolve to a PullRequest with the number of 999.' >&2; exit 1 ;;
esac
EOF
chmod +x "$T/stub/gh"
out=$(cd "$T" && PATH="$T/stub:$PATH" ab "$A" who 186)
want 'a number is looked up'      'PR 186 is branch feat/one' "$out"
want 'and answered for its branch' 'north-willow' "$out"
out=$(cd "$T" && PATH="$T/stub:$PATH" ab "$A" who '#186')
want '#N works too'               'PR #186 is branch feat/one' "$out"
out=$(cd "$T" && PATH="$T/stub:$PATH" ab "$A" who https://example.test/o/app/pull/186/files)
want 'a URL works, its tab cut off' 'slate-reed' "$out"
want 'gh got the bare PR URL' 'pr view https://example.test/o/app/pull/186 --json headRefName,headRepository' "$(cat "$T/gh.log")"
: > "$T/gh.log"
(cd "$T" && PATH="$T/stub:$PATH" ab "$A" who 186 --repo o/app >/dev/null)
want '--repo is passed to gh' '--repo o/app' "$(cat "$T/gh.log")"
out=$(cd "$T" && PATH="$T/stub:$PATH" ab "$A" who 999 2>&1); rc=$?
check 'a gh failure is one line' "$(printf '%s\n' "$out" | grep -c .)" 1
want 'that says so'              'gh could not read PR 999: GraphQL' "$out"
check 'and exits 1' "$rc" 1
out=$(cd "$T" && ab "$A" who 2>&1); rc=$?
want 'no argument prints the usage' 'usage: agentboard who' "$out"

echo
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
