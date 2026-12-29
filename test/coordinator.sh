#!/bin/bash
# Verifies the coordinator-offline line (`check`, `tell`) and `tell --wait`.
# Runs against a throwaway AGENT_BOARD_DIR, with a fake coordinator session here
# and a fake peer mirror for the cross-machine case.
#
#   ~/agent-board/test/coordinator.sh
set -uo pipefail
AB=${AB:-$HOME/agent-board/bin/agentboard}
export AGENT_BOARD_DIR AGENT_BOARD_CC_SESSIONS AGENT_BOARD_WAIT_POLL=1
AGENT_BOARD_DIR=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/agentboard-coord.XXXXXX")" && pwd -P)
AGENT_BOARD_CC_SESSIONS="$AGENT_BOARD_DIR/cc"
mkdir -p "$AGENT_BOARD_CC_SESSIONS"
FAKES=()
cleanup() { for p in ${FAKES+"${FAKES[@]}"}; do kill "$p" 2>/dev/null; done; rm -rf "$AGENT_BOARD_DIR"; }
trap cleanup EXIT

pass=0; fail=0
has()  { case "$2" in *"$3"*) pass=$((pass+1)); printf '  ok    %s\n' "$1" ;;
         *) fail=$((fail+1)); printf '  FAIL  %s\n          wanted: %s\n          got:    %s\n' "$1" "$3" "$(printf '%s' "$2" | tr '\n' '|')" ;; esac; }
hasnt(){ case "$2" in *"$3"*) fail=$((fail+1)); printf '  FAIL  %s\n          must not contain: %s\n          got: %s\n' "$1" "$3" "$(printf '%s' "$2" | tr '\n' '|')" ;;
         *) pass=$((pass+1)); printf '  ok    %s\n' "$1" ;; esac; }
is()   { if [ "$2" = "$3" ]; then pass=$((pass+1)); printf '  ok    %s\n' "$1"; else fail=$((fail+1)); printf '  FAIL  %s (want %s, got %s)\n' "$1" "$3" "$2"; fi; }

M="$AGENT_BOARD_DIR/messages"
msg() {   # msg <file-tag> <epoch> <header lines...>: a message file as the board writes it
  local tag=$1 ep=$2; shift 2
  mkdir -p "$M"
  { printf '%s\n' "$@"; printf 'epoch: %s\ntime: -\n\nreply text %s\n' "$ep" "$tag"; } > "$M/$ep.0.$tag.md"
}
now() { date +%s; }

"$AB" claim >/dev/null              # this test is an agent on the board
ME=$(sed -n 's/^pid: //p' "$("$AB" mine)")
LINE='is offline'

echo 'no coordinator named: nothing'
out=$(cd /tmp && "$AB" check)
hasnt 'check has no line' "$out" "$LINE"

export AGENT_BOARD_COORDINATOR=FRIDAY
echo
echo 'named, not on the board'
out=$(cd /tmp && "$AB" check)
has 'check says so, first' "$(printf '%s' "$out" | head -1)" 'FRIDAY is offline (not on the board): do not wait on the queue, a lease or a row. Ask Morgan in this pane and run your own steps (deploys with the Amafu deploy skill).'
out=$("$AB" tell FRIDAY 'go?' 2>&1); rc=$?
has 'tell fails, and says why' "$out" 'FRIDAY is offline (not on the board)'
is 'tell exits 1' "$rc" 1

echo
echo 'on the board here, idle, no mail waiting'
printf 'cos = FRIDAY\n' > "$AGENT_BOARD_DIR/persons.local"
sleep 3000 & F=$!; disown "$F" 2>/dev/null; FAKES+=("$F")
"$AB" claim --pid "$F" --agent claude --cwd /tmp --name cos >/dev/null
printf '{"name":"cos","status":"idle"}\n' > "$AGENT_BOARD_CC_SESSIONS/$F.json"
out=$(cd /tmp && "$AB" check)
hasnt 'no line' "$out" "$LINE"
out=$("$AB" tell FRIDAY 'deploy: done' 2>&1)
has 'tell sends' "$out" 'sent to FRIDAY · cos'
hasnt 'and no line: the mail is new' "$out" "$LINE"

