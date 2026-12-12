## Installing packages

In this directory:
- this machine's packages: `./install-all`
  (listed in `.packages`, git-ignored, created with defaults for the OS on first run:
  `zsh` on mac, `bash` on linux, add `reviewable` on the server)
- only some packages: `./install git kitty nvim...`
- check what is missing or out of date: `./status`
- remove links: `./uninstall git...`

Readme files are not linked (see `.stowrc`).

## Useful notes

# Git
To avoid committing git user.name and user.email, add them to the file `~/.config/git/config` (create it if it doesn't exist).
