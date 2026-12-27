# Quickstart

Run `wayu` to try the native shell, or use `wayu init` to share PATH entries,
aliases and environment variables across Zsh, Bash and Fish.

## Install

Prebuilt releases support macOS 15 or later and Linux with glibc on
ARM64 and x86-64. Choose one install method.

**Homebrew**

```sh
brew install dvrd/wayu/wayu
```

**Install script**

```sh
curl -fsSL https://wayu.dvrd.io/install.sh | sh
```

The [script](https://wayu.dvrd.io/install.sh) verifies the download and
installs `wayu` in `~/.local/bin`. If the shell can't find `wayu`, add
that directory to your PATH.

For other platforms, follow the [source build instructions](https://github.com/dvrd/wayu#from-source).

## Set up your shell

**Try the native shell (beta).** Run `wayu` in a terminal. At the Wayu
prompt, run commands without the `wayu` prefix. For example, to set your
editor to Neovim and check your saved constants, run

```sh
const add EDITOR nvim
env
```

Use `env --full` to include external variables. Press Tab to complete a
command or Ctrl+R to search history. Type `exit` to return to your previous shell.

Use `wayu config edit` for general settings. To run a command only when
you start a login shell, add it with [`wayu login edit`](cli.md#wayu-login).

**Keep your current shell.** Run the command for each shell you use.

| Shell | Command | Startup files Wayu checks |
|---|---|---|
| Zsh | `wayu init --shell zsh` | Zsh startup files under `$ZDOTDIR` or your home directory |
| Bash | `wayu init --shell bash` | `~/.bashrc` and the first existing login file in Bash’s search order |
| Fish | `wayu init --shell fish` | `config.fish` and `conf.d/*.fish` in your Fish config directory |

At a terminal, Wayu asks before adding missing lines. With redirected
input, it prints the lines for you to add. Open a new terminal after setup.

If you're upgrading Bash integration, run `wayu init --shell bash` again.
It checks `.bash_profile`, `.bash_login` and `.profile` in that order and
offers to create `.bash_profile` if none exists. The login line skips a
second load. See [shell startup files](cli.md#wayu-init) for details.

## First commands

Add a shortcut for Git status and check that Wayu saved it.

```sh
wayu alias add gs 'git status -sb'
wayu alias get gs
```

In a Git repository, run `gs` at the next native prompt. In Zsh, Bash or
Fish, open a new shell first. PATH changes take effect at the next prompt
in all four shells. Replace `~/.cargo/bin` with a directory on your machine.

```sh
wayu path add ~/.cargo/bin
wayu path list
```

Run `wayu doctor` to check your setup.

## Bring over an existing rc file

Preview which aliases, exports and tool initializers Wayu can move.

```sh
wayu optimize --dry-run
```

The preview lists line ranges and hides values. Wayu starts after its
loader and stops at the first statement it must leave in place.

If the preview looks right, apply the changes.

```sh
wayu optimize --yes
```

Wayu backs up the files it changes. A startup file backup can still contain
plaintext secrets. To undo the move, follow the restore commands Wayu
prints for the startup files and entries. [Restoring entries](cli.md#wayu-backup)
also restores the paired secrets.

## Next

- [Store a secret for one command](cli.md#wayu-secrets-secret)
- [Configure tools and the prompt](config-reference.md#wayutoml)
- [Check what changed in your release](UPGRADING.md)
