#!/bin/bash
# Verifies `agentboard worktrees --clean` and `--dry-run`: the cleanup the report
# prints for a MERGED-and-clean verdict is run, exactly, and everything else is
# skipped with its reason. It acts only on the local trees and branches the caller
# names, and it never changes origin.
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
# `editing` is what the hooks record for a file written with Edit or apply_patch.
unset CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID
"$AB" claim --pid "$$" --agent claude --session sid-me --name me --cwd "$O" --scope 'mine' >/dev/null
rec() { "$AB" editing "$1" >/dev/null; }
gone_agent() {   # gone_agent <dir> <name>: a session that worked in <dir> and has ended
  local p
  sleep 3000 </dev/null >/dev/null 2>&1 & p=$!; disown "$p"
  "$AB" claim --pid "$p" --agent codex --name "$2" --session "sid-$2" --cwd "$1" >/dev/null
  kill "$p"; while kill -0 "$p" 2>/dev/null; do sleep 0.1; done
}

wt() {   # wt <name> [merge|squash|open] [push]: a sibling worktree on feat/<name>
  git -C "$O" worktree add -q -b "feat/$1" "$T/app-$1" main 2>/dev/null
  printf '%s\n' "$1" > "$T/app-$1/$1.txt"
  rec "$T/app-$1/$1.txt"
  git -C "$T/app-$1" add "$1.txt"; git -C "$T/app-$1" commit -qm "$1"
  [ "${3:-}" = push ] && git -C "$T/app-$1" push -q origin "feat/$1" 2>/dev/null
  case "${2:-merge}" in
    merge)  git -C "$O" merge -q --no-ff -m "merge $1" "feat/$1" ;;
    squash) git -C "$O" merge -q --squash "feat/$1" >/dev/null && git -C "$O" commit -qm "squash $1" ;;
  esac
}

wt plain   merge push    # merged, on origin           -> tree and branch go
wt stacked merge push    # merged, an open PR on it    -> the same
wt local                 # merged, never pushed        -> the same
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
wt busy; fake "$T/app-busy" 'busy in its own tree' >/dev/null
wt self                  # this test is the agent that made it
"$AB" claim --pid "$$" --agent claude --session sid-me --cwd "$T/app-self" >/dev/null
# Branches with no worktree, made in the main checkout.
bo() {   # bo <name> [merge|squash|open] [push]: feat/<name> with one commit, main checked out again
  git -C "$O" checkout -q -b "feat/$1" main
  printf '%s\n' "$1" > "$O/$1.txt"; rec "$O/$1.txt"; git -C "$O" add "$1.txt"; git -C "$O" commit -qm "$1"
  [ "${3:-}" = push ] && git -C "$O" push -q origin "feat/$1" 2>/dev/null
  git -C "$O" checkout -q main
  case "${2:-merge}" in
    merge)  git -C "$O" merge -q --no-ff -m "merge $1" "feat/$1" ;;
    squash) git -C "$O" merge -q --squash "feat/$1" >/dev/null && git -C "$O" commit -qm "squash $1" ;;
  esac
}
bo bmerged                 # merged, never pushed         -> branch -d
bo bsquash squash push     # merged by PR #77, on origin  -> branch -D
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
wt theirs merge push;  gone_agent "$T/app-theirs" builder   # an ended session's, and nobody names it
wt over;               gone_agent "$T/app-over" helper      # an ended session worked on it as well
wt livenow;            LIVEPID=$(fake "$O" 'wrote in a tree, sits in main')
printf '%s\t%s\t-\tP\twriter\tcodex\tapp-livenow\tfeat/livenow\t-\tseen\n' "$(date +%s)" "$LIVEPID" \
  >> "$AGENT_BOARD_DIR/history/$(date +%F).tsv"
wt onmac                                                    # a session on the other machine is on it
wt renamed                                                  # and one there that has another name now
mkdir -p "$AGENT_BOARD_DIR/remote/mac"
printf '[peer]\nlabel = mac\nssh = nowhere.invalid\n' > "$AGENT_BOARD_DIR/machines.local"
printf '%s\tP\t%s\tclaude\tidle\tapp\t%s\t-\t0\n' 77 macbee feat/onmac 88 newname main \
  > "$AGENT_BOARD_DIR/remote/mac/sessions.tsv"
