#!/bin/bash
# Interactive branch status viewer / rebaser.
#
# Shows one line per local branch with:
#   - ahead/behind vs its target branch (where it should be merged)
#   - target branch name. Stored in git config as branch.<name>.rebaseTarget, defaults to its
#     upstream, or to origin/<default branch> if that's its own remote branch or is gone
#   - ahead/behind vs its remote branch: its push destination per git config, else origin/<name>
#   - worktree state (staged / unstaged / untracked / rebase in progress)
#
# Keys:
#   ↑/↓ or k/j   move
#   ←/→          scroll the columns horizontally (0 resets)
#   r            rebase selected branch onto its target with --update-refs
#                (refused for locked and keep/* branches)
#   R            rebase only the selected branch onto its target (no update-refs,
#                works on locked and keep/* branches too)
#   a            rebase all leaf branches onto their target with --update-refs
#                (independent stacks in parallel, $REBASE_ALL_JOBS at a time, default 5),
#                skipping locked and keep/* branches. A stack whose branches target each other
#                is rebased as a whole onto the target of its lowest branch
#   L            lock/unlock the selected branch (🔒): r and a never touch it.
#                Stored in git config as branch.<name>.rebaseLocked
#
# With --update-refs, locked and keep/* branches stacked below the rebased one are
# left where they are (their update-ref lines are dropped from the rebase todo).
#   o            rebase selected branch onto a branch you pick (type to filter)
#   F2           settings menu: visible columns and their order (saved in git config --global
#                rebaseAll.hiddenColumns / rebaseAll.columnOrder)
#   d            delete the selected branch, its worktree and its remote branch (never
#                origin/<default>). Asks first, unless the branch is exactly on its target
#                with no local changes or ignored files (except those in $GIT_REBASE_ALL_REGENERATABLE)
#   u            set the selected branch's upstream, the default target (type to filter)
#   p            set the selected branch's push remote, stored as branch.<name>.pushRemote
#                ("(default)" unsets it: remote.pushDefault, else the upstream's remote)
#   t            set the selected branch's target branch (type to filter; picking the
#                default resets it)
#   f            fetch --all --prune (in the background), then reload
#   l            reload the branch list and statuses
#   q            quit
#
# When a new version of this script is on disk (checked when the terminal gets the focus and
# before each action), a message is shown and only q works.
#
# Branches not checked out anywhere are rebased in a temporary worktree, so your
# current checkout is never touched. Failed rebases are aborted and the error is
# shown on the branch's line.

# The whole script is wrapped in { ...; exit; } so bash reads it entirely before
# running anything: editing this file while it runs can't affect the running instance.
{

if ! git rev-parse --is-inside-work-tree &>/dev/null; then
    echo "Not inside a git repository."
    exit 1
fi

DEFAULT_BRANCH=$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null)
DEFAULT_BRANCH=${DEFAULT_BRANCH#origin/}
DEFAULT_BRANCH=${DEFAULT_BRANCH:-develop}
BASE="origin/$DEFAULT_BRANCH"
CURRENT_BRANCH=$(git rev-parse --abbrev-ref HEAD)
SCRIPT=$(readlink -f "${BASH_SOURCE[0]}")
SCRIPT_SUM=$(cksum <"$SCRIPT")
WORKTREE_SH=${SCRIPT%/*}/git-worktree.sh

R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' B=$'\e[34m' C=$'\e[36m' D=$'\e[2m' BOLD=$'\e[1m' N=$'\e[0m'
HL=$'\e[48;5;237m' # selected-line background

shopt -s extglob
declare -a branches
US=$'\x1f' # separates the status cells (vs target, vs remote, worktree)

# Optional columns; hidden ones are stored globally in git config rebaseAll.hiddenColumns
COLS=(vstarget target remote worktree path action)
declare -A COL_NAME=([vstarget]="vs target" [target]="target branch" [remote]="vs remote" [worktree]="worktree state"
    [path]="checked out at" [action]="last action")
declare -A hidden
for c in $(git config --global rebaseAll.hiddenColumns); do hidden[$c]=1; done
# Column order is stored in rebaseAll.columnOrder; unknown names are dropped, new columns appended
declare -a ordered=()
declare -A seen=()
for c in $(git config --global rebaseAll.columnOrder); do
    [[ -n ${COL_NAME[$c]} && -z ${seen[$c]} ]] && ordered+=("$c") && seen[$c]=1
done
for c in "${COLS[@]}"; do [[ -n ${seen[$c]} ]] || ordered+=("$c"); done
COLS=("${ordered[@]}")
unset ordered seen
declare -A upstream track target default_target wt_path status msg msg_time locked

# Last action results and statuses survive restarts, per repository
STATE_FILE="$(git rev-parse --path-format=absolute --git-common-dir)/git-rebase-all.state"

# File format, one line per entry: <msg|status> TAB <branch> TAB <epoch> TAB <text>
load_state() {
    local kind b t text
    [[ -f $STATE_FILE ]] || return
    while IFS=$'\t' read -r kind b t text; do
        case $kind in
            msg) msg[$b]=$text msg_time[$b]=$t ;;
            status) [[ $text == *"$US"*"$US"* ]] && status[$b]=$text ;; # 3 cells
        esac
    done <"$STATE_FILE"
}

# Saves only finished results (those with a time), for branches that still exist
save_state() {
    local b
    {
        for b in "${branches[@]}"; do
            [[ -n ${msg_time[$b]} && -z ${busy[$b]} ]] && printf 'msg\t%s\t%s\t%s\n' "$b" "${msg_time[$b]}" "${msg[$b]}"
            [[ -n ${status[$b]} ]] && printf 'status\t%s\t0\t%s\n' "$b" "${status[$b]}"
        done
    } >"$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"
}

# "5m ago"-style age of a result in $REPLY, empty if under a minute
age() {
    local d=$((EPOCHSECONDS - $1))
    REPLY=""
    if ((d < 60)); then return
    elif ((d < 3600)); then REPLY="$((d / 60))m ago"
    elif ((d < 86400)); then REPLY="$((d / 3600))h ago"
    else REPLY="$((d / 86400))d ago"
    fi
}
sel=0 top=0 hoff=0 header_msg=""
outdated="" version_changed="" in_main=""

# ---------------------------------------------------------------- data

load_branches() {
    load_locks
    branches=()
    upstream=() track=() target=() default_target=()
    local b up k v
    # Target branches set explicitly in branch.<name>.rebaseTarget
    while read -r k v; do
        k=${k#branch.}
        target[${k%.rebasetarget}]=$v
    done < <(git config --get-regexp '^branch\..*\.rebasetarget$')
    local ahead behind
    local push
    while IFS='|' read -r b up push; do
        branches+=("$b")
        # Target: branch.<name>.rebaseTarget, else the upstream, else the default branch.
        # An upstream that is the branch's own remote branch, or is gone, is not a target
        default_target[$b]=$BASE
        [[ -n $up && $up != "$push" && $up != */"$b" ]] && git rev-parse -q --verify "$up^{commit}" &>/dev/null &&
            default_target[$b]=$up
        [[ -n ${target[$b]} ]] || target[$b]=${default_target[$b]}
        # Remote branch: where git config says `git push` goes (pushRemote, push.default, ...),
        # else origin/<name>
        upstream[$b]="" track[$b]=""
        [[ -n $push ]] || push=origin/$b
        git show-ref --verify --quiet "refs/remotes/$push" || continue
        upstream[$b]=$push
        read -r ahead behind < <(git rev-list --left-right --count "$b...$push" 2>/dev/null)
        ((ahead)) && track[$b]="ahead $ahead"
        ((behind)) && track[$b]+="${track[$b]:+, }behind $behind"
    done < <(git for-each-ref --format='%(refname:short)|%(upstream:short)|%(push:short)' refs/heads)
    load_worktrees
}

