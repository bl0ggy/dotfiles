#!/bin/bash

# Manages git worktrees with automatic branch resolution.
# Worktree directories are placed as siblings of the main worktree,
# with slashes in branch names preserved as nested directories.
#
# Usage:
#   git-worktree.sh add <branch>[:local-branch]
#   git-worktree.sh remove [-f] <branch>
#   git-worktree.sh ignored <dir>    list the git-ignored files that a removal would lose
#
# Optional per-repo branch prefix, prepended to branch names that lack it
# (and so to the worktree directory too):
#   git config wt.branchPrefix u/jessy-simeon/
# Pass -n/--no-prefix to add or remove to skip it for one call.
#
# GIT_REBASE_ALL_REGENERATABLE (set in ~/.bashrc.local): regex of the git-ignored paths that tools
# recreate, so a removal can delete them without a warning. If unset, all ignored files are reported.

set -Eeuo pipefail
trap 'rc=$?; [ "$BASH_SUBSHELL" -eq 0 ] && echo "❌ git-worktree.sh: command failed (exit $rc) at line $LINENO: $BASH_COMMAND" >&2' ERR

usage_add() {
  cat <<'USAGE'
Usage: git wt [-n|--no-prefix] <branch>[:local-branch]

Create a worktree for <branch> next to the main worktree, resolving the branch
from (in order): an existing local branch, any remote, or a new branch off
origin's default branch. The upstream is set to origin's default branch.

  <branch>:<local-branch>  check out remote <branch> under a different local name
  -n, --no-prefix          don't prepend the repo's wt.branchPrefix
  -h, --help               show this help
USAGE
}

# Prepends the repo's wt.branchPrefix to a branch name, unless already present
NO_PREFIX=false
apply_prefix() {
  local branch="$1" prefix
  if [ "$NO_PREFIX" = true ]; then
    echo "$branch"
    return
  fi
  prefix=$(git config --get wt.branchPrefix || true)
  if [ -n "$prefix" ] && [[ "$branch" != "$prefix"* ]]; then
    branch="${prefix}${branch}"
  fi
  echo "$branch"
}

# Resolves where a worktree directory should live on disk.
# Places it alongside the main worktree, e.g. /home/user/repos/my-feature
resolve_worktree_dir() {
  local branch="$1"
  local main_wt

  main_wt=$(git worktree list | head -1 | awk '{print $1}')
  if [ -z "$main_wt" ]; then
    echo "Cannot find the main worktree (not inside a git repository?)" >&2
    exit 1
  fi

  # Preserve slashes so branches like "feature/foo" become nested directories
  echo "$(dirname "$main_wt")/${branch}"
}

# Adds a worktree for a branch, resolving it in this order:
#   1. Existing local branch
#   2. Fetch from any remote (tries each in turn)
#   3. Already-tracked remote branch
#   4. New branch off origin's default branch (e.g. main)
#
# Supports "remote:local" syntax to check out a remote branch under a different local name.
# Whichever way the branch was found, its upstream is then set to origin's default branch.
cmd_add() {
  local arg=""
  for a in "$@"; do
    case "$a" in
      -h|--help) usage_add; exit 0 ;;
      -n|--no-prefix) NO_PREFIX=true ;;
      *) arg="$a" ;;
    esac
  done
  if [ -z "$arg" ]; then
    usage_add >&2
    exit 1
  fi
  # Prefix only the local side of "remote:local", so others' branches stay reachable
  if [[ "$arg" == *:* ]]; then
    arg="${arg%%:*}:$(apply_prefix "${arg#*:}")"
  else
    arg=$(apply_prefix "$arg")
  fi
  add_worktree "$arg"
  local local_branch="${arg#*:}" default_branch
  default_branch=$(origin_default_branch)
  git branch --set-upstream-to="origin/$default_branch" "$local_branch"
}

# Prints origin's default branch name (e.g. main)
origin_default_branch() {
  local ref
  if ! ref=$(git symbolic-ref refs/remotes/origin/HEAD); then
    echo "Cannot find origin's default branch (try: git remote set-head origin --auto)" >&2
    exit 1
  fi
  echo "${ref#refs/remotes/origin/}"
}

