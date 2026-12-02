#!/bin/bash
# Verifies the board from inside a sandbox with a process table of its own (the
# Codex workspace-write sandbox on Linux). There no host pid can be checked, so a
# live agent must not look dead, the agent must find its own session by its Codex
# thread id, nothing may claim a session for the sandbox's own pid, nothing may be
# swept, and a message that could not be written must not be reported as sent.
#
# Runs each case twice: once with the host's namespace declared foreign
# (AGENT_BOARD_HOST_PIDNS), and once in a real PID namespace via unshare, where
# that is allowed. Runs against a throwaway AGENT_BOARD_DIR.
set -uo pipefail
# The PID namespace check reads /proc; with no /proc (macOS) there is nothing to test.
[ -r /proc/self/ns/pid ] || { echo 'skipped: no /proc/self/ns/pid on this system'; exit 0; }
AB=${AB:-$HOME/agent-board/bin/agentboard}
export AGENT_BOARD_DIR
AGENT_BOARD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/agentboard-sbx.XXXXXX")
export AGENT_BOARD_CC_SESSIONS="$AGENT_BOARD_DIR/cc-sessions"
mkdir -p "$AGENT_BOARD_CC_SESSIONS"
unset CODEX_THREAD_ID HERDR_PANE_ID TMUX_PANE
FAKES=()
cleanup() { for p in ${FAKES+"${FAKES[@]}"}; do kill "$p" 2>/dev/null; done; rm -rf "$AGENT_BOARD_DIR"; }
trap cleanup EXIT

pass=0; fail=0
ok()   { pass=$((pass+1)); printf '  ok    %s\n' "$1"; }
bad()  { fail=$((fail+1)); printf '  FAIL  %s\n' "$1"; }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want [$3] got [$2])"; fi; }
has()  { if printf '%s' "$2" | grep -q "$3"; then ok "$1"; else bad "$1 — no /$3/ in: $2"; fi; }
hasnt(){ if printf '%s' "$2" | grep -q "$3"; then bad "$1 — unexpected /$3/"; else ok "$1"; fi; }

# Two live agents, claimed from outside as the hooks would: a Claude peer, and
# the Codex agent whose commands the sandbox runs.
sleep 3000 & PEER=$!; disown $PEER 2>/dev/null; FAKES+=("$PEER")
sleep 3000 & ME=$!;   disown $ME 2>/dev/null;   FAKES+=("$ME")
"$AB" claim --pid "$PEER" --agent claude --name metrics --session peer-thread \
      --cwd "$HOME/work/infra" >/dev/null
"$AB" claim --pid "$ME" --agent codex --name lantern --session codex-thread-1 \
      --cwd "$HOME/work/infra" >/dev/null
sed -i 's/^pane: .*/pane: w9:pT1/' "$AGENT_BOARD_DIR/sessions/$ME.md"
# A lease held by the peer: a sweep from the sandbox must not clear it.
LEASE="$AGENT_BOARD_DIR/locks/env/testbox.lease"
mkdir -p "$LEASE"; printf 'pid: %s\nwhat: test\n' "$PEER" > "$LEASE/owner"

POKE=$AGENT_BOARD_DIR/poke.sh
printf '#!/bin/sh\necho "$@" >> %s/poked\n' "$AGENT_BOARD_DIR" > "$POKE"; chmod +x "$POKE"

msgs() { find "$AGENT_BOARD_DIR/messages" -name '*.md' 2>/dev/null | wc -l | tr -d ' '; }
sessions() { ls "$AGENT_BOARD_DIR/sessions" | sort | tr '\n' ' '; }