printf '%s\t88\tsid-r\tP\toldname\tclaude\tapp\tfeat/renamed\t-\tseen\n' "$(date +%s)" \
  > "$AGENT_BOARD_DIR/remote/mac/history.tsv"
# Away from the checkout: on another disk, and in hidden directories, where a tool
# keeps its trees. .hidden is beside the checkout.
for d in big/tree .tool/tree .hidden; do
  b=feat/in-${d%/tree}
  mkdir -p "$(dirname "$T/$d")"; git -C "$O" worktree add -q -b "$b" "$T/$d" main 2>/dev/null
  git -C "$T/$d" commit -q --allow-empty -m d; git -C "$O" merge -q --no-ff -m "merge $d" "$b"
done
# origin has an unmerged commit that this clone does not have.
wt tipmoved merge push
git clone -q "$T/origin.git" "$T/second" 2>/dev/null
git -C "$T/second" config user.email s@s; git -C "$T/second" config user.name s
git -C "$T/second" checkout -q feat/tipmoved; git -C "$T/second" commit -q --allow-empty -m 'only on origin'
git -C "$T/second" push -q origin feat/tipmoved 2>/dev/null
# A worktree with the name of another branch, a branch with the ref prefix in its
# own name, and a tag on main with the name of an unmerged branch.
git -C "$O" worktree add -q -b feat/other "$T/app-both" main 2>/dev/null
git -C "$T/app-both" commit -q --allow-empty -m o; git -C "$O" merge -q --no-ff -m 'merge other' feat/other
git -C "$O" branch app-both main
git -C "$O" checkout -q -b demo main; git -C "$O" commit -q --allow-empty -m d
git -C "$O" checkout -q main; git -C "$O" merge -q --no-ff -m 'merge demo' demo
git -C "$O" worktree add -q -b refs/heads/demo "$T/app-odd" main 2>/dev/null
git -C "$T/app-odd" commit -q --allow-empty -m 'not merged'
wt tagged open; git -C "$O" tag feat/tagged main
# A merge commit with a change of its own, on a branch whose one other commit is
# on main by cherry-pick. And a merged branch whose name is another's plus U+00A0.
wt resolved open; R=$(git -C "$O" rev-parse feat/resolved)
echo x > "$O/moves.txt"; git -C "$O" add moves.txt; git -C "$O" commit -qm 'main moves on'
git -C "$T/app-resolved" merge -q --no-ff --no-commit main 2>/dev/null
echo only-here > "$T/app-resolved/resolution.txt"; git -C "$T/app-resolved" add resolution.txt; git -C "$T/app-resolved" commit -qm 'merge main'
git -C "$O" cherry-pick "$R" >/dev/null 2>&1; git -C "$O" push -q origin main
wt nbsp open; git -C "$O" branch $'feat/nbsp\xc2\xa0' main
# A folder in the checkout with the name of a branch.
bo folder; mkdir -p "$O/feat/folder"
REFS=$(git -C "$O" ls-remote origin)                        # origin must read the same at the end

echo 'the report alone removes nothing'
out=$(cd "$O" && "$AB" worktrees)
want 'it still prints the verdicts'   'MERGED and clean -> git worktree remove' "$out"
want 'the branch commands name the main checkout' "git -C $O branch -d feat/plain" "$out"
want 'and the merged branches with no worktree' "branch feat/bmerged (no worktree)  MERGED into main -> git -C $O branch -d feat/bmerged" "$out"
wantnot 'and never a push'            'push' "$out"
yes_ 'and every tree is still there'  '[ -d "$T/app-plain" ]'

echo
echo 'no name: nothing is chosen for the caller'
for a in --clean --dry-run "--clean $O"; do
  out=$(cd "$O" && "$AB" worktrees $a 2>&1); rc=$?
  want "$a: says to name it"          'Name what you made: agentboard worktrees --clean <path|branch>' "$out"
  yes_ "$a: exit 1, nothing removed"  '[ "$rc" = 1 ] && [ -d "$T/app-plain" ] && git -C "$O" rev-parse -q --verify feat/bmerged >/dev/null'