add_worktree() {
  local arg="${1:-}"

  if [ -z "$arg" ]; then
    echo "Usage: git wt <branch>[:local-branch]" >&2
    exit 1
  fi

  local remote_branch="$arg"
  local local_branch="$arg"

  # Split on ":" — left side is the remote branch, right side is the local name
  if echo "$arg" | grep -q ":"; then
    remote_branch="${arg%%:*}"
    local_branch="${arg#*:}"
  fi

  local worktree_dir
  worktree_dir=$(resolve_worktree_dir "$local_branch")

  # 1. Use existing local branch if available
  if git show-ref --verify --quiet "refs/heads/$local_branch"; then
    echo "Using existing local branch: $local_branch"
    git worktree add "$worktree_dir" "$local_branch"
    return
  fi

  # 2/3. Try each remote: fetch the branch, or fall back to an already-tracked ref
  for remote in $(git remote); do
    echo "Fetching $remote_branch from remote: $remote"
    local fetch_out
    if fetch_out=$(git fetch "$remote" "refs/heads/$remote_branch:refs/remotes/$remote/$remote_branch" 2>&1); then
      echo "Using remote branch: $remote/$remote_branch"
      git worktree add -b "$local_branch" "$worktree_dir" "$remote/$remote_branch"
      return
    fi
    # Expected when the branch doesn't exist on this remote, but still show why
    echo "  fetch from $remote failed:" >&2
    printf '%s\n' "$fetch_out" | sed 's/^/    /' >&2
    echo "Checking for refs/remotes/$remote/$remote_branch"
    if git show-ref --verify --quiet "refs/remotes/$remote/$remote_branch"; then
      echo "Using remote branch: $remote/$remote_branch"
      git worktree add -b "$local_branch" "$worktree_dir" "$remote/$remote_branch"
      return
    fi
  done

  # 4. Branch not found anywhere — create a new one off origin's default branch
  local default_branch
  default_branch=$(origin_default_branch)

  echo "No local or remote branch found. Creating $local_branch from origin/$default_branch"
  git fetch origin "$default_branch"
  git worktree add -b "$local_branch" "$worktree_dir" "origin/$default_branch"
}

# Lists the ignored files of a worktree, except those matching $GIT_REBASE_ALL_REGENERATABLE.
# `git worktree remove` deletes ignored files without a warning, even without --force.
cmd_ignored() {
  local out
  out=$(git -C "$1" status --porcelain --ignored=matching) || return
  sed -n 's/^!! //p' <<<"$out" | { grep -vE "${GIT_REBASE_ALL_REGENERATABLE:-^$}" || [ $? -eq 1 ]; }
}

# Removes a worktree and deletes its local branch.
cmd_remove() {
  local force=false
  local branch=""
  for arg in "$@"; do
    case "$arg" in
      -f|--force) force=true ;;
      -n|--no-prefix) NO_PREFIX=true ;;
      *) branch="$arg" ;;
    esac
  done

  if [ -z "$branch" ]; then
    echo "Usage: git wtr [-f] [-n|--no-prefix] <branch>" >&2
    exit 1
  fi
  branch=$(apply_prefix "$branch")

  local worktree_dir
  worktree_dir=$(resolve_worktree_dir "$branch")

  if [ ! -d "$worktree_dir" ]; then
    echo "Worktree directory not found: $worktree_dir" >&2
    exit 1
  fi

  # Refuse to remove if the branch has commits not on any remote (unless --force)
  if [ "$force" != true ]; then
    local unpushed
    unpushed=$(git rev-list --count "$branch" --not --remotes)
    if [ "$unpushed" -gt 0 ]; then
      echo "Branch $branch has $unpushed commit(s) not on any remote. Push it before removing." >&2
      exit 1
    fi

    local ignored
    ignored=$(cmd_ignored "$worktree_dir")
    if [ -n "$ignored" ]; then
      echo "$worktree_dir has git-ignored files that would be lost:" >&2
      printf '%s\n' "$ignored" | sed 's/^/  /' >&2
      echo "Move them, or pass -f to delete them." >&2
      exit 1
    fi
  fi

  local main_wt_parent
  main_wt_parent=$(dirname "$(git worktree list | head -1 | awk '{print $1}')")

  git worktree remove "$worktree_dir"
  # Clean up the local branch; -d (not -D) as a safety net against unmerged work
  if ! git branch -d "$branch"; then
    echo "⚠️  Worktree removed but branch $branch was kept (see error above)" >&2
  fi

  # Remove empty parent directories left behind by nested branch paths (e.g. feature/)
  # Stops at the directory that contains all worktrees
  local dir
  dir=$(dirname "$worktree_dir")
  while [ "$dir" != "$main_wt_parent" ] && [ -d "$dir" ] && [ -z "$(ls -A "$dir")" ]; do
    rmdir "$dir"
    dir=$(dirname "$dir")
  done
}

case "${1:-}" in
  add)    shift; cmd_add "$@" ;;
  remove) shift; cmd_remove "$@" ;;
  ignored) shift; cmd_ignored "$@" ;;
  *)
    echo "Usage: git-worktree.sh {add|remove} <branch> | ignored <dir>" >&2
    exit 1
    ;;
esac
