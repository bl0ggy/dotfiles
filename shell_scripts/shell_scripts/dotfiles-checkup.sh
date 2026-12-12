# The check needs the network (git fetch/pull), which can take seconds. To keep
# new shells instant it runs in the background at most once per
# DOTFILES_CHECKUP_INTERVAL seconds (default 1h); its output is cached and the
# last result is printed by every new shell. Force a re-run: dotfiles-checkup-now
__dc_cache="${XDG_CACHE_HOME:-$HOME/.cache}/dotfiles-checkup"
__dc_out="$__dc_cache/output" __dc_stamp="$__dc_cache/last-run"

__dotfiles_checkup() {
# Runs in a subshell: strict mode and traps stay local, and a failure can never
# abort the session startup or leave the shell in another directory.
# Every failure is reported on stderr, nothing fails silently.
(
    set -euo pipefail
    trap 'echo "❌ dotfiles-checkup: command failed (exit $?) at line $LINENO: $BASH_COMMAND" >&2' ERR 2>/dev/null || true

    _err() { echo "❌ dotfiles-checkup: $*" >&2; }
    # Run a git command with a timeout; print its output only if it fails.
    _git() {
        local out rc=0
        if command -v timeout >/dev/null; then
            out=$(timeout 5 git "$@" 2>&1) || rc=$?
        else
            out=$(git "$@" 2>&1) || rc=$?
        fi
        if [ "$rc" -ne 0 ]; then
            [ "$rc" -eq 124 ] && _err "'git $*' timed out" || _err "'git $*' failed (exit $rc)"
            [ -n "$out" ] && printf '%s\n' "$out" | sed 's/^/    /' >&2
        fi
        return "$rc"
    }

    dir="${DOTFILES_DIR:-$HOME/git/dotfiles}"
    cd "$dir" || { _err "cannot cd to $dir"; exit 1; }
    git rev-parse --git-dir >/dev/null || { _err "$dir is not a git repo"; exit 1; }
    export GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh} -o BatchMode=yes -o ConnectTimeout=3"

    _git fetch origin main || true # already reported, keep going with local state

    counts=$(git rev-list --left-right --count HEAD...origin/main) || { _err "cannot compare HEAD with origin/main"; exit 1; }
    read -r ahead behind <<<"$counts"
    [ "${behind:-0}" -gt 0 ] && echo "❌ dotfiles: You're $behind behind, rebase!"
    [ "${ahead:-0}" -gt 0 ] && echo "❌ dotfiles: You're $ahead ahead, push!"

    if ! git diff --quiet || ! git diff --cached --quiet; then
        echo "❌ dotfiles: Commit your changes!"
    else
        _git pull || true
        if [ "$(git rev-parse main)" != "$(git rev-parse origin/main)" ]; then
            echo "❌ dotfiles not up to date"
        fi
    fi
    exit 0
) || echo "⚠️  dotfiles-checkup aborted (see error above)" >&2
}

dotfiles-checkup-now() {
    mkdir -p "$__dc_cache" && date +%s >"$__dc_stamp"
    __dotfiles_checkup >"$__dc_out.tmp" 2>&1
    mv "$__dc_out.tmp" "$__dc_out"
    cat "$__dc_out"
}

mkdir -p "$__dc_cache" 2>/dev/null
[ -s "$__dc_out" ] && cat "$__dc_out" >&2
__dc_last=$(cat "$__dc_stamp" 2>/dev/null || echo 0)
if [ $(($(date +%s) - ${__dc_last:-0})) -ge "${DOTFILES_CHECKUP_INTERVAL:-3600}" ]; then
    date +%s >"$__dc_stamp" # claim the slot so parallel shells don't all run it
    # Double fork: detached, no job-control messages in the new shell.
    ( (__dotfiles_checkup >"$__dc_out.tmp" 2>&1; mv "$__dc_out.tmp" "$__dc_out") & ) 2>/dev/null
fi
unset __dc_last