echo
echo 'mail unanswered past the limit'
msg old $(( $(now) - 4000 )) "from_pid: $ME" 'from_name: me' 'from_agent: claude' "to: $F"
out=$(cd /tmp && "$AB" check)
hasnt 'but it took a turn since (a report needs no reply): up' "$out" "$LINE"
FF="$AGENT_BOARD_DIR/sessions/$F.md"
sed -i.bak "s/^epoch: .*/epoch: $(( $(now) - 5000 ))/" "$FF"; rm -f "$FF.bak"
out=$(cd /tmp && "$AB" check)
has 'no turn since that mail: down, and why' "$out" 'FRIDAY is offline (2 message(s) to it unanswered since'
printf '{"name":"cos","status":"busy"}\n' > "$AGENT_BOARD_CC_SESSIONS/$F.json"
out=$(cd /tmp && "$AB" check)
hasnt 'not while it is busy' "$out" "$LINE"
printf '{"name":"cos","status":"shell"}\n' > "$AGENT_BOARD_CC_SESSIONS/$F.json"
msg ans $(( $(now) - 10 )) "from_pid: $F" 'from_name: cos' 'from_agent: claude' "to: $ME"
out=$(cd /tmp && "$AB" check)
hasnt 'an answer clears it ("shell" is not down)' "$out" "$LINE"