done

echo
echo '--dry-run: the plan for the ones named, nothing done'
NAMES="$T/app-plain feat/stacked $T/app-local feat/squashed feat/dirty feat/untracked feat/data feat/cache
  feat/open feat/busy feat/self feat/httpc feat/tf feat/bmerged feat/bsquash feat/breused feat/blong feat/bpat
  feat/bpromo feat/tipmoved $T/big/tree"
out=$(cd "$O" && "$AB" worktrees --dry-run $NAMES)
want 'a merged, clean tree: would remove'   "would remove  $T/app-plain [feat/plain]  git worktree remove $T/app-plain && git -C $O branch -d feat/plain  (origin/feat/plain stays)" "$out"
want 'squash-merged: -D, as printed'         'branch -D feat/squashed' "$out"
want 'dirty: skipped'                        "skipped  $T/app-dirty [feat/dirty]  (branch merged BUT the tree is dirty" "$out"
want 'untracked: skipped'                    "skipped  $T/app-untracked [feat/untracked]  (branch merged BUT the tree is dirty" "$out"
want 'ignored data: skipped, and named'      "skipped  $T/app-data [feat/data]  (ignored files that are not a cache: local.db" "$out"
want 'ignored cache only: would go'          "would remove  $T/app-cache" "$out"
want 'unmerged: skipped'                     "skipped  $T/app-open [feat/open]  (branch not merged into main yet)" "$out"
want 'another agent in it: skipped'          "skipped  $T/app-busy [feat/busy]  (an agent is working here)" "$out"
want 'my own tree is not "an agent"'         "would remove  $T/app-self" "$out"
want 'untracked .http_cache: not dirty'      "would remove  $T/app-httpc [feat/httpc]  rm -r $T/app-httpc/.http_cache && git worktree remove" "$out"
want 'ignored .terraform: a cache'           "would remove  $T/app-tf [feat/tf]" "$out"
want 'on another disk: would go'             "would remove  $T/big/tree [feat/in-big]" "$out"
want 'branch with no worktree, merged'       "would delete  branch feat/bmerged (no worktree)  git -C $O branch -d feat/bmerged" "$out"
want 'branch merged by PR: -D'               "would delete  branch feat/bsquash (no worktree)  git -C $O branch -D feat/bsquash  (origin/feat/bsquash stays)" "$out"
want 'reused name: left'                     "skipped  branch feat/breused (no worktree)  (MERGED via PR #78 into main BUT it has commits beyond the head of PR #78" "$out"
want 'long-lived lookalike: left'            "skipped  branch feat/blong (no worktree)  (MERGED into main, but origin/feat/blong is still there and no merged PR names it" "$out"
want "a colleague's PR branch: left"         "skipped  branch feat/bpat (no worktree)  (merged via PR #81 by pat, not yours: left for the owner)" "$out"
want 'a promotion branch: left'              "skipped  branch feat/bpromo (no worktree)  (merged, but PRs have been merged into it (a promotion branch?) — left)" "$out"
wantnot 'no push in any plan'                'push' "$out"
wantnot 'what is not named is not in it'     'feat/theirs' "$out"
want 'the last line counts names'            'app: would remove 12 of the 21 you named (' "$out"
yes_ 'nothing was removed'                   '[ -d "$T/app-plain" ] && git -C "$O" rev-parse -q --verify feat/plain >/dev/null'
yes_ '--clean --dry-run is a dry run too'    '(cd "$O" && "$AB" worktrees --clean --dry-run feat/plain) | grep -q "would remove" && [ -d "$T/app-plain" ]'
out=$(cd "$T/app-self" && "$AB" worktrees --dry-run feat/self)
want 'refuses the tree under the cursor' "skipped  $T/app-self [feat/self]  (you are standing in it: cd out of $T/app-self first (cd $O), then run it again)" "$out"

