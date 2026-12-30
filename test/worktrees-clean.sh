#!/bin/bash
# Verifies `agentboard worktrees --clean` and `--dry-run`: the cleanup the report
# prints for a MERGED-and-clean verdict is run, exactly, and everything else is
# skipped with its reason. It acts only on what the calling session made, by the
# board's record of the commands it ran, or on what the caller names.
#
# Self-contained: a throwaway AGENT_BOARD_DIR, a throwaway repo named app with a
# bare origin, and a fake gh on PATH for the PR lookups.
#
#   ~/agent-board/test/worktrees-clean.sh
set -uo pipefail

AB=${AB:-$HOME/agent-board/bin/agentboard}
export AGENT_BOARD_DIR AGENT_BOARD_CC_SESSIONS
T=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/agentboard-wtclean.XXXXXX")" && pwd -P)
AGENT_BOARD_DIR="$T/board"
AGENT_BOARD_CC_SESSIONS="$T/cc"
mkdir -p "$AGENT_BOARD_DIR" "$AGENT_BOARD_CC_SESSIONS" "$T/bin"
FAKES=()
cleanup() {
  for p in ${FAKES+"${FAKES[@]}"}; do kill "$p" 2>/dev/null; done
  rm -rf "$T"
}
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
yes_() { if eval "$2"; then pass=$((pass+1)); printf '  ok    %s\n' "$1"; else fail=$((fail+1)); printf '  FAIL  %s\n' "$1"; fi; }

fake() {   # fake <dir> <scope> -> pid of a live "agent" working in <dir>
  { trap - EXIT; exec sleep 3000; } </dev/null >/dev/null 2>&1 &
  local p=$!
  disown "$p" 2>/dev/null
  FAKES+=("$p")
  "$AB" claim --pid "$p" --agent codex --cwd "$1" --scope "$2" >/dev/null
  printf '%s' "$p"
}