echo
echo 'the page to the human'
PAGED="$AGENT_BOARD_DIR/paged-log"; : > "$PAGED"
PG="$AGENT_BOARD_DIR/page.sh"
printf '#!/bin/sh\nprintf "%%s|" "$@" >> "%s"\necho >> "%s"\n[ ! -e "%s.fail" ] || { echo "{\\"error\\":\\"limit\\"}"; }\n' "$PAGED" "$PAGED" "$PAGED" > "$PG"; chmod +x "$PG"
export AGENT_BOARD_PAGE_CMD=$PG AGENT_BOARD_PAGE_AFTER=900
pages() { grep -c . "$PAGED"; }
beat() { sed -i.bak "s/^epoch: .*/epoch: $(( $(now) - $1 ))/" "$FF"; rm -f "$FF.bak"; }
cc() { printf '{"name":"cos","status":"%s"}\n' "$1" > "$AGENT_BOARD_CC_SESSIONS/$F.json"; }
rm -f "$M"/*.md; cc idle; beat 5000
"$AB" _page; is 'no mail: no page' "$(pages)" 0
msg p1 $(( $(now) - 600 )) "from_pid: $ME" 'from_name: me' 'from_agent: claude' "to: $F"
"$AB" _page; is '10 minutes: not yet' "$(pages)" 0
msg p2 $(( $(now) - 1000 )) "from_pid: $ME" 'from_name: me' 'from_agent: claude' "to: $F"
cc busy;  "$AB" _page; is 'busy: its Stop delivers the mail, no page' "$(pages)" 0
cc idle; beat 100; "$AB" _page; is 'it took a turn just now: no page' "$(pages)" 0
beat 5000
AGENT_BOARD_PAGE_HOLD=00-24 "$AB" _page; is 'held hours: no page' "$(pages)" 0
out=$("$AB" _page --dry-run); has '--dry-run says what it would send' "$out" 'would page: 2 message(s) to FRIDAY unanswered since'
is 'and sends nothing' "$(pages)" 0
touch "$PAGED.fail"; "$AB" _page 2>/dev/null; is 'a page the service refuses exits 1' "$?" 1
rm -f "$PAGED.fail"; : > "$PAGED"
cc waiting; mkdir -p "$AGENT_BOARD_DIR/pokelog"; printf -- '-\t75\ta dialog is open in its pane\n' > "$AGENT_BOARD_DIR/pokelog/$F"
"$AB" _page >/dev/null; is 'the next run tries again, and pages' "$(pages)" 1
has 'with the count and the reason' "$(cat "$PAGED")" '2 message(s) to FRIDAY unanswered since'
has 'the reason of the last poke' "$(cat "$PAGED")" 'Last poke: a dialog is open in its pane.'
hasnt 'and no message text' "$(cat "$PAGED")" 'reply text'
"$AB" _page; is 'one page for one wait' "$(pages)" 1
ls "$M" >> "$AGENT_BOARD_DIR/read/$F"; beat 0
"$AB" _page; is 'dealt with: no page' "$(pages)" 1
msg p3 $(( $(now) - 1000 )) "from_pid: $ME" 'from_name: me' 'from_agent: claude' "to: $F"
ls "$M" >> "$AGENT_BOARD_DIR/read/$F"; beat 5000
"$AB" _page >/dev/null; is 'a new wait, read but no turn since: a new page' "$(pages)" 2
rm -f "$M"/*.md; msg all $(( $(now) - 1000 )) "from_pid: $ME" 'from_name: me' 'from_agent: claude' 'to: *'
beat 5000; "$AB" _page; is 'a broadcast is not mail to it' "$(pages)" 2
rm -f "$M"/*.md; cc idle; beat 0

echo
echo 'recovery comes before the page'
PL="$AGENT_BOARD_DIR/pokelog"; rm -rf "$PL" "$AGENT_BOARD_DIR/pokes"; : > "$PAGED"
export AGENT_BOARD_CC_PROJECTS="$AGENT_BOARD_DIR/projects" AGENT_BOARD_PAGE_AFTER=3600
did() { cat "$AGENT_BOARD_DIR/did" 2>/dev/null | tr '\n' ' '; rm -f "$AGENT_BOARD_DIR/did"; }
ago() { echo $(( $(now) - $2 )) > "$PL/$1"; }
cat > "$AGENT_BOARD_DIR/rpoke" <<EOF
#!/bin/sh
[ "\${AGENT_BOARD_POKE_UNBLOCK:-0}" = 1 ] && { echo esc >> "$AGENT_BOARD_DIR/did"; exit 0; }
echo poke >> "$AGENT_BOARD_DIR/did"
[ ! -s "$AGENT_BOARD_DIR/refuse" ] || { cat "$AGENT_BOARD_DIR/refuse" >&2; exit 75; }
EOF
printf '#!/bin/sh\necho wake >> "%s"\n' "$AGENT_BOARD_DIR/did" > "$AGENT_BOARD_DIR/rwake"
chmod +x "$AGENT_BOARD_DIR/rpoke" "$AGENT_BOARD_DIR/rwake"
export AGENT_BOARD_POKE_CMD="$AGENT_BOARD_DIR/rpoke" AGENT_BOARD_WAKE_CMD="$AGENT_BOARD_DIR/rwake"
page() { "$AB" _page >/dev/null; }
beat 5000
sed -i.bak 's/^inbox_epoch: .*/inbox_epoch: 0/' "$FF"; rm -f "$FF.bak"   # its mail is older than its claim
msg r1 $(( $(now) - 300 )) "from_pid: $ME" 'from_name: me' 'from_agent: claude' "to: $F"
page; is '5 minutes: no recovery step yet' "$(did)" ''
rm -f "$M"/*.md; msg r2 $(( $(now) - 1200 )) "from_pid: $ME" 'from_name: me' 'from_agent: claude' "to: $F"
page; is '20 minutes, not in the queue: poked again' "$(did)" 'poke '
page; is 'not again on the next run' "$(did)" ''
ago "$F.poked" 1000
page; is 'but again after 15 minutes (a usage limit that has reset)' "$(did)" 'poke '
echo 'its screen is not known' > "$AGENT_BOARD_DIR/refuse"; ago "$F.poked" 1000
page; is 'the poke is refused: a session message goes' "$(did)" 'poke wake '
page; is 'the next run pokes, and sends no second message' "$(did)" 'poke '
ago recover.wake 1000
page; is 'a second message after 15 minutes' "$(did)" 'poke wake '
cc busy; page; is 'busy: no step' "$(did)" ''; cc waiting
echo 'a dialog is open in its pane' > "$AGENT_BOARD_DIR/refuse"; mkdir -p "$AGENT_BOARD_DIR/pokes"; now > "$AGENT_BOARD_DIR/pokes/$F"; ago recover.wake 1000
page; is 'a dialog, no unblock_after: no Esc and no message' "$(did)" 'poke '
export AGENT_BOARD_UNBLOCK_AFTER=1800
page; page; is 'a dialog younger than unblock_after stays open' "$(did)" 'poke poke '
ago recover.dialog 1900
page; is 'an older one gets Esc' "$(did)" 'poke esc '
now > "$AGENT_BOARD_DIR/pokes/$F"
page; is 'once' "$(did)" 'poke '
is 'and none of this paged' "$(pages)" 0
rm -f "$M"/*.md; msg r3 $(( $(now) - 4000 )) "from_pid: $ME" 'from_name: me' 'from_agent: claude' "to: $F"
printf '{"name":"cos","status":"idle","sessionId":"s-1"}\n' > "$AGENT_BOARD_CC_SESSIONS/$F.json"
mkdir -p "$AGENT_BOARD_CC_PROJECTS/p"
echo '{"type":"assistant","isApiErrorMessage":true,"error":"rate_limit"}' > "$AGENT_BOARD_CC_PROJECTS/p/s-1.jsonl"
page; is 'over an hour, at its usage limit: no page' "$(pages)" 0
echo '{"type":"assistant","message":{}}' >> "$AGENT_BOARD_CC_PROJECTS/p/s-1.jsonl"
page; is 'over an hour, no limit, nothing helped: the page' "$(pages)" 1
has 'it says what was tried' "$(cat "$PAGED")" 'Esc did not clear the dialog'
rm -f "$M"/*.md; page; is 'no mail: the marks go' "$(ls "$PL" | grep -c '^recover\.[wd]')" 0
unset AGENT_BOARD_POKE_CMD AGENT_BOARD_WAKE_CMD AGENT_BOARD_UNBLOCK_AFTER AGENT_BOARD_PAGE_AFTER
rm -rf "$AGENT_BOARD_DIR/pokes"; cc idle; beat 0

echo
echo 'tell --wait'
( sleep 2; msg reply1 "$(now)" "from_pid: $F" 'from_name: cos' 'from_agent: claude' "to: $ME" ) &
out=$("$AB" tell FRIDAY --wait --timeout 20 'queue turn?' 2>&1); rc=$?
has 'prints the reply'  "$out" 'reply text reply1'
is  'exits 0'           "$rc" 0
has 'and marks it read' "$(cat "$AGENT_BOARD_DIR/read/$ME" 2>/dev/null)" 'reply1'
msg other "$(now)" "from_pid: 999999" 'from_name: someone' 'from_agent: claude' "to: $ME"
out=$("$AB" tell FRIDAY --timeout 2 'anyone?' 2>&1); rc=$?
has 'a timeout says so' "$out" 'no reply from FRIDAY in 2s'
hasnt 'mail from another agent is not the reply' "$out" 'reply text other'
is  'and exits 124'     "$rc" 124
out=$("$AB" tell FRIDAY 'about --wait flags' 2>&1)
has 'flags only before the text' "$(cat "$M"/*.md)" 'about --wait flags'
out=$("$AB" tell FRIDAY --timeout soon 'x' 2>&1); rc=$?
is  'a bad timeout is refused' "$rc" 1

echo
echo 'on a peer'
kill "$F" 2>/dev/null; sleep 0.2
rm -f "$M"/*.md
printf '[local]\nlabel = mac\n[peer]\nlabel = mydev\nssh = mydev\n' > "$AGENT_BOARD_DIR/machines.local"
R="$AGENT_BOARD_DIR/remote/mydev"; mkdir -p "$R"
printf '2179\tFRIDAY\tchief-of-staff\tclaude\tidle\tchief-of-staff\tmain\t-\t0\n' > "$R/sessions.tsv"
now > "$R/synced"
out=$(cd /tmp && "$AB" check)
hasnt 'live in a fresh mirror: no line' "$out" "$LINE"
msg out1 $(( $(now) - 4000 )) "from_pid: $ME" 'from_name: me' 'from_agent: claude' 'to: FRIDAY@mydev'
out=$(cd /tmp && "$AB" check)
hasnt 'a peer on an older board (no beats.tsv): no verdict' "$out" "$LINE"
printf '2179\t%s\n' "$(( $(now) - 5000 ))" > "$R/beats.tsv"
out=$(cd /tmp && "$AB" check)
has 'unanswered across machines, no turn since: down' "$out" 'FRIDAY is offline (1 message(s) to it unanswered'
( sleep 2; msg reply2 "$(now)" 'from_pid: 2179' 'from_name: chief-of-staff' 'from_agent: claude' "to: $ME" 'origin: mydev' ) &
out=$("$AB" tell FRIDAY@mydev --wait --timeout 20 'go ansible?' 2>&1); rc=$?
has 'tell --wait across the relay' "$out" 'reply text reply2'
is  'exits 0' "$rc" 0
out=$(cd /tmp && "$AB" check)
hasnt 'the reply clears it' "$out" "$LINE"
echo $(( $(now) - 4000 )) > "$R/synced"
out=$(cd /tmp && "$AB" check)
has 'a mirror that stopped syncing: down' "$out" 'FRIDAY is offline (not on the board)'

echo
echo 'named in the workspace profile'
unset AGENT_BOARD_COORDINATOR
printf '[shared-main]\nboard\n\n[coordinator]\nFRIDAY\n' > "$AGENT_BOARD_DIR/workspace.local"
out=$(cd /tmp && "$AB" check)
has 'the [coordinator] section is read' "$out" 'FRIDAY is offline (not on the board)'
out=$("$AB" workspace 2>&1); rc=$?
is  'workspace still renders' "$rc" 0
has 'with its policies' "$out" 'board'

echo
printf 'passed %s, failed %s\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