echo
echo '--clean: a name that is not exact stops the run'
clean() { (cd "$O" && "$AB" worktrees --clean "$@" 2>&1); }
kept() { local n; for n; do [ -d "$T/app-$n" ] && git -C "$O" rev-parse -q --verify "feat/$n" >/dev/null || return 1; done; }
want 'an unknown name'                      'Nothing was removed' "$(clean "$T/app-plain" feat/nosuch)"
want 'the default branch'                   'not a worktree or a removable local branch' "$(clean feat/plain main)"
want 'an empty name'                        'nothing was done' "$(clean feat/plain "")"
want 'a revision is not a branch'           'Nothing was removed' "$(clean feat/plain 'feat/local~1')"
want 'nor is HEAD'                          'Nothing was removed' "$(clean feat/plain HEAD)"
want 'a folder inside the checkout'         'Nothing was removed' "$(clean feat/plain feat)"
git -C "$O" branch app-twin main; git clone -q "$T/origin.git" "$O/app-twin" 2>/dev/null
want 'a checkout with the name of a branch' 'both a directory and a branch' "$(clean feat/plain app-twin)"
git -C "$O/app-twin" branch feat/twin; git -C "$O" branch feat/twin main
want 'and with a branch both repos have'    'both a directory and a branch' "$(clean app-twin feat/twin)"
yes_ 'which is still in both'               'git -C "$O" show-ref -q --verify refs/heads/feat/twin && git -C "$O/app-twin" show-ref -q --verify refs/heads/feat/twin'
yes_ 'the good name beside it did not go'   'kept plain local'
want 'a lone carriage return'               'nothing was done' "$(clean $'\r')"
want 'a newline does not make two names'    'nothing was done' "$(clean $'feat/plain\nfeat/local')"
want 'a folder and a branch, from outside the repo' 'both a directory and a branch' "$(cd "$T" && "$AB" worktrees --clean app app-both 2>&1)"
yes_ 'and that folder is still there'       '[ -d "$T/app-both" ] && git -C "$O" rev-parse -q --verify feat/other >/dev/null'
out=$(clean demo)
want 'a branch, not one that has refs/heads/ in its name' 'app: removed 1 of the 1 you named (demo)' "$out"
yes_ 'and the odd one is still there'       '[ -d "$T/app-odd" ] && git -C "$O" show-ref -q --verify refs/heads/refs/heads/demo'
want 'a tag with the name of an unmerged branch does not make it merged' 'not merged into main yet' "$(clean feat/tagged)"
yes_ 'git cherry alone calls feat/resolved landed' '[ "$(git -C "$O" cherry origin/main feat/resolved | cut -c1 | sort -u)" = - ]'
want 'a merge commit with its own change is not on main' 'not merged into main yet' "$(clean feat/resolved)"
want 'a merged branch with nearly the same name does not count' 'not merged into main yet' "$(clean feat/nbsp)"
yes_ 'and both are still there'             'kept resolved nbsp'
out=$(clean feat/folder)
want 'a branch with the name of a folder: only that one' 'app: removed 1 of the 1 you named (feat/folder)' "$out"
yes_ 'and nothing else went'                'kept plain local theirs'

echo
echo '--clean: refused, named or not'
want 'an agent started in it'               'an agent is working here' "$(clean "$T/app-busy")"
want 'a live agent wrote there'             'is live and on this branch' "$(clean "$T/app-livenow")"
want 'a live agent on the other machine'    'macbee on mac is live and on this branch' "$(clean feat/onmac)"
want 'and one that changed its name'        'is live and' "$(clean feat/renamed)"
want 'a hidden folder beside the checkout'  'another tool manages this one' "$(clean "$T/.hidden")"
want "a tool's own tree"                    'another tool manages this one' "$(clean "$T/.tool/tree")"
want 'an unmerged branch'                   'not merged into main yet' "$(clean feat/bopen)"
want 'a branch with no commits of its own'  'no commits of its own' "$(clean feat/bfresh)"
yes_ 'all of them are still there'          'kept busy livenow onmac renamed && [ -d "$T/.tool/tree" ] && [ -d "$T/.hidden" ] && git -C "$O" rev-parse -q --verify feat/bopen >/dev/null && git -C "$O" rev-parse -q --verify feat/bfresh >/dev/null'