# Also called right before deleting or rebasing: worktrees may have changed since the last reload
load_worktrees() {
    local k v p
    wt_path=()
    WT_ROOT=""
    while read -r k v; do
        case $k in
            worktree)
                p=$v
                # the first entry is the main worktree; paths are shown relative to its parent
                [[ -z $WT_ROOT ]] && WT_ROOT=${p%/*} MAIN_WT=$p
                ;;
            branch) wt_path[${v#refs/heads/}]=$p ;;
        esac
    done < <(git worktree list --porcelain)
}

# Print text padded to width, wrapped in a color
cell() {
    local pad=$(($2 - ${#3}))
    ((pad < 0)) && pad=0
    printf '%s%s%*s%s' "$1" "$3" "$pad" "" "$N"
}

# vs_ref <ref> <branch> <equal-text>: ahead/behind of branch vs ref, sets $color and $txt
vs_ref() {
    local behind ahead
    read -r behind ahead < <(git rev-list --left-right --count "$1...$2" 2>/dev/null)
    if [[ -z $ahead ]]; then
        color=$R txt="?"
    elif (( ahead == 0 && behind == 0 )); then
        color=$D txt=$3
    elif (( ahead == 0 )); then
        color=$D txt="merged ↓$behind"
    elif (( behind == 0 )); then
        color=$G txt="↑$ahead ✓"
    else
        color=$Y txt="↑$ahead ↓$behind"
    fi
}

# cellv <var> <color> <width> <text>: like cell, but stores into <var> (no subshell)
cellv() {
    local pad=$(($3 - ${#4}))
    ((pad < 0)) && pad=0
    printf -v "$1" '%s%s%*s%s' "$2" "$4" "$pad" "" "$N"
}

compute_status() {
    local b=$1 s txt color
    # vs target
    vs_ref "${target[$b]}" "$b" "= target"
    [[ $txt == "?" ]] && txt="target missing"
    s=$(cell "$color" 14 "$txt")

    # vs remote (upstream)
    local tr=${track[$b]}
    if [[ -z ${upstream[$b]} ]]; then
        color=$D txt="-"
    elif [[ $tr == gone ]]; then
        color=$R txt="upstream gone"
    elif [[ -z $tr ]]; then
        color=$G txt="pushed"
    else
        tr=${tr//ahead /↑}; tr=${tr//behind /↓}; tr=${tr//,/}
        color=$Y txt="$tr"
    fi
    s+="$US$(cell "$color" 13 "$txt")"

    # worktree
    local p=${wt_path[$b]}
    if [[ -z $p ]]; then
        color=$D txt="-"
    else
        local gd staged=0 unstaged=0 untracked=0 line
        gd=$(git -C "$p" rev-parse --absolute-git-dir 2>/dev/null)
        if [[ -d $gd/rebase-merge || -d $gd/rebase-apply ]]; then
            color=$R txt="REBASING"
        else
            while IFS= read -r line; do
                if [[ ${line:0:2} == '??' ]]; then
                    ((untracked++))
                else
                    [[ ${line:0:1} != ' ' ]] && ((staged++))
                    [[ ${line:1:1} != ' ' ]] && ((unstaged++))
                fi
            done < <(git -C "$p" status --porcelain 2>/dev/null)
            if (( staged + unstaged + untracked == 0 )); then
                color=$G txt="clean"
            else
                txt=""
                (( staged )) && txt+="+$staged "
                (( unstaged )) && txt+="~$unstaged "
                (( untracked )) && txt+="?$untracked"
                color=$Y
            fi
        fi
    fi
    s+="$US$(cell "$color" 12 "$txt")"
    status[$b]=$s
}

# Reload the branch list right away; statuses are computed in the background.
refresh() {
    local cur=${branches[sel]}
    load_branches
    local b i=0
    sel=0
    for b in "${branches[@]}"; do
        [[ $b == "$cur" ]] && sel=$i
        ((i++))
    done
    [[ -n $STATUS_PID ]] && kill "$STATUS_PID" 2>/dev/null
    async_status "${branches[@]}"
    STATUS_PID=$!
}

# Compute the status of the given branches in the background, 8 at a time.
# Each result is posted as it's ready and picked up by collect_results.
async_status() {
    (($#)) || return
    (
        n=0
        for b in "$@"; do
            (compute_status "$b" && post "$b" status "${status[$b]}") &
            if ((++n >= 8)); then
                wait -n
                ((n--))
            fi
        done
        wait
    ) </dev/null &>/dev/null &
}

# ---------------------------------------------------------------- rebase

# do_rebase <branch> <onto> <simple|refs>
do_rebase() {
    local b=$1 onto=$2 extra=() out err dir tmp="" excl="" o
    if [[ $3 == refs ]]; then
        # Interactive only so we can drop the update-ref lines of protected branches
        excl="$JOBDIR/excl.$BASHPID.$RANDOM"
        for o in "${branches[@]}"; do
            [[ $o != "$b" ]] && protected "$o" && printf '%s refs/heads/%s\n' update-ref "$o" u "$o"
        done >"$excl"
        extra=(-i --update-refs)
    fi

    dir=${wt_path[$b]}
    if [[ -n $dir ]]; then
        if [[ -n $(git -C "$dir" status --porcelain --untracked-files=no) ]]; then
            msg[$b]="${R}✗ worktree $dir has uncommitted changes${N}"
            return 1
        fi
    else
        tmp=$(mktemp -d "${TMPDIR:-/tmp}/git-rebase-XXXXXX")
        if ! out=$(git worktree add -q "$tmp" "$b" 2>&1); then
            rm -rf "$tmp"
            msg[$b]="${R}✗ $(tail -n1 <<<"$out")${N}"
            return 1
        fi
        dir=$tmp
    fi

    local rc=0
    if out=$(GIT_SEQUENCE_EDITOR="f() { grep -vxF -f '$excl' \"\$1\" >\"\$1.tmp\"; mv \"\$1.tmp\" \"\$1\"; }; f" \
        git -C "$dir" rebase "${extra[@]}" "$onto" 2>&1); then
        msg[$b]="${G}✓ rebased onto $onto${N}"
    else
        rc=1
        err=$(grep -m1 -E '^(CONFLICT|error|fatal)' <<<"$out")
        [[ -z $err ]] && err=$(grep -v '^\s*$' <<<"$out" | tail -n1)
        git -C "$dir" rebase --abort &>/dev/null
        if [[ $err == CONFLICT* ]]; then
            msg[$b]="${R}✗ onto $onto: CONFLICT${N}"
        else
            msg[$b]="${R}✗ onto $onto: $err (aborted)${N}"
        fi
    fi

    [[ -n $tmp ]] && git worktree remove --force "$tmp" &>/dev/null
    [[ -n $excl ]] && rm -f "$excl"
    return $rc
}

# ---------------------------------------------------------------- background jobs
#
# Rebases run in background subshells. They report back by writing small
# result files (branch, state, message) into $JOBDIR; the UI loop polls them.

JOBDIR=$(mktemp -d "${TMPDIR:-/tmp}/git-rebase-jobs-XXXXXX")
declare -A busy

# post <branch> <busy|done> <message>   (called from background jobs)
post() {
    local f
    [[ -d $JOBDIR ]] || return # the UI already quit
    f="$JOBDIR/$(date +%s%N).$BASHPID.$RANDOM"
    printf '%s\n%s\n%s' "$1" "$2" "$3" >"$f.tmp"
    mv "$f.tmp" "$f.res"
}

# Apply results posted by background jobs. Returns 0 if anything changed.
collect_results() {
    local f b state m changed=1 done_branches=() need_refresh=false
    for f in "$JOBDIR"/*.res; do
        [[ -e $f ]] || break
        { read -r b; read -r state; IFS= read -r m; } <"$f"
        rm -f "$f"
        changed=0
        if [[ -z $b ]]; then # job-level event, not about one branch
            case $state in
                leaves) [[ $header_msg == *"finding leaf"* ]] && header_msg="" ;;
                fetched) header_msg=$m need_refresh=true ;;
            esac
            continue
        fi
        if [[ $state == status ]]; then
            status[$b]=$m
            continue
        fi
        msg[$b]=$m
        if [[ $state == busy ]]; then
            busy[$b]=1
            unset 'msg_time[$b]'
        else
            unset 'busy[$b]'
            msg_time[$b]=$EPOCHSECONDS
            done_branches+=("$b")
        fi
        changed=0
    done
    ((${#done_branches[@]})) && save_state
    if $need_refresh; then
        refresh
    elif ((${#done_branches[@]})); then
        load_branches
        async_status "${done_branches[@]}"
    fi
    return $changed
}

STATUS_PID=""
# Running jobs, not counting the background status refresh
running_jobs() { jobs -rp | grep -cvxF "${STATUS_PID:-none}"; }
loading_status() { [[ -n $STATUS_PID ]] && jobs -rp | grep -qxF "$STATUS_PID"; }

# Locks live in the repo config as branch.<name>.rebaseLocked=true
load_locks() {
    local k v
    locked=()
    while read -r k v; do
        [[ $v == true ]] || continue
        k=${k#branch.}
        locked[${k%.rebaselocked}]=1
    done < <(git config --get-regexp '^branch\..*\.rebaselocked$')
}

# Locked and keep/* branches are only rebased explicitly (R / o)
protected() { [[ $1 == keep/* || -n ${locked[$1]} ]]; }

toggle_lock() {
    local b=${branches[sel]}
    [[ -z $b ]] && return
    if [[ -n ${locked[$b]} ]]; then
        git config --unset "branch.$b.rebaseLocked"
        unset 'locked[$b]'
    else
        git config "branch.$b.rebaseLocked" true
        locked[$b]=1
    fi
}

# run_rebase <onto> <simple|refs>: rebase the selected branch, onto its target if <onto> is empty
run_rebase() {
    local b=${branches[sel]} onto=$1 mode=$2
    [[ -z $b ]] && return
    load_worktrees
    onto=${onto:-${target[$b]}}
    if [[ $mode == refs ]] && protected "$b"; then
        msg[$b]="${Y}✗ not rebased: $([[ $b == keep/* ]] && echo 'keep/ branch' || echo '🔒 locked') (R rebases it alone)${N}"
        unset 'msg_time[$b]'
        return
    fi
    if [[ -n ${busy[$b]} ]]; then
        msg[$b]="${Y}… already busy, wait for it to finish${N}"
        return
    fi
    busy[$b]=1
    unset 'msg_time[$b]'
    msg[$b]="${C}… rebasing onto $onto${N}"
    (
        do_rebase "$b" "$onto" "$mode"
        post "$b" done "${msg[$b]}"
    ) </dev/null &>/dev/null &
}

# Is <ref> a local branch that `a` may move?
movable() { git show-ref --verify --quiet "refs/heads/$1" && ! protected "$1"; }

# stack_target <branch>: what `a` rebases <branch> onto, in $REPLY. Local targets it is stacked
# on are moved along by --update-refs, so skip them down to the target of the whole stack
stack_target() {
    local i
    REPLY=${target[$1]}
    for ((i = 0; i < 50; i++)); do
        [[ $REPLY != "$1" ]] && movable "$REPLY" &&
            git merge-base --is-ancestor "$REPLY" "$1" 2>/dev/null || return
        REPLY=${target[$REPLY]}
    done
}

# Number of local branches in the target chain of <branch>, in $REPLY
target_depth() {
    local t=${target[$1]}
    REPLY=0
    while ((REPLY < 50)) && movable "$t"; do
        ((REPLY++))
        t=${target[$t]}
    done
}

# Max number of leaf stacks rebased at the same time by `a`
REBASE_ALL_JOBS=${REBASE_ALL_JOBS:-5}

rebase_leaf() {
    stack_target "$1" # computed now: an earlier rebase may have moved the branches below
    local onto=$REPLY
    post "$1" busy "${C}… rebasing onto $onto (update-refs)${N}"
    do_rebase "$1" "$onto" refs
    post "$1" done "${msg[$1]}"
}

# One job that rebases every leaf branch. --update-refs moves shared parent refs,
# so leaves sharing a parent branch are put in the same group and rebased
# sequentially; independent groups run in parallel, $REBASE_ALL_JOBS at a time.
rebase_all_leaves() {
    header_msg="${C}a: finding leaf branches…${N}"
    load_worktrees
    (
        local b other is_leaf leaves=() eligible=()
        for b in "${branches[@]}"; do
            protected "$b" || eligible+=("$b")
        done
        for b in "${eligible[@]}"; do
            [[ -n ${busy[$b]} ]] && continue
            is_leaf=true
            if ! git merge-base --is-ancestor "$b" "$BASE" 2>/dev/null &&
                ! git merge-base --is-ancestor "$b" "${target[$b]}" 2>/dev/null; then
                for other in "${eligible[@]}"; do
                    [[ $b == "$other" ]] && continue
                    if git merge-base --is-ancestor "$b" "$other" 2>/dev/null &&
                        [[ $(git rev-parse "$b") != $(git rev-parse "$other") ]]; then
                        is_leaf=false
                        break
                    fi
                done
            fi
            $is_leaf && leaves+=("$b") && post "$b" busy "${C}… queued (a)${N}"
        done
        post "" leaves ""

        # Leaves whose target is a local branch that moves separately wait for all the others
        local early=() late=()
        for b in "${leaves[@]}"; do
            stack_target "$b"
            if movable "$REPLY"; then
                target_depth "$b"
                late+=("$REPLY $b")
            else
                early+=("$b")
            fi
        done
        leaves=("${early[@]}")

        # Group leaves that share an eligible parent branch (union by relabelling)
        local -A group owner
        local l g og
        for b in "${leaves[@]}"; do
            group[$b]=$b
            for other in "${eligible[@]}"; do
                [[ $b == "$other" ]] && continue
                git merge-base --is-ancestor "$other" "$b" 2>/dev/null || continue
                git merge-base --is-ancestor "$other" "$BASE" 2>/dev/null && continue
                if [[ -n ${owner[$other]} ]]; then
                    og=${group[${owner[$other]}]} g=${group[$b]}
                    if [[ $og != "$g" ]]; then
                        for l in "${!group[@]}"; do
                            [[ ${group[$l]} == "$og" ]] && group[$l]=$g
                        done
                    fi
                else
                    owner[$other]=$b
                fi
            done
        done

        for g in $(printf '%s\n' "${group[@]}" | sort -u); do
            while (($(jobs -rp | wc -l) >= REBASE_ALL_JOBS)); do wait -n; done
            (
                for b in "${leaves[@]}"; do
                    [[ ${group[$b]} == "$g" ]] || continue
                    rebase_leaf "$b"
                done
            ) &
        done
        wait
        ((${#late[@]})) && while read -r _ b; do rebase_leaf "$b"; done < <(printf '%s\n' "${late[@]}" | sort -n)
    ) </dev/null &>/dev/null &
}

# ---------------------------------------------------------------- UI

# render <header> <lines-array-name> <selected-index> <top-var-name>
render() {
    local header=$1 s=$3 subheader=${5:-}
    local -n _lines=$2 _top=$4
    local rows h i out
    rows=$(tput lines)
    h=$((rows - 2))
    [[ -n $subheader ]] && ((h--))
    (( h < 1 )) && h=1
    (( s < _top )) && _top=$s
    (( s >= _top + h )) && _top=$((s - h + 1))
    (( _top < 0 )) && _top=0

    out=$'\e[H'"$header"$'\e[K\n'
    [[ -n $subheader ]] && out+="$subheader"$'\e[K\n'
    for ((i = _top; i < ${#_lines[@]} && i < _top + h; i++)); do
        if (( i == s )); then
            # Re-apply the background after every color reset inside the line,
            # and let \e[K paint the rest of the row with it.
            out+="${HL}${C}${BOLD}❯${N}${HL} ${_lines[i]//"$N"/"$N$HL"}"$'\e[K'"${N}"$'\n'
        else
            out+="  ${_lines[i]}"$'\e[K\n'
        fi
    done
    out+=$'\e[J'
    printf '%s' "$out"
}

# skip_visible <n> <string>: drop the first n visible characters of a string,
# keeping its color escape codes. Result in $REPLY.
ESC_RE=$'^\e\\[[0-9;]*[A-Za-z]'
skip_visible() {
    local n=$1 s=$2 i=0 len=${#2} out=""
    while ((n > 0 && i < len)); do
        if [[ ${s:i:1} == $'\e' && ${s:i} =~ $ESC_RE ]]; then
            out+=${BASH_REMATCH[0]}
            ((i += ${#BASH_REMATCH[0]}))
        else
            ((i++, n--))
        fi
    done
    REPLY=$out${s:i}
}

LOADING_CELL=$(cell "$D" 14 "loading…") EMPTY13=$(cell "" 13 "") EMPTY12=$(cell "" 12 "")
draw_main() {
    local -a lines
    local b w=10 pw=15 tw=6 mark lock name path
    local -A shown_path shown_action
    local aw=11 act plain # "last action" is as wide as its longest value
    for b in "${branches[@]}"; do
        (( ${#b} > w )) && w=${#b}
        act=${msg[$b]}
        if [[ -n ${msg_time[$b]} ]]; then
            age "${msg_time[$b]}"
            [[ -n $REPLY ]] && act+=" ${D}$REPLY${N}"
        fi
        shown_action[$b]=$act
        plain=${act//$'\e'\[+([0-9;])m/} # visible width, without color codes
        (( ${#plain} > aw )) && aw=${#plain}
        path=${wt_path[$b]:-}
        if [[ -n $path && $path == "$WT_ROOT"/* ]]; then
            path=${path#"$WT_ROOT"/}
        elif [[ $path == "$HOME"* ]]; then
            path="~${path#"$HOME"}"
        fi
        shown_path[$b]=$path
        (( ${#path} > pw )) && pw=${#path}
        (( ${#target[$b]} > tw )) && tw=${#target[$b]}
    done
    (( tw > 50 )) && tw=50
    (( w > 50 )) && w=50
    (( pw > 50 )) && pw=50
    # Columns right of the branch name scroll horizontally; "‹" marks hidden text.
    local scroll_mark="  " sub
    ((hoff)) && scroll_mark=" ${D}‹${N}"
    local -A hcell=([vstarget]="$(cell "" 14 "vs target")" [target]="$(cell "" "$tw" "target")" [remote]="$(cell "" 13 "vs remote")"
        [worktree]="$(cell "" 12 worktree)" [path]="$(cell "" "$pw" "checked out at")" [action]="$(cell "" "$aw" "last action")")
    local col hdr="" notes=""
    for col in "${COLS[@]}"; do
        [[ -n ${hidden[$col]} ]] || hdr+="${hdr:+ }${hcell[$col]}"
    done
    [[ -z ${hidden[path]} ]] && notes+="  ${D}(paths relative to ${WT_ROOT/#$HOME/\~}/)${N}"
    [[ -z ${hidden[worktree]} ]] && notes+="  ${D}(worktree: +staged ~unstaged ?untracked)${N}"
    skip_visible "$hoff" "${BOLD}${hdr}${N}${notes}"
    sub=$REPLY
    for b in "${branches[@]}"; do
        mark=" "
        # "*" = checked out in a worktree: green if it's this one; a bold red "!" if the
        # worktree path doesn't match the branch name (as git-worktree.sh would create it)
        if [[ $b == "$CURRENT_BRANCH" ]]; then
            mark="${G}*${N}"
        elif [[ -n ${wt_path[$b]} ]]; then
            if [[ ${wt_path[$b]} == "$MAIN_WT" || ${wt_path[$b]} == "$WT_ROOT/$b" ]]; then
                mark="*"
            else
                mark="${R}${BOLD}!${N}"
            fi
        fi
        name=$b
        (( ${#name} > w )) && name="${name:0:w-1}…"
        path=${shown_path[$b]}
        (( ${#path} > pw )) && path="…${path: -pw+1}"
        local -A rc=()
        if [[ -n ${status[$b]} ]]; then
            IFS=$US read -r rc[vstarget] rc[remote] rc[worktree] <<<"${status[$b]}"
        else
            rc=([vstarget]="$LOADING_CELL" [remote]="$EMPTY13" [worktree]="$EMPTY12")
        fi
        local tg=${target[$b]} tcolor=$D
        [[ $tg != "$BASE" ]] && tcolor=$C # non-default target stands out
        (( ${#tg} > tw )) && tg="…${tg: -tw+1}"
        cellv 'rc[target]' "$tcolor" "$tw" "$tg"
        cellv 'rc[path]' "$D" "$pw" "$path"
        act=${shown_action[$b]}
        plain=${act//$'\e'\[+([0-9;])m/}
        printf -v 'rc[action]' '%s%*s' "$act" $((aw - ${#plain})) ''
        local row=""
        for col in "${COLS[@]}"; do
            [[ -n ${hidden[$col]} ]] || row+="${row:+ }${rc[$col]}"
        done
        skip_visible "$hoff" "$row"
        lock="  "
        [[ -n ${locked[$b]} ]] && lock="🔒"
        local row_out=$REPLY
        printf -v name '%-*s' "$w" "$name"
        lines+=("$lock$mark ${BOLD}${name}${N}${scroll_mark}${row_out}")
    done
    local help="${D}[h] help${N}"
    [[ -n $outdated ]] && help="${Y}${BOLD}⚠ new version available: press [q] to close, then restart${N}"
    render "${B}${BOLD}Default target: $BASE${N}  $help  $jobs_msg $header_msg" \
        lines "$sel" top \
        "${BOLD}      $(cell "" "$w" BRANCH)${N}${scroll_mark}${sub}"
}

drain_input() {
    local junk
    while read -rsn1 -t 0.001 junk; do :; done
}

# Sets $outdated if this script's content changed on disk since it was started
check_version() {
    local sum was=$outdated
    sum=$(cksum 2>/dev/null <"$SCRIPT") || return # e.g. being replaced by a git checkout
    [[ $sum == "$SCRIPT_SUM" ]] && outdated="" || outdated=1
    [[ $outdated == "$was" ]] || version_changed=1
}

read_key() {
    local k rest more
    # Outdated: close any open dialog, to go back to the main screen
    if [[ -n $outdated && -z $in_main ]]; then
        key=esc
        return
    fi
    if ! IFS= read -rsn1 -t 0.2 k; then
        key=tick
        return
    fi
    if [[ $k == $'\e' ]]; then
        read -rsn2 -t 0.05 rest
        case $rest in
            '[I') check_version; k=tick ;; # terminal focused
            '[O') k=tick ;;                # terminal unfocused
            '[A' | 'OA') k=up ;;
            '[B' | 'OB') k=down ;;
            '[C' | 'OC') k=right ;;
            '[D' | 'OD') k=left ;;
            'OQ') k=f2 ;;
            '[1')
                read -rsn2 -t 0.05 more # F2 is \e[12~ on some terminals
                [[ $more == '2~' ]] && k=f2 || k=other
                ;;
            '') k=esc ;;
            *) k=other ;;
        esac
    elif [[ -z $k ]]; then
        k=enter
    elif [[ $k == $'\x7f' || $k == $'\b' ]]; then
        k=backspace
    fi
    key=$k
}

show_help() {
    local -a lines=(
        "↑↓ / j k   move"
        "← →        scroll the columns horizontally (0 resets)"
        "r          rebase onto its target with --update-refs (not locked / keep/* branches)"
        "R          rebase only this branch onto its target (works on locked / keep/* too)"
        "a          rebase all leaf branches with --update-refs (skips locked / keep/*)"
        "L          lock / unlock this branch (🔒), stored as branch.<name>.rebaseLocked"
        "o          rebase this branch onto a branch you pick"
        "u          set this branch's upstream (default target)"
        "p          set this branch's push remote (branch.<name>.pushRemote)"
        "t          set this branch's target branch (branch.<name>.rebaseTarget)"
        "F2         settings (visible / ordered columns, …)"
        "d          delete this branch, its worktree and remote branch (asks unless on target and clean)"
        "f          fetch --all --prune, then reload"
        "l          reload branches and statuses"
        "q / esc    quit"
    )
    local htop=0
    render "${B}${BOLD}Shortcuts${N}  ${D}(press any key to close)${N}" lines -1 htop
    key=tick
    while [[ $key == tick ]]; do read_key; done
}

# pick_ref <title> [option...]: sets $picked; returns 1 if cancelled.
# Without options, offers the local and remote branches.
pick_ref() {
    local b=${branches[sel]} title=$1 filter="" psel=0 ptop=0 o
    local -a all opts
    shift
    if (($#)); then
        all=("$@")
    else
        mapfile -t all < <(
            echo "$BASE"
            git for-each-ref --format='%(refname:short)' refs/heads refs/remotes |
                grep -vxE '[^/]+|[^/]+/HEAD' | grep -vxF -e "$BASE" -e "$b"
        )
    fi
    while true; do
        if [[ -z $filter ]]; then
            opts=("${all[@]}")
        else
            mapfile -t opts < <(printf '%s\n' "${all[@]}" | grep -iF -- "$filter")
        fi
        (( psel >= ${#opts[@]} )) && psel=$((${#opts[@]} - 1))
        (( psel < 0 )) && psel=0
        render "${B}${BOLD}$title${N} $filter${D}▏ [type] filter  [enter] select  [esc] cancel${N}" opts "$psel" ptop
        read_key
        case $key in
            up) ((psel > 0)) && ((psel--)) ;;
            down) ((psel < ${#opts[@]} - 1)) && ((psel++)) ;;
            enter) ((${#opts[@]})) && picked=${opts[psel]} && return 0 ;;
            esc) return 1 ;;
            backspace) filter=${filter%?} ;;
            other) ;;
            *) [[ ${#key} == 1 ]] && filter+=$key && psel=0 ;;
        esac
    done
}

set_upstream() {
    local b=${branches[sel]} out
    pick_ref "Set upstream of $b to:" || return
    if out=$(git branch --set-upstream-to="$picked" "$b" 2>&1); then
        msg[$b]="${G}✓ upstream set to $picked${N}"
    else
        msg[$b]="${R}✗ $(tail -n1 <<<"$out")${N}"
    fi
    msg_time[$b]=$EPOCHSECONDS
    save_state
    load_branches
    async_status "$b"
}

# Push remote: stored in branch.<name>.pushRemote; "(default)" unsets it
set_push_remote() {
    local b=${branches[sel]} def="(default)"
    [[ -z $b ]] && return
    local -a remotes
    mapfile -t remotes < <(git remote)
    pick_ref "Set push remote of $b to:" "$def" "${remotes[@]}" || return
    if [[ $picked == "$def" ]]; then
        git config --unset "branch.$b.pushRemote" 2>/dev/null
        msg[$b]="${G}✓ push remote reset${N}"
    else
        git config "branch.$b.pushRemote" "$picked"
        msg[$b]="${G}✓ push remote set to $picked${N}"
    fi
    msg_time[$b]=$EPOCHSECONDS
    save_state
    load_branches
    async_status "$b"
}

# Target branch: stored in branch.<name>.rebaseTarget; picking the default (see load_branches)
# resets it
set_target() {
    local b=${branches[sel]}
    [[ -z $b ]] && return
    pick_ref "Set target branch of $b to:" || return
    local def=${default_target[$b]}
    if [[ $picked == "$def" ]]; then
        git config --unset-all "branch.$b.rebaseTarget"
        msg[$b]="${G}✓ target reset to $def${N}"
    else
        git config "branch.$b.rebaseTarget" "$picked"
        msg[$b]="${G}✓ target set to $picked${N}"
    fi
    msg_time[$b]=$EPOCHSECONDS
    save_state
    load_branches
    async_status "$b"
}

# confirm <line>...: small dialog box in the middle of the screen, returns 0 on y/Y
confirm() {
    local -a lines=("$@" "" "${BOLD}[y]${N} yes   ${BOLD}[any key]${N} no")
    local l plain w=0 rows cols r c i
    for l in "${lines[@]}"; do
        plain=$(sed $'s/\e\\[[0-9;]*[A-Za-z]//g' <<<"$l")
        ((${#plain} > w)) && w=${#plain}
    done
    rows=$(tput lines) cols=$(tput cols)
    r=$(((rows - ${#lines[@]} - 2) / 2)) c=$(((cols - w - 4) / 2))
    ((r < 0)) && r=0
    ((c < 0)) && c=0
    local bar=$(printf '─%.0s' $(seq $((w + 2))))
    printf '\e[%d;%dH┌%s┐' $((r + 1)) $((c + 1)) "$bar"
    for ((i = 0; i < ${#lines[@]}; i++)); do
        plain=$(sed $'s/\e\\[[0-9;]*[A-Za-z]//g' <<<"${lines[i]}")
        printf '\e[%d;%dH│ %s%*s │' $((r + 2 + i)) $((c + 1)) "${lines[i]}${N}" $((w - ${#plain})) ""
    done
    printf '\e[%d;%dH└%s┘' $((r + 2 + ${#lines[@]})) $((c + 1)) "$bar"
    drain_input
    key=tick
    while [[ $key == tick ]]; do read_key; done
    [[ $key == [yY] ]]
}

# Delete a remote branch (<remote>/<name>) in the background, only if it is still at <sha>
delete_remote_branch() {
    local ref=$1 sha=$2 done_msg=$3
    local remote=${ref%%/*} name=${ref#*/} out rc
    (
        if out=$(GIT_TERMINAL_PROMPT=0 git push --force-with-lease="refs/heads/$name:$sha" \
            "$remote" ":refs/heads/$name" 2>&1); then
            post "" fetched "${G}✓ $done_msg and $ref${N}"
            exit
        fi
        # Already deleted on the remote (e.g. after a merge): only drop the stale tracking ref
        GIT_TERMINAL_PROMPT=0 git ls-remote --exit-code "$remote" "refs/heads/$name" &>/dev/null
        rc=$?
        if ((rc == 2)); then
            git update-ref -d "refs/remotes/$ref"
            post "" fetched "${G}✓ $done_msg ($ref was already gone)${N}"
        else
            out=$(grep -E '^ ! |^(error|fatal|remote):' <<<"$out" | head -n1)
            post "" fetched "${G}✓ $done_msg${N} ${R}✗ $ref not deleted: ${out:-push failed}${N}"
        fi
    ) </dev/null &>/dev/null &
}