run_mode() {   # run_mode <label> <runner...>
  local label=$1; shift
  local -a R=("$@")
  local out rc n0 f before
  echo
  echo "$label"
  before=$(sessions)

  out=$(CODEX_THREAD_ID=codex-thread-1 "${R[@]}" "$AB" tell metrics "ping $label" 2>&1); rc=$?
  check 'tell by name exits 0' "$rc" 0
  has   'tell resolves the live peer' "$out" "pid $PEER"
  hasnt 'the peer does not look dead' "$out" 'no live agent'
  f=$(grep -l "ping $label" "$AGENT_BOARD_DIR"/messages/*.md 2>/dev/null | head -1)
  if [ -n "$f" ]; then
    ok 'the message file is written'
    has 'it comes from my session' "$(cat "$f")" "lantern"
    has 'and goes to the peer' "$(cat "$f")" "$PEER"
  else
    bad 'the message file is written'
  fi

  out=$(CODEX_THREAD_ID=codex-thread-1 "${R[@]}" "$AB" say "all $label" 2>&1); rc=$?
  check 'say exits 0' "$rc" 0

  n0=$(msgs)
  out=$("${R[@]}" "$AB" tell metrics "lost $label" 2>&1); rc=$?
  check 'with no thread id, tell fails' "$rc" 1
  has   'and says it was not sent' "$out" 'NOT sent'
  check 'and writes no message' "$(msgs)" "$n0"

  out=$(CODEX_THREAD_ID=no-such-thread "${R[@]}" "$AB" tell metrics "lost $label" 2>&1); rc=$?
  check 'with an unknown thread id, tell fails' "$rc" 1
  check 'and writes no message' "$(msgs)" "$n0"

  out=$(HERDR_PANE_ID=w9:pT1 "${R[@]}" "$AB" tell metrics "pane $label" 2>&1); rc=$?
  check 'with no thread id, the pane finds the session' "$rc" 0

  # The other way: the peer writes from outside, the Codex agent reads in the sandbox.
  cat > "$AGENT_BOARD_DIR/messages/$(date +%s).$PEER.$RANDOM.md" <<EOF
from_pid: $PEER
from_name: metrics
from_agent: claude
to: $ME
repo: $HOME/work/infra
epoch: $(date +%s)
time: $(date +%Y-%m-%dT%H:%M:%S%z)

reply $label
EOF
  out=$(CODEX_THREAD_ID=codex-thread-1 "${R[@]}" "$AB" inbox 2>&1)
  has   'inbox in the sandbox shows the reply' "$out" "reply $label"
  out=$(CODEX_THREAD_ID=codex-thread-1 "${R[@]}" "$AB" inbox 2>&1)
  hasnt 'and only once' "$out" "reply $label"
  has   'the board in the sandbox lists the peer' \
        "$(CODEX_THREAD_ID=codex-thread-1 "${R[@]}" "$AB" board 2>&1)" 'metrics'

  # claim with options cannot apply them from in there, and says so.
  out=$(CODEX_THREAD_ID=codex-thread-1 "${R[@]}" "$AB" claim --scope 'x' 2>&1); rc=$?
  check 'claim with options exits 0' "$rc" 0
  has   'and says the options were not applied' "$out" 'not applied'

  # A session marked DONE that sends is made ACTIVE again, as outside.
  sed -i 's/^status: .*/status: DONE/' "$AGENT_BOARD_DIR/sessions/$ME.md"
  out=$(CODEX_THREAD_ID=codex-thread-1 "${R[@]}" "$AB" tell metrics "back $label" 2>&1); rc=$?
  check 'a DONE session can send' "$rc" 0
  has   'and is ACTIVE again' "$(grep '^status:' "$AGENT_BOARD_DIR/sessions/$ME.md")" ACTIVE

  # The poke command reads the target's pane from /proc/<pid>, which the sandbox
  # hides: the poke is queued for the next tick outside instead.
  rm -rf "$AGENT_BOARD_DIR/pokes" "$AGENT_BOARD_DIR/poked"
  out=$(CODEX_THREAD_ID=codex-thread-1 AGENT_BOARD_POKE_CMD="$POKE" "${R[@]}" "$AB" tell metrics "poke $label" 2>&1)
  has 'the poke is queued for a later tick' "$out" 'next board tick'
  [ -f "$AGENT_BOARD_DIR/pokes/$PEER" ] && ok 'the queue entry is there' || bad 'the queue entry is there'
  [ -e "$AGENT_BOARD_DIR/poked" ] && bad 'the poke command did not run' || ok 'the poke command did not run'

  # A retry tick in the sandbox would fail to poke and drop the entry: it waits.
  CODEX_THREAD_ID=codex-thread-1 AGENT_BOARD_POKE_CMD=/bin/false "${R[@]}" "$AB" _repoke >/dev/null 2>&1
  [ -f "$AGENT_BOARD_DIR/pokes/$PEER" ] && ok 'a sandboxed retry tick leaves the queue alone' \
    || bad 'a sandboxed retry tick leaves the queue alone'

  # A resumed thread with its old DONE file beside the ACTIVE one: the ACTIVE one.
  sed -e 's/^status: .*/status: DONE/' -e 's/^pid: .*/pid: 99999/' \
    "$AGENT_BOARD_DIR/sessions/$ME.md" > "$AGENT_BOARD_DIR/sessions/99999.md"
  out=$(CODEX_THREAD_ID=codex-thread-1 "${R[@]}" "$AB" tell metrics "resumed $label" 2>&1); rc=$?
  check 'DONE beside ACTIVE for one thread: tell exits 0' "$rc" 0
  f=$(grep -l "resumed $label" "$AGENT_BOARD_DIR"/messages/*.md 2>/dev/null | head -1)
  has 'and sends from the ACTIVE session' "$(cat "${f:-/dev/null}")" "from_pid: $ME"
  has 'and the old DONE file stays DONE' "$(grep '^status:' "$AGENT_BOARD_DIR/sessions/99999.md")" DONE
  rm -f "$AGENT_BOARD_DIR/sessions/99999.md"

  # allow-edit with no session of its own records nothing.
  out=$("${R[@]}" "$AB" allow-edit "$AGENT_BOARD_DIR" 2>&1); rc=$?
  check 'allow-edit with no session fails' "$rc" 1
  [ -e "$AGENT_BOARD_DIR/locks/allow-edit." ] && bad 'no pid-less grant file' || ok 'no pid-less grant file'

  # A lease being taken (directory made, owner not yet written) is held.
  mkdir -p "$AGENT_BOARD_DIR/locks/env/midtake.lease"
  CODEX_THREAD_ID=codex-thread-1 "${R[@]}" "$AB" env status >/dev/null 2>&1
  [ -d "$AGENT_BOARD_DIR/locks/env/midtake.lease" ] && ok 'a lease being taken survives a status check' \
    || bad 'a lease being taken survives a status check'
  rmdir "$AGENT_BOARD_DIR/locks/env/midtake.lease" 2>/dev/null

  out=$(CODEX_THREAD_ID=codex-thread-1 "${R[@]}" "$AB" sweep 2>&1); rc=$?
  check 'sweep exits 0' "$rc" 0
  has   'and says it skipped' "$out" 'skipped'
  CODEX_THREAD_ID=codex-thread-1 "${R[@]}" "$AB" board >/dev/null 2>&1
  check 'no session file was added (no phantom)' "$(sessions)" "$before"
  [ -f "$AGENT_BOARD_DIR/sessions/$PEER.md" ] && ok 'the peer session survives' || bad 'the peer session survives'
  [ -f "$AGENT_BOARD_DIR/sessions/$ME.md" ]   && ok 'my session survives'       || bad 'my session survives'
  [ -f "$LEASE/owner" ] && ok 'the lease survives'        || bad 'the lease survives'
  has 'status stays ACTIVE' "$(grep '^status:' "$AGENT_BOARD_DIR/sessions/$PEER.md")" ACTIVE
}

# Outside the sandbox nothing changes: a name resolves by its pid as before.
echo 'host'
has 'the host sees the peer on the board' "$("$AB" board 2>&1)" 'metrics'

# Two callers that both saw the same dead lease: the one that removes it looks
# again under the board lock, so a lease taken in between is not removed. The
# test holds the lock, lets a status check queue on it, swaps in a live lease,
# then lets go.
if command -v flock >/dev/null 2>&1; then
  RL="$AGENT_BOARD_DIR/locks/env/racebox.lease"
  mkdir -p "$RL"; touch -d '-5 minutes' "$RL" 2>/dev/null || touch -t 200001010000 "$RL"
  exec 8>>"$AGENT_BOARD_DIR/locks/board.flock"; flock 8
  "$AB" env status >/dev/null 2>&1 & SP=$!
  sleep 1
  printf 'pid: %s\nname: metrics\n' "$PEER" > "$RL/owner"
  flock -u 8; exec 8>&-
  wait "$SP"
  [ -f "$RL/owner" ] && ok 'a lease taken while a removal waited for the lock survives' \
    || bad 'a lease taken while a removal waited for the lock survives'
  rm -rf "$RL"

  # The hub's relay sync drops a peer's lease the peer no longer reports. A
  # sync that read an old expired owner, then waited, must not drop the lease
  # another machine took in between.
  HL="$AGENT_BOARD_DIR/locks/env/hubbox.lease"; old=$(( $(date +%s) - 600 ))
  mkdir -p "$HL"
  printf 'pid: mac:111\nname: old\ntaken: %s\nexpires: %s\n' "$old" "$old" > "$HL/owner"
  exec 8>>"$AGENT_BOARD_DIR/locks/board.flock"; flock 8
  "$AB" _env_hub sync mac 300 >/dev/null 2>&1 & SP=$!
  sleep 1
  [ -f "$HL/owner" ] && ok 'the relay sync waits for the board lock' \
    || bad 'the relay sync waits for the board lock'
  printf 'pid: mac:222\nname: new\ntaken: %s\nexpires: %s\n' "$(date +%s)" "$(( $(date +%s) + 300 ))" > "$HL/owner"
  flock -u 8; exec 8>&-
  wait "$SP"
  has 'a lease retaken while the relay sync waited survives' "$(cat "$HL/owner" 2>/dev/null)" 'mac:222'
  rm -rf "$HL"
  # Without a retake, the same sync still drops the peer's stale lease.
  mkdir -p "$HL"
  printf 'pid: mac:111\nname: old\ntaken: %s\nexpires: %s\n' "$old" "$old" > "$HL/owner"
  "$AB" _env_hub sync mac 300 >/dev/null 2>&1
  [ -d "$HL" ] && bad 'the relay sync drops a lease the peer no longer holds' \
    || ok 'the relay sync drops a lease the peer no longer holds'
  rm -rf "$HL"
fi

run_mode 'declared foreign namespace' env AGENT_BOARD_HOST_PIDNS='pid:[0]'

if unshare -Urpf --mount-proc true 2>/dev/null; then
  run_mode 'real PID namespace (unshare)' unshare -Urpf --mount-proc
else
  echo
  echo 'real PID namespace: skipped (unshare not allowed here)'
fi

# The sandbox itself, when Codex is installed: bubblewrap with its own PID
# namespace, writing only to the board.
if [ "$(uname -s)" = Linux ] && command -v codex >/dev/null 2>&1 \
   && codex sandbox -c sandbox_mode=workspace-write true >/dev/null 2>&1; then
  run_mode 'Codex workspace-write sandbox' codex sandbox \
    -c sandbox_mode=workspace-write \
    -c "sandbox_workspace_write.writable_roots=[\"$AGENT_BOARD_DIR\"]"
else
  echo
  echo 'Codex sandbox: skipped (codex not installed or the sandbox would not start)'
fi

echo
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