# The fake gh: a merged PR is a file $T/gh/merged/<branch, / as %> with
# "<number> <head oid> [base [author]]"; the signed-in user is "me".
# (feat/squashed is #42); open PR #9 is based on feat/stacked. Nothing else has a PR.
mkdir -p "$T/gh/merged"
cat > "$T/bin/gh" <<GH
#!/bin/bash
D="$T/gh/merged"
GH
cat >> "$T/bin/gh" <<'GH'
pr() { read -r n oid b a < "$D/${1//\//%}"; printf '{"number":%s,"baseRefName":"%s","headRefName":"%s","headRefOid":"%s","author":{"login":"%s"}}' "$n" "${b:-main}" "$1" "$oid" "${a:-me}"; }
case "$*" in
  "api user"*) echo me ;;
  *"--base feat/stacked"*"--state open"*) echo '[{"number":9}]' ;;
  *"--head "*"--state merged"*)
    b=$(printf '%s\n' "$@" | awk 'p {print; exit} $0=="--head" {p=1}')
    if [ -f "$D/${b//\//%}" ]; then printf '['; pr "$b"; printf ']\n'; else echo '[]'; fi ;;
  *"--state merged"*)
    printf '['; sep=""
    for f in "$D"/*; do [ -e "$f" ] || continue; printf '%s' "$sep"; n=$(basename "$f"); pr "${n//%//}"; sep=","; done
    printf ']\n' ;;
  *) echo '[]' ;;
esac
GH
chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH"

O="$T/app"
git init -q --bare -b main "$T/origin.git"
mkdir -p "$O"; git -C "$O" init -q -b main
git -C "$O" config user.email t@t; git -C "$O" config user.name t
printf 'x\n' > "$O/README.md"; printf '*.db\n__pycache__/\n.terraform/\n' > "$O/.gitignore"
git -C "$O" add README.md .gitignore; git -C "$O" commit -qm init
git -C "$O" remote add origin "$T/origin.git"; git -C "$O" push -q origin main

# This test is one agent session, and it is on the board before it makes a tree.
# `editing` is what the hooks record for a file written with Edit or apply_patch,
# and `hook` is the PreToolUse call that comes before each shell command.
unset CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID
"$AB" claim --pid "$$" --agent claude --session sid-me --name me --cwd "$O" --scope 'mine' >/dev/null
MADE=yes                 # no: the hooks saw nothing of it, so nothing is recorded
hook() {   # hook <command> [session] [cwd] [--codex]
  C=$1 S=${2:-sid-me} D=${3:-$O} python3 -c 'import json, os
e = os.environ
print(json.dumps({"session_id": e["S"], "cwd": e["D"], "hook_event_name": "PreToolUse",
                  "tool_name": "Bash", "tool_input": {"command": e["C"]}}))' \
    | "$AB" hook-pretool ${4:-} >/dev/null 2>&1
}
run() { [ "$MADE" = no ] || hook "$1"; (cd "$O" && eval "$1") 2>/dev/null; }   # as an agent runs it
rec() { [ "$MADE" = no ] || "$AB" editing "$1" >/dev/null; }
gone_agent() {   # gone_agent <dir> <name>: a session that worked in <dir> and has ended
  local p
  sleep 3000 </dev/null >/dev/null 2>&1 & p=$!; disown "$p"
  "$AB" claim --pid "$p" --agent codex --name "$2" --session "sid-$2" --cwd "$1" >/dev/null
  kill "$p"; while kill -0 "$p" 2>/dev/null; do sleep 0.1; done
}

wt() {   # wt <name> [merge|squash|open] [push]: a sibling worktree on feat/<name>
  run "git worktree add -q -b feat/$1 ../app-$1 main"
  printf '%s\n' "$1" > "$T/app-$1/$1.txt"
  rec "$T/app-$1/$1.txt"
  git -C "$T/app-$1" add "$1.txt"; git -C "$T/app-$1" commit -qm "$1"
  [ "${3:-}" = push ] && git -C "$T/app-$1" push -q origin "feat/$1" 2>/dev/null
  case "${2:-merge}" in
    merge)  git -C "$O" merge -q --no-ff -m "merge $1" "feat/$1" ;;
    squash) git -C "$O" merge -q --squash "feat/$1" >/dev/null && git -C "$O" commit -qm "squash $1" ;;
  esac
}

wt plain   merge push    # merged, on origin           -> all three go
wt stacked merge push    # merged, an open PR on it    -> origin/feat/stacked stays
wt local                 # merged, never pushed        -> no remote step
wt squashed squash       # merged by PR #42            -> branch -D
mpr() { echo "$1 $(git -C "$O" rev-parse "$2")" > "$T/gh/merged/${2//\//%}"; }   # mpr <number> <branch>
mpr 42 feat/squashed
wt httpc;    mkdir -p "$T/app-httpc/.http_cache"; printf 'x' > "$T/app-httpc/.http_cache/c.sqlite"
wt tf;       mkdir -p "$T/app-tf/env/.terraform/providers"; printf 'x' > "$T/app-tf/env/.terraform/providers/p"
wt dirty;    printf 'more\n' >> "$T/app-dirty/dirty.txt"
wt untracked; printf 'new\n' > "$T/app-untracked/notes.txt"
wt data;     printf 'rows\n' > "$T/app-data/local.db"
wt cache;    mkdir -p "$T/app-cache/__pycache__"; printf 'x' > "$T/app-cache/__pycache__/m.pyc"
wt open open             # not merged
MADE=no wt busy; fake "$T/app-busy" 'busy in its own tree' >/dev/null
wt self                  # this test is the agent that made it
"$AB" claim --pid "$$" --agent claude --session sid-me --cwd "$T/app-self" >/dev/null
# Branches with no worktree, made in the main checkout.
bo() {   # bo <name> [merge|squash|open] [push]: feat/<name> with one commit, main checked out again
  run "git checkout -q -b feat/$1 main"
  printf '%s\n' "$1" > "$O/$1.txt"; rec "$O/$1.txt"; git -C "$O" add "$1.txt"; git -C "$O" commit -qm "$1"
  [ "${3:-}" = push ] && git -C "$O" push -q origin "feat/$1" 2>/dev/null
  git -C "$O" checkout -q main
  case "${2:-merge}" in
    merge)  git -C "$O" merge -q --no-ff -m "merge $1" "feat/$1" ;;
    squash) git -C "$O" merge -q --squash "feat/$1" >/dev/null && git -C "$O" commit -qm "squash $1" ;;
  esac
}
bo bmerged                 # merged, never pushed         -> branch -d
bo bsquash squash push     # merged by PR #77, on origin  -> branch -D, origin goes
mpr 77 feat/bsquash
bo breused squash push     # PR #78 merged, then a new commit on the same name -> left
mpr 78 feat/breused
git -C "$O" checkout -q feat/breused; printf 'more\n' >> "$O/breused.txt"
git -C "$O" commit -qam 'after the merge'; git -C "$O" checkout -q main
bo blong merge push        # merged by ancestry, on origin, no PR names it -> left
bo bopen open              # not merged                    -> not listed
git -C "$O" branch feat/bfresh main   # no commits of its own yet -> not listed
bo bpat squash push        # PR #81 by a colleague         -> left, both sides
echo "81 $(git -C "$O" rev-parse feat/bpat) main pat" > "$T/gh/merged/feat%bpat"
bo bpromo merge push       # PR #79 merged it, and PR #80 was merged INTO it -> left
mpr 79 feat/bpromo
echo "80 $(git -C "$O" rev-parse feat/bpromo) feat/bpromo" > "$T/gh/merged/feat%bchild"
mkdir -p "$T/elsewhere"
git -C "$O" worktree add -q -b feat/other "$T/elsewhere/tree" main 2>/dev/null
# Trees and branches that are not this session's. Merged and clean, every one.
MADE=no
wt theirs merge push;  gone_agent "$T/app-theirs" builder   # another session's, on origin
bo btheirs squash push                                      # the same with no worktree: PR #83 has the
mpr 83 feat/btheirs                                         # same GitHub author, as every agent's has
git -C "$O" checkout -q feat/btheirs; gone_agent "$O" builder2; git -C "$O" checkout -q main
wt norecord merge push                                      # made with shell commands: no record
MADE=yes; wt shared; MADE=no; gone_agent "$T/app-shared" helper   # this session made it, another worked on it
wt livenow;            LIVEPID=$(fake "$O" 'wrote in a tree, sits in main')
printf '%s\t%s\t-\tP\twriter\tcodex\tapp-livenow\tfeat/livenow\t-\tseen\n' "$(date +%s)" "$LIVEPID" \
  >> "$AGENT_BOARD_DIR/history/$(date +%F).tsv"
wt onmac                                                    # a session on the other machine is on it
mkdir -p "$AGENT_BOARD_DIR/remote/mac"
printf '[peer]\nlabel = mac\nssh = nowhere.invalid\n' > "$AGENT_BOARD_DIR/machines.local"
printf '77\tP\tmacbee\tclaude\tidle\tapp\tfeat/onmac\t-\t0\n' > "$AGENT_BOARD_DIR/remote/mac/sessions.tsv"
# Made before this session was first seen, by an agent that left no record; this
# session wrote one file there, as a reviewer does.
GIT_COMMITTER_DATE='2020-01-01T00:00:00' git -C "$O" branch feat/review main
git -C "$O" worktree add -q "$T/app-review" feat/review
printf 'r\n' > "$T/app-review/r.txt"; MADE=yes; rec "$T/app-review/r.txt"
git -C "$T/app-review" add r.txt; git -C "$T/app-review" commit -qm r
git -C "$O" merge -q --no-ff -m 'merge review' feat/review
# This session's own, away from the checkout: on another disk, and in a hidden
# directory, where a tool keeps its trees.
for d in big .tool; do
  mkdir -p "$T/$d"; run "D=$T/$d; git worktree add -q -b \"feat/in-$d\" \"\$D/tree\" main"
  printf 'd\n' > "$T/$d/tree/$d.txt"; rec "$T/$d/tree/$d.txt"
  git -C "$T/$d/tree" add "$d.txt"; git -C "$T/$d/tree" commit -qm d
  git -C "$O" merge -q --no-ff -m "merge $d" "feat/in-$d"
done
# A branch taken from origin: this session made the local copy, not the branch.
bo taken open push; git -C "$O" branch -qD feat/taken; git -C "$O" fetch -q origin
run "git -C $O worktree add -q $T/app-taken feat/taken"
printf 't\n' > "$T/app-taken/t.txt"; rec "$T/app-taken/t.txt"
git -C "$T/app-taken" add t.txt; git -C "$T/app-taken" commit -qm t
git -C "$T/app-taken" push -q origin feat/taken 2>/dev/null
git -C "$O" merge -q --no-ff -m 'merge taken' feat/taken

# Cases from the review of PR #23. `ahead <branch>` puts a commit on origin's side
# that this clone does not have, as another machine's push does.
git clone -q "$T/origin.git" "$T/second" 2>/dev/null
git -C "$T/second" config user.email s@s; git -C "$T/second" config user.name s
ahead() {   # ahead <branch> [push to]
  git -C "$T/second" fetch -q origin; git -C "$T/second" checkout -q -B tmp "origin/${3:-$1}"
  git -C "$T/second" commit -q --allow-empty -m "only on origin"
  git -C "$T/second" push -q origin "tmp:refs/heads/${2:-$1}" 2>/dev/null
}
MADE=yes
wt tipmoved merge push;  ahead feat/tipmoved                 # origin has an unmerged commit
bo btipmoved squash push; mpr 91 feat/btipmoved; ahead feat/btipmoved
wt tail merge push;      ahead feat/tail x/feat/tail         # another branch whose name ends the same
# `git fetch origin a:a`: a copy of origin's branch that no "origin/a" in the reflog shows.
bo fetched open push; git -C "$O" branch -qD feat/fetched; git -C "$O" update-ref -d refs/remotes/origin/feat/fetched
run "git fetch -q origin feat/fetched:feat/fetched && git worktree add -q ../app-fetched feat/fetched"
printf 'f\n' > "$T/app-fetched/f.txt"; rec "$T/app-fetched/f.txt"
git -C "$T/app-fetched" add f.txt; git -C "$T/app-fetched" commit -qm f
git -C "$T/app-fetched" push -q origin feat/fetched 2>/dev/null
git -C "$O" merge -q --no-ff -m 'merge fetched' feat/fetched
# This session made feat/again, removed it, and someone else made it again.
wt again; git -C "$O" worktree remove "$T/app-again"; git -C "$O" branch -qD feat/again
python3 - "$AGENT_BOARD_DIR"/made/*.jsonl <<'PY'
import json, sys
for p in sys.argv[1:]:                # that was an hour ago
    ls = [json.loads(l) for l in open(p)]
    for m in ls:
        if "feat/again" in m["words"]: m["t"] -= 3600
    open(p, "w").writelines(json.dumps(m) + "\n" for m in ls)
PY
MADE=no; wt again; MADE=yes; rec "$T/app-again/again.txt"
# The same branch and folder name in another repo of the same name.
mkdir -p "$T/two"; git clone -q "$T/origin.git" "$T/two/app" 2>/dev/null
hook 'git worktree add -b feat/twin ../app-twin main' sid-me "$T/two/app"
MADE=no; wt twin; MADE=yes; rec "$T/app-twin/twin.txt"
# Made by nobody the board knows, then held and released by this session.
MADE=no; wt heldlater; MADE=yes
(cd "$T/app-heldlater" && "$AB" hold >/dev/null 2>&1; "$AB" release >/dev/null 2>&1)
"$AB" claim --pid "$$" --agent claude --session sid-me --name me --cwd "$O" --scope 'mine' >/dev/null
# A hidden folder beside the checkout.
run "git worktree add -q -b feat/hid ../.hidden main"
git -C "$T/.hidden" commit -q --allow-empty -m h; git -C "$O" merge -q --no-ff -m 'merge hid' feat/hid
# A live session on the other machine that has another name now.
MADE=no; wt renamed; MADE=yes
printf '%s\t88\tsid-r\tP\toldname\tclaude\tapp\tfeat/renamed\t-\tseen\n' "$(date +%s)" > "$AGENT_BOARD_DIR/remote/mac/history.tsv"
printf '88\tP\tnewname\tclaude\tidle\tapp\tmain\t-\t0\n' >> "$AGENT_BOARD_DIR/remote/mac/sessions.tsv"
# A folder with the name of a branch.
MADE=no; bo folder; mkdir -p "$O/feat/folder"; MADE=yes

echo 'the report alone removes nothing'
out=$(cd "$O" && "$AB" worktrees)
want 'it still prints the verdicts'   'MERGED and clean -> git worktree remove' "$out"
want 'the branch commands name the main checkout' "git -C $O branch -d feat/plain" "$out"
want 'and the merged branches with no worktree' "branch feat/bmerged (no worktree)  MERGED into main -> git -C $O branch -d feat/bmerged" "$out"
yes_ 'and every tree is still there'  '[ -d "$T/app-plain" ]'

echo
echo '--dry-run: the same plan, nothing done'
out=$(cd "$O" && "$AB" worktrees --dry-run)
want 'a merged, clean tree: would remove'   "would remove  $T/app-plain [feat/plain]  git worktree remove $T/app-plain && git -C $O branch -d feat/plain && git -C $O push --force-with-lease=refs/heads/feat/plain:$(git -C "$O" rev-parse feat/plain) origin --delete refs/heads/feat/plain" "$out"
want 'never pushed: no remote step'          "git -C $O branch -d feat/local  (not on origin)" "$out"
want 'the PR-based one keeps its remote'     'origin/feat/stacked is left: open PR #9 is based on it' "$out"
want 'squash-merged: -D, as printed'         'branch -D feat/squashed' "$out"
want 'dirty: skipped'                        "skipped  $T/app-dirty [feat/dirty]  (branch merged BUT the tree is dirty" "$out"
want 'untracked: skipped'                    "skipped  $T/app-untracked [feat/untracked]  (branch merged BUT the tree is dirty" "$out"
want 'ignored data: skipped, and named'      "skipped  $T/app-data [feat/data]  (ignored files that are not a cache: local.db" "$out"
want 'ignored cache only: would go'          "would remove  $T/app-cache" "$out"
want 'unmerged: skipped'                     "skipped  $T/app-open [feat/open]  (branch not merged into main yet)" "$out"
want 'another agent in it: skipped'          "skipped  $T/app-busy [feat/busy]  (an agent is working here)" "$out"
want 'my own tree is not "an agent"'          "would remove  $T/app-self" "$out"
want 'another tool'"'"'s tree: skipped'          "skipped  $T/.tool/tree [feat/in-.tool]  (another tool manages this one" "$out"
want 'untracked .http_cache: not dirty'    "would remove  $T/app-httpc [feat/httpc]  rm -r $T/app-httpc/.http_cache && git worktree remove" "$out"
want 'ignored .terraform: a cache'          "would remove  $T/app-tf [feat/tf]" "$out"
want 'branch with no worktree, merged'      "would delete  branch feat/bmerged (no worktree)  git -C $O branch -d feat/bmerged  (not on origin)" "$out"
want 'branch merged by PR: -D and origin'   "would delete  branch feat/bsquash (no worktree)  git -C $O branch -D feat/bsquash && git -C $O push --force-with-lease=refs/heads/feat/bsquash:$(git -C "$O" rev-parse feat/bsquash) origin --delete refs/heads/feat/bsquash" "$out"
want 'reused name: left'                    "skipped  branch feat/breused (no worktree)  (MERGED via PR #78 into main BUT it has commits beyond the head of PR #78" "$out"
want 'long-lived lookalike: left'           "skipped  branch feat/blong (no worktree)  (MERGED into main, but origin/feat/blong is still there and no merged PR names it" "$out"
want "a colleague's PR branch: left"        "skipped  branch feat/bpat (no worktree)  (merged via PR #81 by pat, not yours: left for the owner)" "$out"
want 'a promotion branch: left'             "skipped  branch feat/bpromo (no worktree)  (merged, but PRs have been merged into it (a promotion branch?) — left)" "$out"
wantnot 'unmerged branch: not listed'       'feat/bopen' "$out"
wantnot 'fresh branch: not listed'          'feat/bfresh' "$out"
wantnot 'checked-out base: not listed'      'branch main' "$out"
yes_ 'nothing was removed'                   '[ -d "$T/app-plain" ] && git -C "$O" rev-parse -q --verify feat/plain >/dev/null'
yes_ '--clean --dry-run is a dry run too'    '(cd "$O" && "$AB" worktrees --clean --dry-run) | grep -q "would remove" && [ -d "$T/app-plain" ]'

echo
echo 'whose is it'
want "another session's tree: skipped, with its name" "skipped  $T/app-theirs [feat/theirs]  (not yours: builder (" "$out"
wantnot "another session's branch: not a candidate"   'feat/btheirs' "$out"
want 'no record: skipped'                    "skipped  $T/app-norecord [feat/norecord]  (not yours: no record of who made it)" "$out"
want 'two sessions worked on it: skipped'    "skipped  $T/app-shared [feat/shared]  (not yours: helper (" "$out"
want 'a reviewer is not the maker: skipped'  "skipped  $T/app-review [feat/review]  (not yours: no record of who made it)" "$out"
want 'the same name made again by another: skipped' "skipped  $T/app-again [feat/again]  (not yours: no record of who made it)" "$out"
want 'the same name in another repo: skipped' "skipped  $T/app-twin [feat/twin]  (not yours: no record of who made it)" "$out"
want 'held and released is not made: skipped' "skipped  $T/app-heldlater [feat/heldlater]  (not yours: no record of who made it)" "$out"
want 'a hidden folder beside the checkout: skipped' "skipped  $T/.hidden [feat/hid]  (another tool manages this one" "$out"
want 'copied with git fetch a:a: that side stays' "origin/feat/fetched is left: the local branch was taken from it" "$out"
want 'mine, on another disk: would go'       "would remove  $T/big/tree [feat/in-big]" "$out"
want 'taken from origin: that side stays'    "origin/feat/taken is left: the local branch was taken from it" "$out"
want 'the last line sums it up'              'app: would remove ' "$out"
want 'and says how to claim an unrecorded one' 'name it: agentboard worktrees --clean <path|branch>' "$out"
want 'the report says whose, too'            'feat/theirs && git' "$(cd "$O" && "$AB" worktrees | grep 'app-theirs.*(not yours: builder')"
want 'a caller that is not on the board owns nothing' 'app: would remove 0;' "$(cd "$O" && AGENT_BOARD_DIR="$T/empty" "$AB" worktrees --dry-run)"

echo
echo 'standing in a tree: not that one'
out=$(cd "$T/app-self" && "$AB" worktrees --dry-run)
want 'refuses the tree under the cursor' "skipped  $T/app-self [feat/self]  (you are standing in it: cd out of $T/app-self first (cd $O), then run it again)" "$out"

echo
echo '--clean'
out=$(cd "$O" && "$AB" worktrees --clean); rc=$?
want 'removes worktree, branch and origin' "removed  $T/app-plain [feat/plain]  (worktree, branch feat/plain, origin/feat/plain)" "$out"
yes_ 'the tree is gone'                   '[ ! -d "$T/app-plain" ]'
yes_ 'the local branch is gone'           '! git -C "$O" rev-parse -q --verify feat/plain >/dev/null'
yes_ 'the remote branch is gone'          '! git -C "$O" ls-remote --exit-code --heads origin feat/plain >/dev/null'
want 'keeps the base of an open PR'       "removed  $T/app-stacked [feat/stacked]  (worktree, branch feat/stacked; origin/feat/stacked is left: open PR #9" "$out"
yes_ 'and it really is still on origin'   'git -C "$O" ls-remote --exit-code --heads origin feat/stacked >/dev/null'
want 'squash-merged goes with -D'         "removed  $T/app-squashed [feat/squashed]" "$out"
want 'a cache does not hold a tree back'  "removed  $T/app-cache [feat/cache]" "$out"
want 'my own tree goes'                   "removed  $T/app-self [feat/self]" "$out"
want 'the http cache does not hold it back' "removed  $T/app-httpc [feat/httpc]" "$out"
yes_ 'and that tree is gone'                '[ ! -d "$T/app-httpc" ]'
want 'the terraform cache neither'          "removed  $T/app-tf [feat/tf]" "$out"
want 'branch-only: deleted'                 "removed  branch feat/bmerged (no worktree)  (branch feat/bmerged; not on origin)" "$out"
want 'branch-only by PR: local and origin'  "removed  branch feat/bsquash (no worktree)  (branch feat/bsquash, origin/feat/bsquash)" "$out"
yes_ 'origin/feat/bsquash is gone'          '! git -C "$O" ls-remote --exit-code --heads origin feat/bsquash >/dev/null'
yes_ 'the reused branch stays'              'git -C "$O" rev-parse -q --verify feat/breused >/dev/null'
yes_ 'the long-lived lookalike stays, both sides' 'git -C "$O" rev-parse -q --verify feat/blong >/dev/null && git -C "$O" ls-remote --exit-code --heads origin feat/blong >/dev/null'
yes_ "the colleague's branch stays, both sides" 'git -C "$O" rev-parse -q --verify feat/bpat >/dev/null && git -C "$O" ls-remote --exit-code --heads origin feat/bpat >/dev/null'
yes_ 'the promotion branch stays, both sides' 'git -C "$O" rev-parse -q --verify feat/bpromo >/dev/null && git -C "$O" ls-remote --exit-code --heads origin feat/bpromo >/dev/null'
want 'an unmerged commit on origin stays'   "removed  $T/app-tipmoved [feat/tipmoved]  (worktree, branch feat/tipmoved; origin/feat/tipmoved is left: it has commits that are not merged" "$out"
want 'and for a branch with no worktree'    "removed  branch feat/btipmoved (no worktree)  (branch feat/btipmoved; origin/feat/btipmoved is left" "$out"
yes_ 'both are still on origin'             'git -C "$O" ls-remote --exit-code origin refs/heads/feat/tipmoved >/dev/null && git -C "$O" ls-remote --exit-code origin refs/heads/feat/btipmoved >/dev/null'
yes_ 'a longer name with the same end stays' '[ ! -d "$T/app-tail" ] && git -C "$O" ls-remote --exit-code origin refs/heads/x/feat/tail >/dev/null && ! git -C "$O" ls-remote --exit-code origin refs/heads/feat/tail >/dev/null'
yes_ 'the unmerged and fresh branches stay' 'git -C "$O" rev-parse -q --verify feat/bopen >/dev/null && git -C "$O" rev-parse -q --verify feat/bfresh >/dev/null'
yes_ 'dirty work is untouched'            'grep -q more "$T/app-dirty/dirty.txt"'
yes_ 'untracked work is untouched'        '[ -f "$T/app-untracked/notes.txt" ]'
yes_ 'ignored data is untouched'          '[ -f "$T/app-data/local.db" ]'
yes_ 'the unmerged tree is untouched'     '[ -d "$T/app-open" ] && git -C "$O" rev-parse -q --verify feat/open >/dev/null'
yes_ 'the busy tree is untouched'         '[ -d "$T/app-busy" ]'
yes_ 'the other tool'"'"'s tree is untouched' '[ -d "$T/elsewhere/tree" ]'
yes_ 'exit 0 when nothing failed'         '[ "$rc" = 0 ]'
wantnot 'never --force'                   '--force' "$out"
out=$(cd "$O" && "$AB" worktrees --clean)
wantnot 'a second run has nothing to remove' 'removed  ' "$out"
want 'and says so in its last line'         'app: removed 0;' "$out"
kept() { [ -d "$T/app-$1" ] && git -C "$O" rev-parse -q --verify "feat/$1" >/dev/null; }
yes_ "another session's tree and branch are still there" 'kept theirs && git -C "$O" ls-remote --exit-code --heads origin feat/theirs >/dev/null'
yes_ "another session's branch too, both sides" 'git -C "$O" rev-parse -q --verify feat/btheirs >/dev/null && git -C "$O" ls-remote --exit-code --heads origin feat/btheirs >/dev/null'
yes_ 'and the ones with no proof'           'kept norecord && kept shared && kept review && kept livenow && kept onmac && kept again && kept twin && kept heldlater && [ -d "$T/.hidden" ]'
yes_ 'origin keeps the branch taken from it' '[ ! -d "$T/app-taken" ] && git -C "$O" ls-remote --exit-code --heads origin feat/taken >/dev/null'

echo
echo '--clean <name>: only what is named'
clean() { (cd "$O" && "$AB" worktrees --clean "$@" 2>&1); }
want 'an unknown name stops it all'         'Nothing was removed' "$(clean "$T/app-norecord" feat/nosuch)"
want 'so does the default branch'           'not a worktree or a removable local branch' "$(clean main)"
want 'and an empty name'                    'nothing was done' "$(clean "")"
want 'a revision is not a branch'           'Nothing was removed' "$(clean 'feat/norecord~1')"
want 'nor is HEAD'                          'Nothing was removed' "$(clean HEAD)"
want 'a folder inside the checkout is no selector' 'Nothing was removed' "$(clean feat)"
yes_ 'nothing went'                         'kept norecord'
want 'dirty: refused'                       'the tree is dirty' "$(clean "$T/app-dirty")"
want 'ignored data: refused'                'local.db' "$(clean "$T/app-data")"
want 'unmerged tree: refused'               'not merged into main yet' "$(clean "$T/app-open")"
want 'unmerged branch: refused'             'not merged into main yet' "$(clean feat/bopen)"
want 'an agent started in it: refused'      'an agent is working here' "$(clean "$T/app-busy")"
want 'a live agent wrote there: refused'    'is live and on this branch' "$(clean "$T/app-livenow")"
want 'a live agent on the other machine: refused' 'macbee on mac is live and on this branch' "$(clean feat/onmac)"
want 'and one that changed its name: refused' 'is live and' "$(clean feat/renamed)"
want 'a hidden folder beside the checkout: refused' 'another tool manages this one' "$(clean "$T/.hidden")"
want "a tool's own tree: refused"           'another tool manages this one' "$(clean "$T/.tool/tree")"
yes_ 'all of them are still there'          'kept dirty && kept data && kept open && kept busy && kept livenow && kept onmac && kept renamed && [ -d "$T/.tool/tree" ] && [ -d "$T/.hidden" ]'
out=$(clean "$T/app-norecord")
want 'one I made with no record: goes'      "removed  $T/app-norecord [feat/norecord]  (worktree, branch feat/norecord, origin/feat/norecord; named by you, the board says: no record of who made it)" "$out"
want 'the last line counts names'           'app: removed 1 of the 1 you named (app-norecord)' "$out"
yes_ 'and nothing else went'                'kept theirs && kept shared && kept review'
out=$(clean feat/folder)
want 'a branch with the name of a folder: only that one' 'app: removed 1 of the 1 you named (feat/folder)' "$out"
git -C "$O" branch app-twin main; git clone -q "$T/origin.git" "$O/app-twin" 2>/dev/null
want 'a checkout with the name of a branch: stop' 'both a directory and a branch' "$(clean app-twin)"
yes_ 'the copied branch is still on origin'  '[ ! -d "$T/app-fetched" ] && git -C "$O" ls-remote --exit-code origin refs/heads/feat/fetched >/dev/null'
want 'a tree by its branch, from inside another tree' "removed  $T/app-shared" "$(cd "$T/app-dirty" && "$AB" worktrees --clean feat/shared)"
want 'a tree of another repo, from outside it' "removed  $T/app-review" "$(cd "$T" && "$AB" worktrees --clean "$T/app-review")"

echo
echo 'a Codex daemon: many threads, one pid'
# The daemon: a process of its own, so its session file is the nearest one up the
# tree. The file holds the id of the thread that started last.
cat > "$T/daemon.sh" <<'D'
row() { printf '%s\t%s\t%s\tP\tn\tcodex\t%s\t%s\t-\tseen\n' "$(date +%s)" "$$" "$1" "$2" "$3" >> "$AGENT_BOARD_DIR/history/$(date +%F).tsv"; }
dry() { CODEX_THREAD_ID=$1 CLAUDE_CODE_SESSION_ID=sid-parent "$AB" worktrees --dry-run "${@:2}" | grep '\[feat/thread\]'; }
cd "$O" || exit 1
"$AB" claim --pid "$$" --agent codex --session thr-2 --cwd "$O" >/dev/null
hook 'git worktree add -b feat/thread ../app-thread main' thr-2 "$O" --codex
git worktree add -q -b feat/thread ../app-thread main 2>/dev/null
git -C ../app-thread commit -q --allow-empty -m t; git merge -q --no-ff -m 'merge thread' feat/thread
dry thr-2; dry thr-1
row - app-thread feat/thread
dry thr-2; dry thr-2 feat/thread
sed -i.bak '/\t-\tP\tn\tcodex/d' "$AGENT_BOARD_DIR/history/$(date +%F).tsv"
row thr-1 app main
dry thr-2
D
export -f hook
out=$(AB=$AB O=$O T=$T bash "$T/daemon.sh")
want 'the thread that made it owns it'  "would remove  $T/app-thread" "$(printf '%s' "$out" | sed -n 1p)"
want 'another thread does not'          "skipped  $T/app-thread [feat/thread]  (not yours" "$(printf '%s' "$out" | sed -n '2p')"
want 'a row with no thread id: no proof' "skipped  $T/app-thread" "$(printf '%s' "$out" | sed -n '3p')"
want 'but it does not stop a name'      "would remove  $T/app-thread" "$(printf '%s' "$out" | sed -n '4p')"
want 'two threads on the pid: no proof' 'more than one Codex thread' "$(printf '%s' "$out" | sed -n '5p')"

echo
printf 'passed %s, failed %s\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