# Delete the selected branch (force), its worktree and its remote branch, after confirmation
# (skipped if the branch is exactly on its target with no local changes)
delete_branch() {
    local b=${branches[sel]} p out n tgt remote="" remote_sha="" left="" ask=true
    local -a warn=()
    [[ -z $b ]] && return
    load_worktrees
    p=${wt_path[$b]}
    if [[ -n ${busy[$b]} ]]; then
        msg[$b]="${Y}… busy, wait for it to finish${N}"
        return
    fi
    if [[ $b == "$CURRENT_BRANCH" || $p == "$MAIN_WT" ]]; then
        msg[$b]="${R}✗ can't delete: checked out in the current/main worktree${N}"
        unset 'msg_time[$b]'
        return
    fi
    if [[ -n ${upstream[$b]} && ${upstream[$b]} != "$BASE" ]]; then
        remote=${upstream[$b]}
        remote_sha=$(git rev-parse "refs/remotes/$remote")
    fi
    # Everything is compared to the target. If that's the remote branch about to be deleted too,
    # compare to origin/<default> instead
    tgt=${target[$b]}
    [[ $tgt == "$remote" ]] && tgt=$BASE
    if n=$(git rev-list --count "refs/heads/$b" --not "$tgt" -- 2>/dev/null); then
        ((n)) && warn+=("${R}• $n commit(s) not in $tgt${N}")
    else
        warn+=("${R}• target $tgt is missing${N}")
    fi
    local -a changes=() ignored=()
    if [[ -n $p && -e $p ]]; then
        # Ignored files are lost too. Never delete if the changes can't be listed
        if ! out=$(git -C "$p" status --short 2>&1 && echo "--" && "$WORKTREE_SH" ignored "$p" 2>&1); then
            msg[$b]="${R}✗ not deleted, can't list its changes: $(tail -n1 <<<"$out")${N}"
            msg_time[$b]=$EPOCHSECONDS
            return
        fi
        mapfile -t changes < <(sed '/^--$/,$d' <<<"$out")
        mapfile -t ignored < <(sed '0,/^--$/d; s/$/ (ignored)/; s/^/!! /' <<<"$out")
    fi
    ((${#changes[@]})) && warn+=("${R}• ${#changes[@]} uncommitted/untracked change(s)${N}")
    ((${#ignored[@]})) && warn+=("${R}• ${#ignored[@]} git-ignored file(s)/folder(s)${N}")
    # Ignored files first: they show up nowhere else
    changes=("${ignored[@]}" "${changes[@]}")
    # No warnings: no local changes, and nothing on the branch that isn't in the target
    if ((${#warn[@]} == 0)) && [[ $(git rev-parse "refs/heads/$b") == "$(git rev-parse "$tgt^{commit}")" ]]; then
        ask=false
    fi
    $ask && ! confirm "${BOLD}Delete ${C}$b${N}${BOLD}${p:+ + worktree}${remote:+ + $remote}?${N}" "${warn[@]}" && {
        msg[$b]="${D}delete cancelled${N}"
        unset 'msg_time[$b]'
        return
    }
    if ((${#changes[@]})); then
        # Second confirmation: the worktree has changes that would be lost for good
        local max=$(($(tput lines) - 10)) cmax=$(($(tput cols) - 8)) l
        ((max < 3)) && max=3
        local -a shown=()
        for l in "${changes[@]:0:max}"; do shown+=("${Y}${l:0:cmax}${N}"); done
        ((${#changes[@]} > max)) && shown+=("${D}… and $((${#changes[@]} - max)) more${N}")
        draw_main # clear the first dialog
        confirm "${R}${BOLD}⚠ $p has uncommitted, untracked or ignored files:${N}" "" "${shown[@]}" "" \
            "${BOLD}They will be lost. Really delete ${C}$b${N}${BOLD}?${N}" || {
            msg[$b]="${D}delete cancelled${N}"
            unset 'msg_time[$b]'
            return
        }
    fi
    if [[ -n $p ]] && ! out=$(git worktree remove --force "$p" 2>&1); then
        # When some files can't be deleted (e.g. owned by root), git stops there but unregisters the
        # worktree anyway: delete what we can and go on. Otherwise nothing was removed: give up
        if [[ -e $p/.git ]] || git worktree list --porcelain | grep -qxF "worktree $p"; then
            msg[$b]="${R}✗ $(tail -n1 <<<"$out")${N}"
            msg_time[$b]=$EPOCHSECONDS
            load_branches
            return
        fi
        rm -rf --one-file-system -- "$p" &>/dev/null
        [[ -e $p ]] && left=" ${Y}(files left, run: sudo rm -rf ${p@Q})${N}"
    fi
    if ! out=$(git branch -D "$b" 2>&1); then
        msg[$b]="${R}✗ $(tail -n1 <<<"$out")${N}"
        msg_time[$b]=$EPOCHSECONDS
        load_branches
        return
    fi
    git config --remove-section "branch.$b" &>/dev/null
    unset 'msg[$b]' 'msg_time[$b]' 'status[$b]'
    out="deleted $b${p:+ and its worktree}$left"
    header_msg="${G}✓ $out${N}"
    if [[ -n $remote ]]; then
        header_msg+=" ${C}deleting $remote…${N}"
        delete_remote_branch "$remote" "$remote_sha" "$out"
    fi
    n=$sel
    refresh
    sel=$n
    ((sel >= ${#branches[@]})) && sel=$((${#branches[@]} - 1))
    save_state
}

# Column picker: toggle visibility and reorder, saved to git config --global
# rebaseAll.hiddenColumns and rebaseAll.columnOrder
pick_columns() {
    local csel=0 ctop=0 col j
    local -a lines
    while true; do
        lines=()
        for col in "${COLS[@]}"; do
            if [[ -n ${hidden[$col]} ]]; then lines+=("${D}[ ] ${COL_NAME[$col]}${N}")
            else lines+=("${G}[x]${N} ${COL_NAME[$col]}"); fi
        done
        render "${B}${BOLD}Columns${N}  ${D}[space/enter] toggle  [K/J or +/-] move up/down  [esc/q] done${N}" lines "$csel" ctop
        read_key
        case $key in
            up | k) ((csel > 0)) && ((csel--)) ;;
            down | j) ((csel < ${#COLS[@]} - 1)) && ((csel++)) ;;
            ' ' | enter)
                col=${COLS[csel]}
                if [[ -n ${hidden[$col]} ]]; then unset "hidden[$col]"; else hidden[$col]=1; fi
                ;;
            K | +) j=$((csel - 1)) ;;&
            J | -) j=$((csel + 1)) ;;&
            K | + | J | -)
                if ((j >= 0 && j < ${#COLS[@]})); then
                    col=${COLS[csel]} COLS[csel]=${COLS[j]} COLS[j]=$col csel=$j
                fi
                ;;
            esc | q | left) break ;;
        esac
    done
    if ((${#hidden[@]})); then
        git config --global rebaseAll.hiddenColumns "${!hidden[*]}"
    else
        git config --global --unset rebaseAll.hiddenColumns
    fi
    git config --global rebaseAll.columnOrder "${COLS[*]}"
}

# Settings menu; each entry opens its own sub-menu
settings_menu() {
    local msel=0 mtop=0
    local -a items=("Columns  ${D}show / hide / reorder columns${N}")
    while true; do
        render "${B}${BOLD}Settings${N}  ${D}[enter] open  [esc/q] close${N}" items "$msel" mtop
        read_key
        case $key in
            up | k) ((msel > 0)) && ((msel--)) ;;
            down | j) ((msel < ${#items[@]} - 1)) && ((msel++)) ;;
            enter | right)
                case $msel in
                    0) pick_columns ;;
                esac
                ;;
            esc | q) break ;;
        esac
    done
}

cleanup() {
    local save_ok=true
    save_state || save_ok=false
    printf '\e[?1004l' # stop focus reporting
    tput cnorm
    tput smam
    tput rmcup
    $save_ok || echo "⚠️  git-rebase-all: could not save state to $STATE_FILE" >&2
    printf '\e[23;0t' # restore the saved terminal title
    stty echo 2>/dev/null
    [[ -n $STATUS_PID ]] && kill "$STATUS_PID" 2>/dev/null
    rm -rf "$JOBDIR" 2>/dev/null || { sleep 0.2; rm -rf "$JOBDIR"; }
}

# ---------------------------------------------------------------- main

load_state
refresh

trap cleanup EXIT
trap 'exit 130' INT TERM
printf '\e[22;0t'               # save the current terminal title
tput smcup
printf '\e]0;git-rebase-all\a' # set the title
tput civis
stty -echo
printf '\e[?1004h' # report when the terminal gets the focus, to check for a new version
tput rmam # clip long lines instead of wrapping

need_draw=true
while true; do
    collect_results && need_draw=true
    # redraw when the background status refresh finishes, to clear its header note
    loading_now=$(loading_status && echo 1)
    [[ $loading_now != "${loading_prev:-}" ]] && need_draw=true
    loading_prev=$loading_now
    [[ -n $version_changed ]] && need_draw=true version_changed=""
    # Keys still queued (e.g. a held arrow): handle them all before redrawing
    if $need_draw && ! read -t 0; then
        n=$(running_jobs)
        jobs_msg=""
        ((n)) && jobs_msg="${C}[$n job(s) running]${N}"
        loading_status && jobs_msg+=" ${D}loading status…${N}"
        draw_main
    fi
    in_main=1
    read_key
    # Also check before each action, for terminals that don't report the focus
    case $key in tick | up | down | left | right | j | k | q | esc) ;; *) check_version ;; esac
    in_main=""
    [[ -n $outdated && $key != q ]] && key=tick
    need_draw=true
    case $key in
        tick) need_draw=false ;;
        up | k) ((sel > 0)) && ((sel--)) ;;
        down | j) ((sel < ${#branches[@]} - 1)) && ((sel++)) ;;
        right) ((hoff < 400)) && ((hoff += 10)) ;;
        left) ((hoff = hoff > 10 ? hoff - 10 : 0)) ;;
        0) hoff=0 ;;
        r) run_rebase "" refs ;;
        R) run_rebase "" simple ;;
        a) rebase_all_leaves ;;
        L) toggle_lock ;;
        h | '?') show_help ;;
        o) pick_ref "Rebase ${branches[sel]} onto:" && run_rebase "$picked" simple ;;
        u) set_upstream ;;
        p) set_push_remote ;;
        t) set_target ;;
        d) delete_branch ;;
        f2) settings_menu ;;
        f)
            if [[ $header_msg != *fetching* ]]; then
                header_msg="${C}fetching…${N}"
                (
                    if out=$(git fetch --all --prune -q 2>&1); then
                        post "" fetched ""
                    else
                        post "" fetched "${R}✗ fetch failed: $(grep -v '^\s*$' <<<"$out" | tail -n1)${N}"
                    fi
                ) </dev/null &>/dev/null &
            fi
            ;;
        l) refresh ;;
        q | esc)
            [[ -n $STATUS_PID ]] && kill "$STATUS_PID" 2>/dev/null
            if (($(running_jobs))); then
                header_msg="${Y}waiting for $(running_jobs) job(s) to finish… (Ctrl-C to force)${N}"
                draw_main
                wait
            fi
            break
            ;;
    esac
done

exit
}
