# Each script is sourced independently: a missing or failing one must not
# prevent the others from loading nor break the new shell.
for __f in dotfiles-checkup ps1 alias_functions pnpm bun deno python; do
    __p="$HOME/shell_scripts/$__f.sh"
    if [ ! -r "$__p" ]; then
        echo "⚠️  missing $__p" >&2
    elif ! source "$__p"; then
        echo "⚠️  $__p returned an error" >&2
    fi
done
unset __f __p
# source $HOME/zsh_scripts/nvm.zsh # Very slow, few seconds