echo
echo '--clean: the ones named go, local only'
out=$(clean $NAMES); rc=$?
want 'removes worktree and branch'        "removed  $T/app-plain [feat/plain]  (worktree, branch feat/plain; origin/feat/plain stays)" "$out"
yes_ 'the tree is gone'                   '[ ! -d "$T/app-plain" ]'
yes_ 'the local branch is gone'           '! git -C "$O" rev-parse -q --verify feat/plain >/dev/null'
want 'never pushed: no word on origin'    "removed  $T/app-local [feat/local]  (worktree, branch feat/local)" "$out"
want 'squash-merged goes with -D'         "removed  $T/app-squashed [feat/squashed]" "$out"
want 'a cache does not hold a tree back'  "removed  $T/app-cache [feat/cache]" "$out"
want 'my own tree goes'                   "removed  $T/app-self [feat/self]" "$out"
want 'the http cache does not hold it back' "removed  $T/app-httpc [feat/httpc]" "$out"
want 'the terraform cache neither'        "removed  $T/app-tf [feat/tf]" "$out"
want 'branch-only: deleted'               "removed  branch feat/bmerged (no worktree)  (branch feat/bmerged)" "$out"
want 'branch-only by PR: local only'      "removed  branch feat/bsquash (no worktree)  (branch feat/bsquash; origin/feat/bsquash stays)" "$out"
yes_ 'the left branches are left'         'for b in breused blong bpat bpromo; do git -C "$O" rev-parse -q --verify "feat/$b" >/dev/null || exit 1; done'
yes_ 'dirty work is untouched'            'grep -q more "$T/app-dirty/dirty.txt"'
yes_ 'untracked work is untouched'        '[ -f "$T/app-untracked/notes.txt" ]'
yes_ 'ignored data is untouched'          '[ -f "$T/app-data/local.db" ]'
yes_ 'the unmerged tree is untouched'     'kept open'
yes_ 'exit 0 when nothing failed'         '[ "$rc" = 0 ]'
wantnot 'never --force'                   '--force' "$out"
want 'the last line counts names'         'app: removed 12 of the 21 you named (' "$out"
yes_ "another session's tree, not named, is still there" 'kept theirs over'
want 'a tree by its branch, from inside another tree' "removed  $T/app-over" "$(cd "$T/app-dirty" && "$AB" worktrees --clean feat/over)"
want 'a tree of another repo, from outside it' "removed  $T/app-theirs" "$(cd "$T" && "$AB" worktrees --clean "$T/app-theirs")"
yes_ 'origin is exactly as it was'        '[ "$(git -C "$O" ls-remote origin)" = "$REFS" ]'

echo
echo 'a Codex daemon: many threads, one pid'
# A thread that worked on the branch and is not the caller is another live agent,
# although its pid is the caller's own.
cat > "$T/daemon.sh" <<'D'
row() { printf '%s\t%s\t%s\tP\tn\tcodex\tapp-thread\tfeat/thread\t-\tseen\n' "$(date +%s)" "$$" "$1" >> "$AGENT_BOARD_DIR/history/$(date +%F).tsv"; }
dry() { CODEX_THREAD_ID=$1 CLAUDE_CODE_SESSION_ID=sid-parent "$AB" worktrees --dry-run feat/thread | head -1; }
cd "$O" || exit 1
"$AB" claim --pid "$$" --agent codex --session thr-2 --cwd "$O" >/dev/null
git worktree add -q -b feat/thread ../app-thread main 2>/dev/null
git -C ../app-thread commit -q --allow-empty -m t; git merge -q --no-ff -m 'merge thread' feat/thread
row thr-2; dry thr-2; dry thr-1
D
out=$(AB=$AB O=$O T=$T bash "$T/daemon.sh")
want 'the thread that worked on it: goes' "would remove  $T/app-thread" "$(printf '%s' "$out" | sed -n 1p)"
want 'another thread of that pid: refused' 'is live and on this branch' "$(printf '%s' "$out" | sed -n 2p)"

echo
printf 'passed %s, failed %s\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
