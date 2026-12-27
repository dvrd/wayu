# wayu CLI reference

```
wayu                                   # interactive native shell
wayu -l | --login                      # start a login shell
wayu -lc <command>                     # evaluate a command after login startup
wayu <file.wy> [args...]               # run a Wayu script
wayu -c <command>                      # evaluate a command and return its status
wayu <command> [<action>] [arguments] [flags]
```

Run `wayu help` to list commands or `wayu <command> --help` for a specific
command. See [Configuration](config-reference.md) for file formats and
[Upgrading](UPGRADING.md) for changes by release.

At the [native Wayu prompt](#native-shell), most commands work without the
`wayu` prefix. For example, `const` lists managed environment variables.
Always use [`wayu login edit`](#wayu-login) to edit login commands.

- [Global flags](#global-flags)
- [Where flags are recognised](#where-flags-are-recognised)
- [Commands](#commands)
- [JSON output](#json-output)
- [Plain output](#plain-output)
- [Exit codes](#exit-codes)
- [Environment variables](#environment-variables)

## Global flags

| Flag | Meaning |
|---|---|
| `--dry-run`, `-n` | Show what would change; write nothing |
| `--yes`, `-y` | Confirm a destructive operation (see below) |
| `--json` | Machine-readable output; only where listed in [JSON output](#json-output), elsewhere exit `64` |
| `--plain` | A list view's rows only, tab-separated; only where listed in [Plain output](#plain-output), elsewhere (and with `--json`) exit `64` |
| `--no-color`, `--no-colour` | No ANSI escape codes (same as `NO_COLOR=1`) |
| `--shell <zsh\|bash\|fish>` | Select a shell. `wayu login edit` defaults to Wayu. Other commands use the detected shell. |
| `--full`, `-f` | `path`/`alias`/`const list`: include external entries (same as `--source all`); elsewhere exit `64` |
| `--source <filter>`, `--source=<filter>` | `path`/`alias`/`const list`: `wayu` (default), `inactive`, `external` or `all`; elsewhere exit `64` |
| `--help`, `-h`, `help` | Global help, or a command's help after the command (`wayu path --help`) |
| `--version`, `-v`, `version` | Print `wayu vX.Y.Z` |
| `--` | End of flags: every later word is a literal argument |

Confirm a change with `--yes` for `path clean`, `path dedup`, `backup restore`,
`backup remove`, `plugin remove`, `function remove`, `script remove`,
`config scan --fix`, `doctor --fix`, `optimize`, `secrets recipient rm`,
`secrets adopt`, `secrets recovery rm` and `secrets recovery unlock`.
A missing confirmation exits `64` when required. Use `--dry-run` to
preview a change. A preview never opens an editor or writes files.

Human-readable output never prints a control character from your data raw:
in `path`/`alias`/`const list`, `plugin list`/`get`/`search`, `script list`,
`search` and `doctor`, a tab is shown as `\t`, a newline as `\n`, other
control characters (C0, DEL) and bytes that are not valid UTF-8 as `\xHH`, and
C1 controls (U+0080-U+009F) as `\u00HH`. `--json` output and `const get`,
`alias get`, `path get` print values exactly as stored.

An action that takes no arguments (`list`, `secrets lock`, `toml validate`,
every `export` mode, ...) exits `64` on an extra word after it. The same
applies to extra arguments after a single name or path. Commands that
take a list of files or the rest of a command line keep all their arguments.
An action help flag, such as `wayu script import sample.sh --help`, displays
help without performing the action. It does not excuse extra operands.
The rules below for literal values and `--` still apply.

You can add PATH entries, aliases and constants for the native shell before
running `wayu init`. The first add creates the store. With neither a store
nor an initialized config, listing, getting or removing an entry exits `78`.
Run `wayu init` to set up a host shell. Writes that would grow
`entries.json` beyond its 16 MiB read limit leave the store unchanged.

## Where flags are recognised

1. `--` ends flag parsing. Everything after it is a literal argument and
   the `--` itself is dropped: `wayu alias add g -- -n` stores `-n`.
2. `alias add` and `constants add` (`const`, `env`) take the value as one
   argument: quote a value with spaces, `wayu alias add gpf 'git push -f'`.
   Several value words exit `64` with the quoted form on stderr, since wayu
   cannot tell where the value ends and its own flags begin (for a secret
   it shows the prompt form instead, without the value). Flags go before the
   name. After the value only these long flags are recognised: `--dry-run`,
   `--yes`, `--json`, `--plain`, `--no-color`, and `--secret` / `--run-only` (`const add`)
   or `--host-only` (`alias add`); `wayu alias add gpf 'git push -f' --dry-run`
   previews. A short flag such as `-n` there counts as another value word.
   Inside the quotes flags are part of the value
   (`wayu alias add hd 'helm install --dry-run'`). A dash word right where
   the value starts is the value: `wayu const add OFFSET -5`.
3. Put flags after the action in `wayu login edit --shell zsh`. Other
   commands also accept global flags before the command or action.
4. Any other `-x` / `--xyz` word must be a flag of that command (listed per
   command below), else wayu exits `64` (`Unknown option`) before doing
   anything — a typo like `--dryrun` never performs a real write. A word
   like `-5` is a number, not a flag (`plugin priority NAME -5`).

## Commands

An action word a command doesn't have exits `64` with that command's help.
`wayu <command> help` (or `-h` / `--help`) prints the command's help
without its examples, and a line naming `wayu <command> help examples`,
which prints only the examples (or says the command has none).
A `get` / `rm` of a name that does not exist exits `65` and lists similar
names on stderr; it never acts on a guess.

### `wayu path`

Manage PATH entries (stored in `<data>/entries.json`, see
[config-reference.md](config-reference.md#managed-data)). Default action: `list`.

| Action | Arguments | |
|---|---|---|
| `add` | `<dir>` or `<key>=<dir>` | Add a directory (must exist, else exit `66`; a file that is not a directory exits `65`; `~` and relative paths are resolved). The key defaults to the directory's base name; an existing directory is left as is (exit `0`) |
| `remove`, `rm` | `<dir-or-key>` | Remove an entry by directory or key |
| `list`, `ls` | | List entries (`--json`, `--full`, `--source`) |
| `get` | `<dir>` | Print the entry (exact directory) |
| `clean` | | Remove entries whose directory no longer exists (`--yes`). An entry whose directory cannot be checked (for example under a directory you may not read) stays and is named |
| `dedup` | | Remove duplicate entries (`--yes`) |
| `help` | | |

```bash
wayu path add ~/.cargo/bin
wayu path list --full
wayu path clean --dry-run
```

`--portable` on `path add <path>` stores a directory under the current home as a
`$HOME/...` reference, so the same entry works in another home. The directory
must exist locally and be inside HOME (otherwise `65`). The flag is accepted
only by `add` (otherwise `64`); `--dry-run` previews the stored reference.
Without `--portable`, `add` continues to store the resolved absolute path.
Portable entries use the existing entries.json format and shell expansion.

### `wayu alias`

Manage aliases (stored in `entries.json`). Default action: `list`. Names:
printable ASCII except whitespace, quotes, `$` `` ` `` `\` `=` `/` `^` `;` `&`
`|` `<` `>` `(` `)` `{` `}` `[` `]` `*` `?` `#` `~` `!`, not starting with `-`
(so `..`, `g.st`, `1x`, `k8s-ctx` work). Command names may be aliased
(`alias add cd z`); shell grammar words (`if`, `do`, `function`, ...),
declaration builtins (`local`, `export`, `typeset`, `return`, ...), `.` and
names starting with `_wayu` (wayu's own helpers) are refused (exit `65`). The same rule applies to names in `entries.json`.

| Action | Arguments | |
|---|---|---|
| `add` | `<name> <command>` | Add or replace an alias |
| `add` | `<name> <command> --host-only` | Add an alias that zsh, bash and fish define but the native shell does not |
| `remove`, `rm` | `<name>` | |
| `list`, `ls` | | `--json`, `--full`, `--source` |
| `get` | `<name>` | Print the alias's command |
| `help` | | |

| Flag | |
|---|---|
| `--host-only` | `add`: keep the alias out of the native shell, for a command only a host shell understands (`wayu alias add reload 'source ~/.zshrc' --host-only`) |

`add` replaces the whole definition: re-adding a host-only alias without
`--host-only` makes it apply to the native shell again. `--host-only` on any
other action exits `64`. When any alias is host-only, `list` adds a Scope
column (`all` or `host only`). In the native shell a host-only alias's name
runs whatever else it names there, such as a builtin or a program on `PATH`.

### `wayu constants` (`const`, `env`)

Manage constants: exported environment variables (stored in
`entries.json`). Default action: `list`. Names: ASCII letters, digits and
`_`, not starting with a digit. Protected names exit `65`: `PATH`, `path`,
`FPATH`, `fpath`, `HOME`, `IFS`, `SHELL`, `USER`, `LOGNAME`, `PWD`,
`OLDPWD`, `ZDOTDIR`, `SHLVL`, `_`, every `WAYU_*` name (setting them from
wayu breaks the shell or wayu), and names whose value a shell runs as code
or loads code from: `PS0`-`PS4`, `PROMPT`, `prompt`, `PROMPT2`-`PROMPT4`,
`RPROMPT`, `RPROMPT2`, `RPS1`, `RPS2`, `SPROMPT`, `PROMPT_EOL_MARK`,
`PROMPT_COMMAND`, `BASH_ENV`, `ENV`, `fish_function_path`,
`fish_complete_path`. `wayu doctor` reports stored ones as an error. A value (alias command, constant value, PATH dir) with a NUL byte or
invalid UTF-8 exits `65`.

| Action | Arguments | |
|---|---|---|
| `add` | `<NAME> <value>` | Add or replace a variable |
| `add` | `<NAME> [value] --secret` | Store the value encrypted (see [`wayu secrets`](#wayu-secrets-secret)) |
| `remove`, `rm` | `<NAME>` | Plain or encrypted |
| `list`, `ls` | | `--json`, `--full`, `--source`, `--reveal` |
| `get` | `<NAME>` | Print the real value (exact name only; decrypts a secret) |
| `help` | | |

| Flag | |
|---|---|
| `--reveal` | `list`: show secret-looking values instead of `********` (never encrypted ones) |
| `--secret` | `add`: encrypt the value into `secrets.json` instead of storing it in `entries.json` |
| `--run-only` | `add`: like `--secret`, but the shell never exports it; only the `secrets run` action injects it |

`get` is safe in scripts: `X=$(wayu const get NAME)` either gets that
variable's value or fails with exit `65`, also when `entries.json` marks
NAME secret but `secrets.json` has no value for it (`wayu doctor` reports
that as an error, and a value in `secrets.json` with no secret entry in
`entries.json` as a warning).

`add --secret`: without a value, it is read from stdin (hidden when stdin is
a terminal; one trailing newline is dropped), so it stays out of argv and
shell history: `wayu const get OLD | wayu const add NEW --secret`. A value
given as an argument is accepted with a warning on stderr (other local users
can read argv with `ps`, and it lands in the history of zsh, bash and fish;
wayu's native shell skips such lines in `history.jsonl`, including prefixed
and aliased commands). Like
`--dry-run`, a `--secret` at the end of the line is a flag, not part of the
value. An existing plain constant is converted (its `entries.json` entry
keeps its place, without the value). A plain `add` of a name that is a secret exits `65`; `--secret`
on any other action exits `64` (`--run-only` likewise). Hooks receive an
empty `{value}` for secrets. `list` shows secrets as `********` with source
`wayu (secret)` (`wayu (secret, inactive)` when not in this shell's
environment; the same strings in `--json`), run-only ones with
`wayu (run-only)`. Re-adding a secret
with `--secret` or `--run-only` switches its mode.

### `wayu search` (`find`, `f`)

`wayu search <query>`: fuzzy search over PATH entries (directory or key;
the result shows the directory), alias names
and constant names (never values: not alias commands, not constant values).
Results show the value, masked like `const list`; an encrypted constant
shows `********`. Match types: exact, prefix, substring,
acronym (first letters of the words: `faak` → `FIREWORKS_AI_API_KEY`), fuzzy. Supports `--json`.
Without a query it prints its help and exits `64`.

### `wayu completions`

Completion scripts in the data dir's `completions/`. Default action: `list`.

| Action | Arguments | |
|---|---|---|
| `add` | `<name> <file>` | Copy a completion script in |
| `remove`, `rm` | `<name>` | |
| `list`, `ls` | | |
| `generate` | | Write wayu's own zsh, bash and fish completions |
| `zsh`, `bash`, `fish` | | Print wayu's completion script for that shell |
| `fpath` | `[list]`, `add <dir>`, `rm <dir>` | zsh: completion dirs wayu puts on `fpath` before `compinit` (entries.json `fpath`; `wayu optimize` fills it). `add` puts the dir first; a dir with `:`, a newline or a glob character (`* ? [ ] ( ) < > \| # ^ ~`, except a leading `~`) is refused |
| `help` | | |

For `add` and `rm`, supply one UTF-8 filename as the completion name.
An empty name, `.`, `..`, a slash or an ASCII control character exits `65`.
Give the path to the source file separately, as in `wayu completions add jj ./_jj`.

`fpath add` resolves a relative directory against the current directory.
It keeps a leading `~` or `~/` for expansion at startup. To remove an old
relative entry, use `fpath rm` with the exact spelling from `fpath list`,
then add it again from the intended directory.

Tab completes commands, actions, flags and values such as shell names after
`--shell`. It also suggests existing entries for `get` and `rm`, backup types
and numbers, templates and plugins. For `secrets run`, Tab suggests secret
names before `--` and commands after it. Run `wayu completions generate`
again after upgrading Wayu.

### `wayu backup`

Default action: `list`. wayu backs a file up before changing it (once per
command) and keeps the newest 5 per file in `backup/`. A backup equal to the
newest one is not repeated, so a command that changes nothing does not push
older backups out. For `plugins.json` the check times and remote commits are
not compared; for `entries.json` the copy of `secrets.json` counts too.

| Action | Arguments | |
|---|---|---|
| `list`, `ls` | `[type]` | All backup groups (wayu.toml, entries.json, plugins.json, the rc file, …); `--json` |
| `restore` | `<type> [N\|file]` | Restore the file `type` names from the newest backup, backup #N, or a file (`--yes`) |
| `remove`, `rm` | `[type]` | Prune to the newest 5 (`--yes`) |
| `help` | | |

`type` is `toml` (wayu.toml) or `entries` (entries.json); `path`, `alias`
and `constants` also name entries.json, so a restore reverts all PATH
entries, aliases and constants together. A shell startup file (zsh, bash or
fish; what `wayu optimize` rewrites) is named as `backup list` shows it
(`.zshrc`, `~/.config/zsh/.zshrc`) or by its path. The current file is backed
up first, unless the newest backup already holds it. Restoring a backup the
file already equals does nothing (`… nothing to restore`, exit 0).
Restore can replace malformed entries. If the live `entries.json` declares
a newer format, restore exits `78` without changing it. Upgrade wayu first.

Each entries.json backup keeps a copy of `secrets.json` (ciphertext only) as
it was at that moment, in `backup/secrets/`; restoring entries.json restores
`secrets.json` with it (or removes it when there was none), so secret
constants and their values stay paired. Backups without that copy (taken
before this, or before a `secrets rekey`, which drops the copies: their
values were encrypted with the old key) restore entries.json only.

### `wayu plugin`

Default action: `list`. `<name>` must match an installed plugin exactly.

| Action | Arguments | |
|---|---|---|
| `add` | `<registry-key-or-git-url>` | Clone and enable a plugin |
| `remove`, `rm` | `<name>` | Uninstall (`--yes`) |
| `list`, `ls` | | `--json` |
| `get` | `<name>` | Show details |
| `search` | `[query]` | Browse the built-in registry |
| `enable`, `disable` | `<name>` | |
| `priority` | `<name> <number>` | Load order, lower first (default 100) |
| `check` | | Check for updates |
| `update` | `<name>` or `--all` | Fast-forward to the remote |
| `restore` | | Reconstruct missing checkouts from plugins.json, using this machine's data dir; `--dry-run` |
| `help` | | |

| Flag | |
|---|---|
| `--all`, `-a` | `update`: every plugin |
| `--category <c>`, `-c <c>`, `--category=<c>` | `search`: filter by category |
| `--adopt` | `add`: register an existing checkout after reviewing its contents |
| `--use <glob>`, `--use=<glob>` | `add`: file(s) to load from the repository root (repeatable) |

`wayu plugin restore` is the replay step after copying `plugins.json` to a
new machine. It replaces the saved `installed_path` values with
`<data>/plugins/<name>` and clones every missing plugin, including disabled
ones. The recorded commit is restored even when its branch has advanced;
commit pins, tag pins, enabled state, file selections, dependencies and
priorities are preserved. A branch-following plugin stays on its branch,
so a later explicit `plugin update` can advance it. Without a recorded
commit, restore uses the saved tag or branch, or the remote's default HEAD.

Existing checkouts are kept, including local edits. A symlink, a non-Git
destination, or a checkout with a different origin is an error (`78`);
restore never resets or replaces it. Invalid metadata exits `78`, a clone
or checkout failure exits `74`, and a plugin with nothing to load exits `65`.
Before saving local paths, restore backs up plugins.json (failure exits `74`).
A failure before that save removes only checkouts created by this run and
keeps the original metadata. It then verifies the saved metadata and
regenerates plugin loaders and initialized shells' runtime files. If loader
generation fails, it exits `74`; the restored checkouts are kept for
`wayu build` to retry. `--dry-run` does not clone or save anything.

To register a local checkout under `<data>/plugins/<name>`, review its
contents first, then run `wayu plugin add URL --adopt`. It must have a
matching `origin` and be a real directory owned by you. Adoption keeps your
local edits and loads those files in new shells. A name registered to
another URL is an error (`65`). To unpin a detached checkout, set
`git.ref_type` to `"Branch"`, `git.pinned_ref` to `""` and `git.branch`
to the desired branch name in `plugins.json`. Plugin writers serialize on `.wayu.plugins.lock` in the
data directory. They take the shared configuration lock only after Git
has finished its network operations. Plugin backup, save and
loader publication failures exit `74`.

`plugin add` exits `66` when the named plugin is registered but its checkout
is missing, and names `wayu plugin restore` as the recovery command. So
does `plugin update NAME`; `plugin update --all` lists such a plugin as
failed, updates the others and exits `74`.

`plugin get` also attempts to copy the URL to the clipboard. Each clipboard
helper has a five-second deadline (Linux may try xclip, then xsel). An early
input close or timeout prints a warning; displaying the plugin information
still succeeds. `--dry-run` displays the information and previews the copy
without changing the clipboard. Helpers that fork a background owner are
supported, including ones that consume input after the foreground helper exits.

### `wayu init`

`wayu init [--template <name>]`: create the config dir
(`~/.config/wayu`) and the data dir (`${XDG_DATA_HOME:-~/.local/share}/wayu`),
a `wayu.toml` scaffold and `init.<ext>`, and generate the init files. Then
wayu checks where the shell loads its startup files.

- Zsh checks `.zshenv`, `.zprofile`, `.zshrc` and `.zlogin` under
  `$ZDOTDIR` or your home directory. If none loads wayu, it offers `.zshrc`.
- Bash checks `.bashrc` for interactive shells and the first existing login
  file in Bash's order, `.bash_profile`, `.bash_login`, then `.profile`.
  If none exists, wayu offers to create `.bash_profile`. The login line
  checks that Bash is running and skips an already loaded wayu.
- Fish checks `config.fish` and `conf.d/*.fish` under `$XDG_CONFIG_HOME/fish`
  when the variable is an absolute path, otherwise under `~/.config/fish`.

At a terminal, accept each missing line with `y`, `yes` or Enter. With
redirected input, wayu prints the line for you to install. For example,
the Zsh line uses the configured data directory.

```sh
source "${WAYU_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/wayu}/init.zsh"
```

Safe to re-run: existing files are kept and an
unmodified `init.<ext>` from the previous release is updated. `--shell` picks the shell.
An rc file that cannot be read exits `66`; one that cannot be backed up or
written exits `74`.

| Flag | |
|---|---|
| `--template <name>`, `--template=<name>` | Then apply a template (see `wayu template list`) |

### `wayu config`

Before starting an editor on an existing file, wayu backs up its contents.
This also applies to hooks, functions and scripts. Set `EDITOR` or `VISUAL`
to choose the editor. With neither set, wayu runs `vi` at a terminal or
prints the file path when the input is redirected.

Without an action it prints its help.

| Action | |
|---|---|
| `edit` | Open wayu.toml in the editor, then regenerate |
| `extend` | Open `extra.<ext>` (shell code sourced at the end of init) |
| `scan` | Find tool-init blocks in the current shell's rc file (zsh: `$ZDOTDIR/.zshrc` when set) that could move to `extra.<ext>`, including `# >>> … # <<<` installer blocks |
| `help` | |

| Flag | |
|---|---|
| `--fix` | `scan`: append the blocks found to `extra.<ext>` of the same shell (`--yes`); the rc file is left as is (`wayu optimize` moves lines and removes them) |

`config scan` copies complete statements, including surrounding conditions
and functions. It skips incomplete blocks and stops at syntax it cannot
identify. Before writing, `--fix` checks the result with the shell's `-n`
option. If that check fails it leaves the file alone and exits `65`.
A change to either the source or destination during validation stops
the copy with exit `74`. Review the changed files and run the scan again.

### `wayu login`

Run `wayu login edit` to open `~/.config/wayu/login.wy`. Keep the `wayu`
prefix even at the Wayu prompt. `login` runs the system program.

Only native login shells run this script, after loading your settings
and managed entries. Start one with `wayu -l`.

| Action | What it does |
|---|---|
| `edit` | Open `login.wy`. |
| `edit --shell zsh` | Open `.zlogin` in `$ZDOTDIR` or your home directory. If only `.zprofile` exists, open it. |
| `edit --shell bash` | Open the first existing file among `.bash_profile`, `.bash_login` and `.profile`. Default to `.bash_profile`. |
| `edit --shell fish` | Open `config.fish`. Put login commands inside `if status is-login` … `end`. |
| `help` | Show usage. |

Use `--dry-run` to preview the path. Wayu creates a missing file or backs
up an existing one before editing. `WAYU_CONFIG_DIR` sets the directory
for `login.wy`.

Wayu uses `EDITOR`, then `VISUAL`, then `vi` at a terminal. With neither
variable set and no terminal, it prints the file path.

### `wayu build`

| Action | |
|---|---|
| *(none)* | Regenerate the init files from wayu.toml and entries.json (after a hand edit), and `plugins.<ext>` from plugins.json, for every set-up shell. Exit `78` when plugins.json is invalid (the plugin loaders are left as they were; everything else is regenerated) or a `[tools]` entry's `args` is unusable |
| `turbo` | Same as `wayu export --turbo` |
| `profile` | Time shell startup and each section, tool and plugin of `core.<ext>`. core is timed in an interactive shell whose only rc file sources it (zsh: `ZDOTDIR` set to a private temp dir; bash: `--rcfile`; fish: `-i --no-config`), so compinit, the prompt and plugins count; the per-unit breakdown needs zsh or bash 5+ |
| `clean` | Delete the `[tools]` evalcache (`${XDG_CACHE_HOME:-~/.cache}/wayu/evalcache`) |
| `help` | |

### `wayu export`

Default action: `turbo`. Each action may also be written as a flag
(`--turbo`, `--eval`, `--check`).

| Action | |
|---|---|
| `turbo` | Write `turbo.<ext>`, a copy of `core.<ext>` (fish: `core.fish` followed by `tools.fish` and `extra.fish`, like `init.fish`) |
| `eval` | Print constants, PATH entries and aliases as shell code for `eval "$(wayu export --eval)"` (fish: `wayu export --eval \| source`; writes nothing). Keep the double quotes: an unquoted `eval $(…)` glob-expands the output against the current directory, so a crafted file name there can run code |
| `check` | Exit `0` if `turbo.<ext>` is current — its content is exactly what `export --turbo` would write now (any input: wayu.toml, entries.json, `config.<ext>`, a newer wayu) — `78` if it is missing or stale |
| `list`, `ls` | Show the formats |
| `help` | |

### `wayu toml`

| Action | |
|---|---|
| `validate` | Strict check of wayu.toml (syntax, duplicate keys, `[shell] type`, table shapes, no `[paths]` / `[aliases]` / `[env]`); exit `65` on error. Keys wayu does not read are warnings (exit `0`) |
| `show` | Print wayu.toml |
| `keys` | List wayu.toml's top-level keys and tables, in file order; exit `65` if it does not parse |
| `help` | |

Without an action, `wayu toml` behaves like `wayu toml validate`.

### `wayu doctor`

Health checks: installation, rc file, PATH entries, plugins and plugin
conflicts, backups, wayu.toml (a `[paths]`, `[aliases]` or `[env]` table is an
error naming the `wayu path|alias|const add` command), entries.json (must
parse), scripts (error: two sources for one name or a CRLF shebang; warning:
stale or broken builds), script bin entries (`bin/` entries without a script;
`--fix` removes them),
turbo file, dependencies, startup files (lines `wayu optimize` would move,
a second `compinit` counts ~250 ms; generator commands are listed, never
run: doctor does not execute rc file content), directory permissions (a config/data
dir, or a subdir of them two levels deep, symlinks not followed, that is
group- or other-writable is an error: another user could change startup code
or put commands in `bin/`; wayu creates its dirs `0700` whatever the umask).
Doctor asks the selected shell to parse `init`, `core`, `path_sync`,
`plugins`, `turbo`, `tools` and `extra` startup files with `-n`, without
sourcing them. Syntax errors and missing `core` or `path_sync` files for
an initialized shell are errors. A missing interpreter or an outdated
version stamp in a managed startup file is a warning. Use `wayu build` to
refresh generated files. Generated hooks and wrappers use the wayu binary
that wrote them, falling back to PATH if it moves.
Exits `78` when any
check reports an error (warnings don't), so it can gate CI. Supports `--json`.

| Flag | |
|---|---|
| `--fix` | Remove missing / duplicate PATH entries (an entry whose directory cannot be checked, for example under a directory you may not read, stays and is counted), run `wayu optimize`, remove group/other write from wayu dirs (`--yes`, or `--dry-run` to preview) |
| `--profile` | Write a zsh startup profiler script to `<data>/startup_profile.zsh` (see also `wayu build profile`); exits `64` with `--json` or `--fix` |
| `--optimize` | Removed; prints a pointer to `wayu build` / `wayu export` and exits `64` |

### `wayu template`

Default action: `list`. Templates: `developer`, `minimal`, `data-science`,
`full`.

| Action | Arguments | |
|---|---|---|
| `list`, `ls` | | |
| `apply` | `<name>` | Add the template's entries; existing ones are kept, PATH dirs missing on this machine (or not directories) are skipped |
| `help` | | |

### `wayu hooks`

Default action: `list`. Hooks are configured in `hooks.conf`
([config-reference.md](config-reference.md)).

| Action | |
|---|---|
| `list`, `ls` | Show configured hooks |
| `edit` | Open `hooks.conf` in the editor |
| `help` | |

Hooks run outside wayu's config lock (so they may run `wayu`), with their
output shown, and are killed after 30 s (`timeout` in `hooks.conf`).

### `wayu function` (`functions`, `func`, `fn`)

Shell functions as files in the data dir's `functions/` (sourced by
`core.<ext>`, so they can change the shell's state). Default action: `list`.

| Action | Arguments | |
|---|---|---|
| `add`, `new`, `edit` | `<name>` | Create (from a skeleton for the shell, mode `0600`) or open the function file in the editor; without `$EDITOR` / `$VISUAL` and a terminal, print its path instead. A dangling symlink at the path exits `73` |
| `list`, `ls` | | |
| `remove`, `rm`, `delete` | `<name>` | Delete the file (`--yes`) |
| `help` | | |

### `wayu script` (`scripts`)

Standalone executables in any language, on PATH. Sources live in the data
dir's `scripts/` (the directory is the list: `NAME.<ext>`); what runs is
`bin/NAME`, and `core.<ext>` puts the data dir's `bin/` first among wayu's
PATH entries (once it holds a script) in zsh, bash and fish. Interpreted
scripts are linked (`bin/NAME` → `../scripts/NAME.<ext>`, source `0755`);
compiled ones are built into `bin/NAME` (swift: `swiftc -O`, or any build
command a source declares, below). Default action: `list`.

| Action | Arguments | |
|---|---|---|
| `new` | `<name> [--lang <lang>]` | Create `scripts/<name>.<ext>` from a skeleton, open it in the editor, build it. Exit `65` if the name exists or anything (a symlink too) is at that path |
| `edit` | `<name>` | Open the source in the editor, then rebuild it if it changed |
| `list`, `ls` | | Name, language, state, source; `--json` |
| `remove`, `rm` | `<name>` | Delete the source (backed up first) and its `bin/` entry (`--yes`); a `bin/` entry without a script is removed alone |
| `import` | `<file>...` | Move existing scripts in (`--copy` keeps the originals; `--allow-build` runs build commands they declare; `--dry-run` previews) |
| `build` | `[<name>...]` | Build every stale script, or the ones named |
| `help` | | |

| Flag | |
|---|---|
| `--lang <lang>`, `--lang=<lang>` | `new`: `swift`, `python`, `ruby`, `node` (`.js`), `bun` (`.ts`), `bash`, `zsh`, `fish`, `perl`, `lua`, `sh`. Default: `[scripts] default_lang` in wayu.toml, else `swift`. An unknown value exits `64` |
| `--copy` | `import`: keep the original files |
| `--allow-build` | `import`: import files that declare their own build command (below), which wayu then runs now and on every rebuild. Without it such a file makes `import` exit `64` before anything is imported or run (a language preset such as swift's `swiftc -O -o {out} {src}` needs no flag) |

Names: ASCII letters, digits, `_`, and `-` after the first character.

`new` writes a shebang with the absolute path of the interpreter found on
PATH at that moment (`#!/opt/homebrew/bin/python3`); when it is missing
(for swift: `swiftc`) it exits `69` naming it. Without `$EDITOR` /
`$VISUAL` and a terminal it prints the new file's path instead of opening
an editor.

Build commands: a source in any language may declare how it is built in a
comment line (`//`, `#`, `--`, `;`, `/*`, `*`). The whole line must be within
the file's first 20 lines and first 4096 bytes; one further down is ignored:

```c
// wayu: build = cc -O2 -o {out} {src}
```

`{src}` is the source, `{out}` the file the command must write (it becomes
`bin/NAME`; a command without `{out}` is refused). The words are split like a
shell would (quotes, backslashes; no expansions or pipes) and run without a
shell, in the data dir's `scripts/` (never the directory wayu was started
in); the first word is looked up on PATH. Such a source may have any
extension (`tool.c` → `tool`). Swift's `swiftc -O -o {out} {src}` is the same
mechanism as a preset, used when a swift source declares none.

Python with inline dependencies ([PEP 723](https://peps.python.org/pep-0723/))
runs through [uv](https://docs.astral.sh/uv/) without a build: give the
script the shebang `#!/usr/bin/env -S uv run --script` and a `# /// script`
block (it is a python script: `uv` in a shebang is recognised on import):

```python
#!/usr/bin/env -S uv run --script
# /// script
# dependencies = ["requests"]
# ///
import requests
```

Two sources with the same name (`foo.sh`, `foo.rb`) are an error: neither
is built (`script build` exits `1`), `edit` / `build` / `rm` of that name exit
`65`, and doctor reports it. A source whose shebang line ends in CR (CRLF line
endings; it could only fail with `bad interpreter`) is not linked and doctor
reports it; `import` converts such a file to LF.

A compiled script is stale when its source or build command no longer
matches the hash stored in `bin/.NAME.hash` (or the binary is missing); an
interpreted one when its link is missing or wrong. `wayu build`, `wayu reload` (which also
watches the sources) and `script build` rebuild stale scripts (the
`wayu build` that the prompt hook runs starts a background `script build`
instead of waiting for the compiler). A failed
compile prints the compiler's output, exits `1` and keeps the previous
binary.

`import` takes regular text files with a `#!` line, a known extension or a
build command header. The language comes from the shebang's interpreter
(`#!/usr/bin/env X` is read as `X`, skipping env's options and their
arguments: `-u VAR`, `-P dir`, `-C dir`, `--unset=VAR`; trailing version
digits are ignored: `python3.12` → python),
else from the extension. The file keeps its shebang and a known extension
(else gets the language's); a file without a shebang gets one for the
interpreter on PATH. It skips, with the reason: symlinks, binaries (NUL
byte or Mach-O/ELF header in the first 4 KiB), launchers generated by
package managers (shebang inside a venv, pipx or uv tool dir, or a
`console_scripts` stub `from X import F … sys.exit(F())`), wrappers whose
only command is `exec "/abs/path" "$@"` (`launcher for /abs/path`), unknown
interpreters and names that already exist. Imports recheck the name under
the scripts lock. A command with a different extension or the same `bin/`
path also counts as a conflict. A file with a `wayu: build =`
header shows the command (`[build: …]`) in `--dry-run` and in the summary;
unless it is a language preset it needs `--allow-build`. Each file is copied and built
before the original is removed; one that fails to build is skipped and left
in place. A summary lists what was imported and skipped; exit `65` when
nothing was imported.

```bash
wayu script new hello --lang python
wayu script import ~/bin/* --dry-run
wayu script list --json
```

If the original changes while the import is running, wayu keeps the
changed file. Compare it with the imported copy before removing it.
Relative compiler paths in build headers start in the scripts directory.

### `wayu secrets` (`secret`)

Encrypted constants. `wayu const add NAME [VALUE] --secret` stores the value
encrypted (ChaCha20-Poly1305, AAD = the name) in the data dir's
`secrets.json` (`0600`); the 256-bit master key lives in the
[`[secrets] backend`](config-reference.md#secrets) (macOS keychain, Secret
Service, or `secret.key` in the config dir). `const get` decrypts,
`const rm` removes. Default action: `list`.

| Action | Arguments | |
|---|---|---|
| `list`, `ls` | | Secret names and mode (`session` or `run-only`), one per line (never values) |
| `rekey` | | New master key, re-encrypt every secret, drop the session cache |
| `lock` | | Delete the decrypted session cache from every dir it was written to (next shell decrypts again) |
| `run` | `<NAME>... -- <cmd> [args...]` | Run `cmd` with these secrets in its environment |
| `identity` | `[--name NAME]` | (experimental) Print this machine's age recipient (`age1…`) on stdout, creating its identity the first time; stderr shows the `recipient add` command to run on a machine that reads the secrets (`--name`: the name in that command, default `hostname -s`; `NAME` when the hostname is empty or an IP address) |
| `recipient` | `list` (`ls`) `[--json]` · `add <age1…> [--name NAME]` · `rm <NAME> --yes` · `rename <OLD> <NEW>` | (experimental) Machines that can read the secrets (see below) |
| `adopt` | `--yes` | (experimental) Accept the data key in this machine's stanza without a rotation proof: a new machine's first step (prints the fingerprint to compare). Never a key this machine replaced. On a version 1 file this machine knew as version 2: back to one machine |
| `recovery` | `add [--name NAME]` · `rm --yes` · `unlock [FINGERPRINT --yes]` | (experimental) Recovery passphrase (read from stdin, never argv) |
| `help` | | |

The hidden input prompt reads one line. Use a pipe for multiline values.
New values and passphrases are limited to 1 MiB (exit 65). The entire
encrypted file must fit within the 16 MiB read limit. Rekey and recovery
preserve a symlink to the store. When you convert a plain constant, wayu
deletes backups containing that constant and its exact old value.

**Run-only secrets.** `wayu const add NAME [VALUE] --run-only` stores a
secret that shells never export: it is not in the session cache,
`core.<ext>`, `turbo.<ext>` or `export --eval`. `wayu secrets run NAME... --
CMD [ARGS...]` decrypts the named secrets (run-only or not) and replaces
itself with `CMD` (looked up on `PATH`, no shell, no extra process), its
environment being wayu's plus those variables, so the exit status and
signals are `CMD`'s own. Values are never printed; `--dry-run` prints the
names and the command. Exit `64` without `--`, names or a command; `65` for
a name that is not a secret; `127` when `CMD` is not found; `126` when it
cannot be executed. The run-only mark is bound into the encryption (AAD), so
editing it out of `secrets.json` makes the value undecryptable instead of
exporting it. Typical use, an alias that gives one tool its token:

```bash
wayu const add GH_TOKEN --run-only            # value from stdin
wayu alias add gh 'wayu secrets run GH_TOKEN -- gh'
```

Shells load plaintext from a cache named `wayu-<uid>/secrets-<id>.<ext>`.
Wayu uses the first absolute path in `XDG_RUNTIME_DIR` or `TMPDIR`,
falling back to `<data>/run` if neither is absolute or the cache directory
is unsafe. The file is created with mode `0600` in a private `0700`
directory. Logout may leave it on disk. `wayu secrets lock` removes caches
and abandoned temporary copies for this data directory.

`core.<ext>` sources a current cache. On a miss it runs the hidden
`wayu secrets cache` helper once and checks the directory and file again
before sourcing. If the recorded binary has moved, the shell looks for
`wayu` in `PATH`. When the key is unavailable or a value does
not decrypt, the shell prints one `wayu: secrets not loaded: …` line on
stderr and starts without the secrets. The first `add --secret` creates the
key; wayu never creates a new key while `secrets.json` holds values (exit
`78`). Errors reading the store or key exit `78`; write errors `74`.

#### Multi-machine secrets (experimental)

The same `secrets.json` (with `entries.json`) can be read on several
machines without copying any key between them. Each machine has its own age
X25519 identity (`AGE-SECRET-KEY-1…`, kept by the `[secrets]` backend), and
`secrets.json` version 2 wraps one data key to every machine's recipient
(`age1…`); see [config-reference.md](config-reference.md#multi-machine-secrets-experimental).
Experimental: these actions and the version 2 format may change in a minor
release (a format change still migrates automatically). The first command
that can make changes prints a one-time notice on stderr.

```bash
wayu secrets identity                              # on the new machine B: prints age1…
wayu secrets recipient add age1… --name linux-box  # on machine A: prints the data key fingerprint
# sync secrets.json (and entries.json) to B, then on B:
wayu secrets adopt --yes                           # prints the same fingerprint: compare them
```

- `recipient add <age1…> [--name NAME]` needs the data key. The first one
  upgrades a version 1 store to version 2 (backup first, then a verify step;
  a one-time notice says wayu 7.0 cannot read it): the master key becomes the
  data key unchanged, this machine is added as `hostname -s`, value lines are
  untouched. `--name` is required for another machine's key (default
  `hostname -s` for this machine's own; when the hostname is empty or an IP
  address there is no default: `64`, add this machine first with
  `wayu secrets recipient add "$(wayu secrets identity)" --name NAME`). It
  prints the data key's fingerprint (`data key fingerprint: …`) and, for
  another machine, the `adopt` step to run there. `65`: bad or reserved recipient
  (post-quantum `age1pq1…` is reserved, not supported), bad name, duplicate
  name or recipient, or more than 64 recipients. `64`: missing `--name` for another machine.
  For names like `-desk` or `help`, use `--name=-desk` when adding,
  `recipient rename -- -desk help` to rename and
  `recipient rm --yes -- help` to remove.
- `recipient rm <NAME> --yes` drops the machine and always rotates: a new
  data key, every value re-encrypted, re-wrapped to the remaining recipients,
  a rotation proof appended, the session cache and backup copies of
  `secrets.json` dropped. The removed machine can no longer read values
  stored from then on (it already decrypted the old ones: rotate those
  credentials upstream). Machines that have not synced since the `rm` are
  exposed until they do: the removed machine still holds the old key and
  can sign a rotation from it, which such a machine accepts. The recovery
  passphrase survives `rm`: if the removed machine knew it, replace it
  (`recovery rm --yes`, then `recovery add`; `rm` says so). Removing this
  machine or the last recipient is refused (`65`). Without `--yes`: `64`.
  An entry that fails the stanza check is dropped before the check runs on
  the rest, so the `rm` an error names always works.
- `recipient rename <OLD> <NEW>` changes the name.
  `recipient list [--json]` marks this machine and shows the fingerprint of
  its locally pinned key. An unadopted machine has no pin. If the file names
  another key, Wayu warns on stderr. Listing never adopts that key.
- `rekey` on a version 2 store makes a new data key, wraps it to every
  recipient and appends a rotation proof.
- Each machine caches the data key it verified in the backend's existing
  master-key item, with what it verified (local state: that it read
  version 2, the recipients, the ones it saw removed, the keys it
  replaced). Shell start uses it while its fingerprint (`key_id`) matches:
  no public-key operation, no extra fork. A different key is taken from
  this machine's stanza only when the rotation proofs (at most 16) chain it
  to the cached key and it lists no machine this one saw removed; stderr
  prints `adopted data key … (rotation from … verified); recipients: +x,
  -y`. A machine with nothing cached (a new one) takes no key by itself: it
  exits `78` naming `wayu secrets adopt --yes`, which prints the
  fingerprint to compare with the one `recipient add` printed. An unproven
  key, or one listing a removed machine again, is also `78` naming `adopt`:
  compare the fingerprint with `recipient list` on another machine first.
  `adopt` exits `78` when this machine has no stanza.
- A `secrets.json` under a key this machine replaced (an old copy synced
  back) exits `78` ("older than this machine's data key"): get the current
  file again; `adopt` and `recovery unlock` refuse that key too. A version 1
  file on a machine that read version 2 (a downgrade) exits `78` for every
  read and write: sync the version 2 file again, or, going back to one
  machine on purpose, `adopt --yes` (only when every value decrypts with
  this machine's key).
- A machine that is not a recipient prints `wayu: secrets not loaded: this
  machine is not a recipient …; run 'wayu secrets identity' and add it from
  a machine that is` at shell start.
- `recovery add` creates a recovery entry and prints the data key
  fingerprint. Save the passphrase offline and the fingerprint separately.
  Update the saved fingerprint after every rotation. If a recovery entry
  already exists, `add` exits 65. Use `recovery rm --yes` to remove the
  passphrase and rotate the key before running `recovery add` again.
- `recovery unlock FINGERPRINT --yes` installs the recovered key. Get the
  16 lowercase hex digits from `secrets recipient list` on a trusted
  machine or your offline record. The synced file alone cannot confirm a
  new key. Missing confirmation on a new or changed key exits 64. A
  mismatched fingerprint exits 65. When the key is already pinned,
  `recovery unlock` alone verifies the passphrase. Input comes from stdin.
  If the store or pin changes during the prompt, the command stops.
- Recovery passphrases must be at least 12 bytes. A short or wrong
  passphrase exits 65. Wayu accepts only the Argon2id parameters it writes
  (64 MiB, 3 passes, 4 lanes) and rejects other parameters with exit 78
  before prompting.
- Every error exits non-zero and names the command that fixes it.
  `--dry-run` writes nothing (no identity, no key, no notice marker).

### `wayu optimize`

`wayu optimize [--check] [--dry-run] [--yes]`: move the lines installers
append to your shell startup files into wayu, and remove them from the file.
Scanned, in load order, for the current shell (or `--shell`): zsh
`~/.zshenv` and `$ZDOTDIR` (else `~`) `.zshenv`, `.zprofile`, `.zshrc`,
`.zlogin`; bash `.bash_profile`, `.bash_login`, `.profile`, `.bashrc`; fish
`conf.d/*.fish`, `config.fish`.

A line moves only when it still runs in the same shells afterwards:

- It comes **after** the first line that loads wayu, and that line loads it
  unconditionally: `source FILE`, `. FILE` or `eval "$(wayu export --eval)"`
  (also after `builtin` or `command`), `[ -f FILE ] && source FILE` for the
  same file (also `[[ … ]]` or `test`, and `-r`, `-e` or `-s`), or the line
  `wayu init` writes. After any other loader, such as
  `[[ -n "$X" ]] && source …`, one inside an `if`, or `zsh-defer source …`,
  nothing moves from any file.
- It is in a file read only by shells that have loaded wayu: the file with
  the loader line itself; every file in fish; in zsh, every later file when
  `.zshenv` loads wayu, and `.zlogin` when `.zprofile` does. So with the
  loader in `.zshrc` the lines of `.zlogin` stay, and with the loader in
  `.bash_profile` those of `.bashrc` stay. With the loader in `.zshenv`, a
  line moved from `.zshrc` also applies to zsh shells that are not
  interactive, as everything wayu manages does there.

Moved statements run at the loader. The first statement after it that
has to stay also keeps all later lines in place, even in a later startup
file. Blank lines and comments do not interrupt the sequence. The preview
names the file and line that stop it.

An `export --eval` loader can take constants, PATH entries and aliases.
Generators, `fpath` and `compinit` stay in the startup file with that loader.
A second assignment to a plain constant stays in place so earlier references
still see the original value. The generated shell loads constants and paths
before generators and aliases afterwards. A statement stays if moving it
would cross a generator. Wayu checks the plan again under the lock and exits
`74` if a concurrent edit changed which lines can move.

A line that appends a directory (`PATH="$PATH:dir"`, `path+=(dir)`,
`fpath+=(dir)`, fish `fish_add_path --append dir`) stays, also when it
prepends another one: wayu puts its directories in front.

Only top-level statements move: anything inside `if`/`for`/`while`/
`case`/function bodies, a line continued from the previous one (`&&`, `||`,
`|`), here-documents, compound lines, values wayu can't reproduce exactly and
a line whose entry wayu would refuse (for example an alias named after a
reserved word, `alias time=…`) stays untouched.

When lines stay because of the loader line or their file, `wayu optimize` (in
every mode but `--notify`) says so, for example:

```
~/.zshrc:3 loads wayu, but not as a plain 'source' line: the lines after it are not moved
~/.bashrc: 2 lines stay: wayu is loaded from ~/.bash_profile, which not every shell that reads ~/.bashrc reads
```

| Line | Becomes |
|---|---|
| `source <(tool completion zsh)`, `. <(…)`, `eval "$(tool init zsh)"`; fish `tool init fish \| source` | A cached generator (entries.json `generators`): `core.<ext>` runs `_wayu_evalcache tool …` (output cached, regenerated when the binary changes; `wayu build clean` clears it). Only from the interactive file (`.zshrc`, `.bashrc`; fish: any), only for a plain command on PATH whose arguments name an `init`, `completion(s)`, `hook`, `shellenv` or `activate` subcommand; zsh/bash run it in interactive shells only |
| `fpath=(dir $fpath)`, `FPATH=dir:$FPATH` (zsh) | entries.json `fpath` (see `wayu completions fpath`): on `fpath` before wayu's `compinit` |
| `compinit`, `autoload -Uz compinit && compinit -C …` (zsh) | Removed: wayu already runs `compinit` |
| `export PATH=dir:$PATH`, `path=(dir $path)`; fish `set -gx PATH dir $PATH`, `fish_add_path dir` | PATH entries, in front of the list (a later line further in front) |
| `alias name=value` (fish also `alias name value`) | An alias; the value must not expand when defined (`alias x="cd $HOME"` stays) |
| `export NAME=value`; fish `set -gx NAME value` | A constant; a secret-looking name or value is stored encrypted (`const add --secret`). Values may use `$HOME`, `$USER`, `~/` and constants wayu already has |

An existing run-only secret stays run-only when a moved export updates it.
Without `--yes`, wayu shows the line ranges and the list of what moves.
It hides startup text, values, directories and generator arguments in
the preview, `--check`, the prompt notice and `doctor`. If there are changes,
the preview exits `64` unless you use `--dry-run`, which exits `0`. An empty
plan exits `0`.

With `--yes`, Wayu backs up the affected files, rewrites each startup file
atomically, updates entries under the config lock and regenerates the init
files. A startup file backup can retain plaintext secrets until you delete it
or it rotates out. To undo the move, follow the printed restore commands for
each startup file and [restore the entries](#wayu-backup).

| Flag | |
|---|---|
| `--check` | List the optimizable lines and exit `1` when there are any, `0` when there are none. Both `--check` and `--dry-run` prevent writes even with `--notify` and `auto_optimize` |

Open shells notice changes: the prompt hook compares the startup files'
mtimes with `<data>/rc_check.stamp` (a builtin `-nt` test, no fork) and, when
one is newer, runs `wayu optimize --notify` once, which prints
`wayu: ~/.zshrc changed: N lines can be optimized (wayu optimize)` on stderr
(once per change). With `[settings] auto_optimize = true` in wayu.toml it moves
them instead (with backups) and prints what it moved.

### Native shell

Run `wayu` to start the native shell, or pipe commands to its standard input.
`wayu -c 'echo hello'` evaluates one command string and returns its exit status.
`wayu -s [args…]` reads standard input, with the arguments in `$1` and up.
Use `wayu -lc 'echo "$PATH"'` to run a command after login startup.
A command string does not start the line editor. The deprecated `-i`
flag has no effect and prints a warning on stderr.

Run most management commands directly at the prompt, in native scripts or in
a command string such as `wayu -c 'version'`. In Zsh, Bash and Fish, keep
the `wayu` prefix.

```sh
const add EDITOR nvim
env
const get EDITOR
alias add gs 'git status -sb'
path list
```

`const`, `constants` and `env` show the same table of managed constants.
Secret values are masked by default. Use `env --full` to include external
variables or `env --source external` to see only those variables.
`printenv` and `/usr/bin/env` print the raw environment and can expose secrets.

Aliases and functions can override management commands. Use `type NAME` to
check what runs and `where NAME` to see programs on PATH. Use a full path
or `env -- NAME` to run a program that shares a Wayu command name.

| Inside Wayu | What runs |
|---|---|
| `env add`, `env get`, `env list`, `env remove` | The corresponding `const` action |
| `env NAME=value CMD`, `env -i CMD`, `env ls`, `env rm` | The system `env` utility |
| `export NAME`, `export NAME=value` | Export a shell variable. Use `export --check`, `export --eval` or `export --turbo` for Wayu exports. |
| `reload` | Refresh the current session. Use `watch status` to check the file watcher. |
| `find` | The filesystem search utility. Use `search` or `f` for Wayu entries. |
| `login` | The system login program. Use `wayu login edit` to edit login commands. |
| `warp project` | Change the current directory to the best match for `project`. |

Commands support pipes, file redirection (including `2>` and `2>&1`), sequencing, and
conditional execution (`&&`, `||`). Use `cd`, `export`, and `unset` to change
session state. `cd -` prints the directory it changes to. `exit` and `return`
take decimal statuses. Use `jobs`, `fg`, and `bg` to manage jobs started with `&` or
suspended in the foreground. Use `wait` without arguments to wait for all
running background jobs in the current shell. It returns zero after they finish,
regardless of their exit codes, and returns nonzero if a job remains stopped.
Use `wait %1` for job 1 or `wait "$!"` for the most recent background job.
`$!` holds the PID of the final process in the pipeline. Either form waits for
the whole pipeline and returns its pipeline status. With multiple
operands, `wait` returns the status of the last operand. Wayu retains the 256
most recently completed job statuses. Jobs found complete at the same time
are recorded in the order they started, so when more than 256 finish before
the next `wait` or prompt, the earliest ones are dropped and `$!` keeps its
status. A targeted wait consumes its status, and bare `wait` clears completed
statuses. An unknown, dropped or already consumed job returns 127.

`read [-r] NAME` reads one line from standard input into a shell variable and
preserves surrounding spaces. Use `read -r name <file` to preserve backslashes.
Plain `read` handles backslash escapes and backslash-newline continuation. At
end of file it assigns any remaining text and returns status 1. A line longer
than 16 MiB is an error (status 1, the variable unchanged).

`umask` prints the current file creation mask in octal. `umask 077` sets it
for subsequent file creations and child processes.

`echo`, `printf`, `true`, `false`, `pwd`, `test` and `[` are builtins, so
they don't start a process. They behave like bash's: `echo` takes `-n`, `-e`
(expand backslash escapes) and `-E`; `printf [--] FORMAT` reuses its format while
arguments remain and implements `%s`, `%b`, `%c`, `%d`, `%i`, `%o`, `%u`,
`%x` and `%X` with flags, width and precision; `test` and `[` take the POSIX
file, string and integer operators plus `==`, `<`, `>`, `-nt`, `-ot` and
`-ef`, and exit 2 on a malformed expression. A `printf` format with another
conversion (such as `%f`) and a `test` operator not listed run the system's
`printf` or `test` instead. A managed function with one of these names takes
precedence.

Arithmetic expansion evaluates signed 64-bit decimal integers. For example,
`n=4; echo "$((n * (2 + 3)))"` prints `20`. Expressions support parentheses,
unary signs, and `+`, `-`, `*`, `/`, and `%`. Division truncates toward zero.
Use `name` or `$name` for a numeric variable. Empty or unset variables count
as zero. Invalid operands, division by zero, and overflow produce an error
and prevent the affected command from running.

**Failures and cleanup.** A nonzero exit status stops a native script, commands
read from standard input, or the current submission at the prompt. The
interactive shell stays open. Wayu writes the command name, location, and
numeric status to the shell’s standard error. An external program’s own
messages follow its redirections. Use `wayu ./task.wy 2>&1` to combine both
streams. Exit codes can have program-specific meanings.

Use `if` to test a result or `||` to recover.
`! command` tests and inverts the status of the whole pipeline. Success becomes 1
and any nonzero status becomes 0. Neither stops the script. A loop condition and the left
side of `&&` also test a status. A function with an unhandled failure stops
at that point and returns its status to its caller. A failed command
substitution stops the enclosing command before it runs.

```sh
download primary.url || download mirror.url
if ! grep -q TODO notes.txt; then echo "No TODO left"; fi
```

A pipeline returns its rightmost failing stage’s status. If the only failure is
an upstream process receiving SIGPIPE because its reader finished, the pipeline
succeeds. For example, `./build | tee build.log` exposes a failed build, and
`yes | head -n 1` succeeds. Launching a background pipeline returns immediately.
Use `wait "$!"` to collect its status.

Use `defer` followed by a single foreground command to register cleanup.
Wayu captures its arguments and redirection paths immediately, then runs the
registered commands in reverse order when the function, sourced file,
command substitution, or script exits. At the interactive prompt, top-level
cleanup runs on shell exit. For a sequence of cleanup commands, define a
function and defer the function call. At most 10,000 deferred commands can
be pending at once; `defer` past that fails with status 1.

```sh
tmp=$(mktemp)
defer rm -f "$tmp"
./build > "$tmp"
publish "$tmp"
```

An unhandled failure, `return`, or `exit` runs pending cleanup. Scripts also
run cleanup after `SIGINT`, `SIGTERM` and `SIGHUP` and exit with 128 plus the
signal number. An inherited ignored signal stays ignored. The original
failure status takes priority. If the scope otherwise succeeded, the first
cleanup failure supplies the status, and the remaining cleanups still run.

Wayu scripts use the `.wy` extension. From any shell, pass the file to
`wayu`. The script receives its path in `$0` and its arguments in `"$@"`.
Inside Wayu, direct execution (for example `./build.wy` or `./deploy.zsh`)
requires execute permission. A permission denial exits with status 126.
The shebang selects the interpreter. For executable text files without a
shebang, the system's `execvp` fallback uses `/bin/sh` regardless of the
filename extension. Explicit interpreter calls such as `wayu build.wy` or
`zsh deploy.zsh` only need read permission on the script.

A launched script runs in a child process and returns its exit status.
Use `source ./setup.wy` to apply native commands to the current session.
To run a Wayu script directly from another shell, give it execute permission
and start it with `#!/usr/bin/env wayu`.

The native shell loads Wayu’s PATH entries, plain constants, managed aliases,
directory aliases from `alias-sources.conf` and managed functions at startup.
Before each prompt, and before each line read from standard input, it checks
whether `entries.json`, `alias-sources.conf`, a listed alias directory,
`functions/` or the scripts `bin/` directory changed, and reloads them. An
alias, PATH entry or constant added from any terminal applies to open native
sessions from their next command line. Aliases added with `--host-only` are
not loaded. A removed PATH entry leaves
`PATH` unless the directory was already on it when the session started. A removed constant is unset unless the session changed its value.
Dependent constants see the removal on the same reload. Constants expand
in store order. A reference to the same name or a later constant uses its
value from before Wayu first applied that name. An explicit session change
to a later constant takes precedence. For example, a constant
defined as `ROOT=$ROOT/bin` adds the suffix once across repeated reloads.
The `reload` builtin refreshes the session immediately. Newly loaded aliases
apply on the next command line. If `entries.json` is malformed, the session
reports it once and keeps its current configuration. `reload` returns 78.
A new session skips the file until you fix it.

Edit general settings in `wayu.toml` with `wayu config edit`. Use
`source <file>` to run native commands in the current session.

The built-in `z <keywords>` jumps to a directory visited with `cd` or `z`.
Interactive sessions store visits in `<data>/directories.json`. Native
scripts, `-c` and piped input can search visits without updating them. Keywords
match in order, ignoring case. The final keyword must end in the last path
component, so `z wayu` can select `~/dev/wayu` without landing in its
`tests` subdirectory. Visits gain rank. The last visit multiplies that rank
by 4 within one hour, 2 within one day, 0.5 within one week, or 0.25 after
that. When total rank exceeds 10,000, Wayu scales it back to 9,000 and drops
entries below 1. `z` goes home and `z -` returns to the previous directory.
All keyword lookups use Wayu’s history.

If `[tools] zoxide` uses `evalcache` with `init` outside a login-only
section, its arguments also configure native jumps. `--cmd NAME` renames
`z`, `--no-cmd` disables it and `--hook` selects when visits are recorded
(`pwd` on directory changes, `prompt` at the prompt, `none` to disable).
Set `_ZO_ECHO=1` to print the destination.

Use `wayu warp edit` to browse or edit this history.

Managed functions in Bash, zsh, or Fish run in the corresponding interpreter
as child processes. Directory and environment changes inside a managed
function are local to that process. Shell-specific editor plugins and rc files
belong to their respective interpreters. Use native functions to change the current session, for example
`mkcd() { mkdir -p "$1" && cd "$1"; }`. Functions accept positional parameters
(`$1`, `${1}`, `${1:-default}`), `"$@"`, `$#`, `${#}`, `${@}`, and `return [status]`.
`:` does nothing and succeeds, and `.` is the same as `source`. Use `if/elif/else/fi`, `for name in ...; do ...; done`,
`while`, and `until` at the prompt, in a sourced file, or with `-c`. Use `break` to leave the nearest loop and `continue` to skip to its next iteration.

**What the native shell does not have.** Wayu rejects `[[ … ]]` (use `[ … ]`
or `test`), `case`, `{ …; }` groups, `( … )` subshells, `function name { …; }`,
`select`, `coproc` and here-documents (`<<`). It reports unsupported shell
builtins by name, including `ulimit`, `getopts`, `hash`, `unalias`, `fc`, `local`,
`declare`, `typeset`, `readonly`, `shift`, `set`, `eval`, `exec`, `trap`, `let`,
`shopt`, `setopt`, `unsetopt`, `pushd`, `popd`, `dirs`, `history`, `disown`,
`builtin`, `times`, `suspend`, `logout`, `mapfile` and `readarray`.
Run scripts written for other shells with their interpreter (`bash script.sh`,
`zsh script.zsh`) or through their shebang.

A standalone assignment such as `editor=vim` sets a shell variable. Use
`export editor` to pass it to children or `EDITOR=vim git commit` for one command.
`${editor:-vi}` supplies a default when the variable is unset or empty.
`${#editor}` counts characters. `$$` is the shell PID. Use `"$@"` or `"${@}"`
for separate arguments, including empty ones. `"$*"` joins them with a space
by default. Unquoted values split on spaces, tabs and newlines. An unquoted
`~` before a slash or by itself expands to `$HOME`, including after `=` or `:`
in `path=~/bin:~/tools`.
`branch=$(git branch --show-current)` captures stdout and trims trailing newlines. Double-quote a substitution to keep its output in one argument.
Set `[settings] capture_bytes` in `wayu.toml` to cap each substitution, including nested ones. An overflow discards the expansion and returns 65. Use `||` to recover. A streaming pipeline can pass any amount of data.
Use `type name`, `where name`, or `command -v name` to look up a command.

Login shells run [`login.wy`](#wayu-login) if it exists.
On macOS a login session first builds `PATH` the way `path_helper`
does for zsh and bash logins: the directories in `/etc/paths`, then those in
each file of `/etc/paths.d` in name order, then the inherited `PATH`, each once.
Wayu's PATH entries go in front of that list. Start one with `wayu -l`, `wayu --login`, or `wayu -lc 'echo hello'`. Arguments after the command string set `$0`, `$1`, and the remaining positional parameters.

Interactive sessions leave a blank line before each subsequent prompt.
Ctrl+L clears the visible screen and redraws the prompt, preserving the current
command and cursor position. Configure suggestion acceptance with
`[autosuggest] accept_keybind = "ctrl+y"` and the prompt toggle with
`[prompt.interactive] toggle_key`. Other native editor bindings are fixed.

At the prompt, Ctrl+N/P cycles history suggestions and Right accepts
the displayed suffix. Ctrl+Y also accepts it by default. Suggestions include saved
shell history and configured Atuin history, with command names as a fallback. Tab cycles matching commands and paths. It can resolve session variables,
including unexported ones, and quotes literal tildes. It skips command
substitutions. When Fish is installed, Tab also
loads command-specific argument and flag completions from Fish and from
`<data>/completions/<command>.fish`. Simple aliases use the underlying
command’s completions. Up/Down recall previous lines. Home and End move to
the start and end of the line, Delete removes the next character and Ctrl+_
undoes an edit. The editor and history picker keep the first MiB of a
bracketed paste and stop after 500 ms without input. Ctrl+R opens a history picker
below the prompt, starting from the current line as the query. It lists each
distinct command once, newest next to the query line: Wayu's history, then the
launching shell's saved history, then Atuin's newest 10,000 records when Atuin
is configured. Each row shows how long the command took (red when it failed)
and how long ago it ran, when the record says. Every space-separated word must match: commands that contain
each word come first, then commands that contain its letters in order. A word
with an uppercase letter matches case. Up/Down (or Ctrl+P/N, Ctrl+R/S) and
PageUp/PageDown choose, Ctrl+U clears the query and Ctrl+W deletes its last
word. Enter runs the choice; Tab puts it on the line for further editing. Esc,
Ctrl+C or Ctrl+G closes the picker and leaves the line as it was. Set `[prompt]`
`vi_mode = true` to enable vi insert and normal modes. Interactive history is stored under
the wayu data directory in `history.jsonl` once each command finishes, with its
start time, duration and exit status; a leading space omits a command
from history. History is recorded only in interactive sessions.

```sh
wayu -c 'printf "%s\n" one two | wc -l'
```

### `wayu warp`

In the native shell or an initialized interactive Zsh, Bash, or Fish shell,
`wayu warp <words...>` changes to the highest-scoring matching directory.
Wayu automatically learns visits in initialized interactive shells. Zsh and Fish
record directory changes as they happen. Bash records ordinary changes at the next
prompt and Warp jumps immediately. Repeated prompts in the same directory add
no visits. The score combines visit rank and recency. Words match in order and the last
word matches the destination directory name. The current directory and missing
directories are skipped. Invoking the executable directly prints the path.

The `edit` action opens the directory history editor. Type to filter by path,
then use ↑/↓ or Ctrl+N/P to move. The preview shows the selected directory’s
contents. Ctrl+W raises its rank, Ctrl+S lowers it, Ctrl+D asks to forget it
from history, and Ctrl+R reloads the database. Esc closes the editor. With
redirected input or output, `wayu warp edit` prints a score-and-path listing.

The `search` action opens a picker. Optional words narrow the initial list.
Enter writes the selected directory path and a newline to standard output.
The interface uses the controlling terminal, so piping captures only the path.
Cancelling or finding no matches exits 1 with empty stdout. If there are matches
but no controlling terminal, selection exits 69.

```sh
wayu warp search projects | tee selected-directory.txt
```

### `wayu reload` (`watch`, `hot-reload`)

`wayu reload [start|stop|status|regenerate]`. `start` (the default) watches
wayu.toml, config.<ext>, entries.json and secrets.json and regenerates the init files on
change (debounced) until interrupted (a secrets.json change, including the
file appearing or going away, also drops the secrets session cache; script
sources too: an edit rebuilds the script); `stop` stops
a running watcher; `status` says whether one runs; `regenerate` (`regen`)
regenerates once. The running watcher holds a lock on `<data>/watcher.lock`;
`stop` and `status` treat a `watcher.pid` without that lock held as stale
(only `stop` removes it, nothing is signalled), and `start` refuses while it is held. `stop`
signals only the process holding the lock, and only when `watcher.pid`
names it (otherwise it exits `1` without signalling). The watcher rebuilds
scripts before regenerating startup files under the config lock. Stopping
the watcher cancels the active rebuild before the watcher releases its lock.
An invalid `wayu.toml` leaves the previous startup files in place on a
watcher or prompt refresh. Manual `reload regenerate` exits `78` for an invalid
config and `66` if it cannot read the existing file. A failed refresh leaves
the watcher running for the next edit. `--dry-run` previews start, stop or regeneration without writing
files or signalling processes.

### `wayu version`

Prints `wayu vX.Y.Z`.

### `wayu help`

Prints the global help: commands, actions and global flags. Each command's
flags are in its own help (`wayu <command> help`).

| Action | |
|---|---|
| *(none)* | The global help |
| `examples` | Example commands for common tasks |
| `codes` | Exit codes and what they mean (the table under [Exit codes](#exit-codes)) |

Any other word exits `64` with the global help.

## JSON output

The commands below accept `--json` and write one JSON document to stdout.
Errors go to stderr. Help also accepts the flag. Other commands exit `64`.
This example shows the output of `wayu alias list --json` for one active
alias, formatted for readability.

```json
{
  "aliases": [
    {
      "alias": "gs",
      "command": "git status -sb",
      "source": "wayu"
    }
  ]
}
```

Each document is an object. The **Array** column names the field that
holds the results, which is `[]` when empty. Fields are strings unless
marked otherwise. New fields may appear in later versions.

| Command | Array | Fields in each item | Other top-level fields |
|---------|-------|---------------------|------------------------|
| `path list` | `paths` | `path`, `source`, `exists` (bool) | — |
| `alias list` | `aliases` | `alias`, `command`, `source`, optional `host_only` (bool) | — |
| `const list` | `constants` | `constant`, `source`, `value` or secret flags (below) | — |
| `plugin list` | `plugins` | `name`, `enabled` (bool), `priority` (int), `shell`, `url`, `commit`, `installed_path`, `conflicts` (array) | `count` and `enabled` (int) |
| `backup list` | `backups` | `file`, `count` (int), `entries` (array) | — |
| `script list` | `scripts` | `name`, `lang`, `source`, `bin`, `compiled` and `stale` (bool) | `count` (int) |
| `secrets recipient list` | `recipients` | `name`, `recipient`, `this_machine` (bool) | `key_id`, `recovery` (bool) |
| `search QUERY` | `results` | `type`, `name`, `value`, `match`, `field`, `score` (int), optional `secret` (bool) | `query`, `count` (int) |
| `doctor` | `checks` | `name`, `status`, `message`, `fixable` (bool) | `summary` (object) |

- **Paths, aliases and constants.** The `source` is `wayu`, `wayu (inactive)`
  (saved but absent from this shell) or `external`. The `--source` and `--full`
  flags filter rows. Aliases added with `--host-only` have `host_only` set to `true`.
- **Constants.** Wayu masks secret-looking values as `********` unless you pass
  `--reveal`. Encrypted constants omit `value`, set `secret` to `true` and report
  `wayu (secret)` or `wayu (secret, inactive)`. Run-only secrets also set
  `run_only` to `true` and report `wayu (run-only)`.
- **Plugins.** The `shell` is `zsh`, `bash`, `both`, `fish` or `any`. Each
  conflict has a `kind` (`function`, `alias` or `env`), a `name` and a `with`
  field naming another plugin or `entries.json`.
- **Backups.** Each entry has `index` and `size_bytes` (integers), `timestamp`
  (ISO 8601 UTC), `path` and `pre_restore` (bool).
- **Recipients (experimental).** The local pin `key_id` is empty before adoption
  and on version 1 stores. Version 1 also returns an empty `recipients` array.
- **Search.** The `field` is always `name`. Encrypted constants set `secret`
  to `true` and return an empty string for `value`.
- **Doctor.** The `status` is `ok`, `warning`, `error` or `info`. The `summary`
  counts `ok`, `warnings`, `errors`, `info` and `fixable` as integers.

## Plain output

List views draw a table: a rounded frame, the column headers, the entry name
in the first column, and the counts and hints on a line under it. The frame
stays when colors are off (`NO_COLOR`, `--no-color`, output not a terminal).
`--plain` prints the rows only: one line per row, no header, frame, colors,
counts or hints, and nothing at all for an empty list (exit `0`). Piped or
redirected, cells are separated by a tab, for `cut`, `awk -F'\t'`, `sort`
or a `while read` loop; on a terminal the columns are aligned with spaces
instead. A tab, a
newline or another control character in a value is printed escaped (`\t`,
`\n`), so a row is always one line.

| Command | Columns |
|---------|---------|
| `path list` | path, source (`wayu`, `wayu (inactive)`, `external`) |
| `alias list` | alias, command; source with `--full`, `--source all` or `--source inactive`; scope (`all` or `host only`) once an alias has `--host-only`. With `--full`, the aliases of external alias sources follow as alias, command |
| `const list` | constant, value (masked like the table unless `--reveal`), source |
| `secrets list` | name, scope (`session` or `run-only`) |
| `secrets recipient list` | name, recipient, `this machine` or empty |
| `search QUERY` | name, kind (`path`, `alias`, `const`), match (`exact`, `prefix`, `substring`, `acronym`, `fuzzy`), value |
| `completions list` | file, size, first line |
| `backup list [type]` | file, number (newest is `1`), size, time (UTC); a note (`pre-restore` or empty) once a backup has one |
| `plugin list` | name, status (`enabled` or `disabled`), priority, shell, url |
| `template list` | name, description |
| `hooks list` | hook, command, status (`ok`, `INVALID …`, `placeholder inside '...'`) |
| `function list` | name, file |
| `script list` | name, language, status (`ok` or `stale`), source |

```sh
wayu alias list --plain | cut -f1            # alias names
wayu path list --plain | cut -f1             # PATH dirs, in order
```

## Exit codes

BSD `sysexits.h` values (`EXIT_*` in `src/interfaces.odin`):

| Code | Name | Meaning |
|---|---|---|
| 0 | `EXIT_SUCCESS` | Success (also: nothing to do) |
| 1 | `EXIT_FAILURE` | General error (e.g. the editor exited non-zero); `optimize --check`: lines can be optimized |
| 64 | `EXIT_USAGE` | Bad usage: unknown command, action or option; missing argument; `--json` where unsupported; missing `--yes` |
| 65 | `EXIT_DATAERR` | Bad input: invalid name or value, no such entry, unknown template, `toml validate` failed |
| 66 | `EXIT_NOINPUT` | Input file or directory not found or unreadable (`path add` of a missing dir) |
| 69 | `EXIT_UNAVAILABLE` | A required tool is not installed (`script new`: the language's interpreter or compiler) |
| 71 | `EXIT_OSERR` | Could not set up the terminal; out of memory |
| 73 | `EXIT_CANTCREAT` | Cannot create an output file or directory |
| 74 | `EXIT_IOERR` | Read/write failure, including a saved change whose required host runtime could not be refreshed, or failed git operation |
| 77 | `EXIT_NOPERM` | Reserved for permission denied. Management commands currently report unreadable input or I/O errors with 66 or 74. |
| 78 | `EXIT_CONFIG` | Configuration problem: not initialized, invalid `hooks.conf`, `entries.json` or `plugins.json` (`build`), relative `WAYU_CONFIG_DIR` / `WAYU_DATA_DIR`, `doctor` found an error, `export check` found no current turbo file |
| 126 | `EXIT_EXEC_NOT_RUNNABLE` | Native shell or `secrets run`: the command was found but cannot be executed |
| 127 | `EXIT_EXEC_NOT_FOUND` | `secrets run`: the command was not found |

Interrupted (`SIGINT`, `SIGTERM`, `SIGHUP`) while a child process runs (git,
a compiler, a profiled shell), wayu kills the child's whole process group,
undoes a partial `plugin add` clone and exits `128 + signal` (`130` for
Ctrl-C, `143` for `SIGTERM`, `129` for `SIGHUP`).

### Exit code examples

Run against a freshly initialized config (`wayu init`) by
`tests/integration/exit_codes.odin`; keep the table format
(`` | `wayu …` | code | `` ).

| Command | Exit |
|---|---|
| `wayu --version` | 0 |
| `wayu toml validate` | 0 |
| `wayu toml` | 0 |
| `wayu path list --json` | 0 |
| `wayu alias add gpf 'git push -f' --dry-run` | 0 |
| `wayu bogus` | 64 |
| `wayu path list --dryrun` | 64 |
| `wayu path add /tmp --json` | 64 |
| `wayu path add` | 64 |
| `wayu alias check` | 64 |
| `wayu toml bogus` | 64 |
| `wayu hooks bogus` | 64 |
| `wayu config bogus` | 64 |
| `wayu login bogus` | 64 |
| `wayu doctor bogus` | 64 |
| `wayu path list --source bogus` | 64 |
| `wayu --shell bogus path list` | 64 |
| `wayu init extra` | 64 |
| `wayu init --template` | 64 |
| `wayu search` | 64 |
| `wayu plugin priority` | 64 |
| `wayu doctor --optimize` | 64 |
| `wayu doctor --fix` | 64 |
| `wayu secrets run` | 64 |
| `wayu const add NAME --run-only --json` | 64 |
| `wayu alias add gpf git push -f` | 64 |
| `wayu const get NO_SUCH_NAME` | 65 |
| `wayu secrets run NO_SUCH_NAME -- true` | 65 |
| `wayu path rm /no/such/dir` | 65 |
| `wayu alias add 'a b' x` | 65 |
| `wayu const add PATH /x` | 65 |
| `wayu path add /etc/hosts` | 65 |
| `wayu plugin rm no-such-plugin` | 65 |
| `wayu template apply no-such-template` | 65 |
| `wayu path add /no/such/dir` | 66 |
| `wayu completions add ../x /etc/hosts` | 65 |
| `wayu completions rm ../x` | 65 |
| `wayu completions add jj /no/such/_jj` | 66 |
| `wayu config edit unexpected` | 64 |
| `wayu login edit unexpected` | 64 |
| `wayu completions zsh unexpected` | 64 |
| `wayu function rm no_such_function` | 66 |
| `wayu script rm no_such_script --yes` | 65 |
| `wayu script new x --lang cobol` | 64 |
| `wayu optimize --check` | 0 |
| `wayu optimize bogus` | 64 |
| `wayu completions fpath bogus` | 64 |
| `wayu completions --generate` | 64 |
| `wayu completions list -g` | 64 |
| `wayu doctor --profile --json` | 64 |
| `wayu doctor --fix --profile --yes` | 64 |
| `wayu export --eval --check` | 64 |
| `wayu path list x` | 64 |
| `wayu secrets lock x` | 64 |
| `wayu secrets adopt` | 64 |
| `wayu secrets recipient rm laptop` | 64 |
| `wayu secrets recipient bogus` | 64 |
| `wayu secrets recovery rm` | 64 |
| `wayu secrets identity --json` | 64 |
| `wayu secrets recipient add age1notakey --name x` | 65 |
| `wayu secrets recipient add age1pq1qqqqqqqqqqqqqqqq --name x` | 65 |
| `wayu build --test` | 64 |
| `wayu build --snapshot` | 64 |
| `wayu build --full` | 64 |
| `wayu plugin search -c=dev` | 64 |
| `wayu export check` | 78 |

With no entry store or initialization, `path`, `alias` and `const` exit `78` when listing entries.
`wayu doctor` exits `78` and `wayu toml validate` `65` when wayu.toml does
not parse; every command that reads entries.json exits `78` when it does not
parse, except a native shell session (interactive, `-c` or a script), which
reports it and starts without the file's entries.

### When a runtime file cannot be refreshed

A command that changes stored configuration saves it first, then refreshes
the generated files of every set-up shell. The required files are
`core.<ext>`, `path_sync.<ext>`, a wayu-managed `init.<ext>`, an existing
`turbo.<ext>`, zsh's `plugins/config.zsh` and, for `build` and `init`,
`plugins.<ext>`. When one of them cannot be written:

- The saved change is kept. The other set-up shells are still refreshed.
- stderr names the shell and the file
  (`wayu: could not refresh bash runtime file <path>`), then says the
  changes were saved and to run `wayu build`. A zsh bytecode file that cannot
  be removed is named on its own line.
- The command prints no closing success line and exits `74`.

This applies to `path`, `alias`, `const`, `template apply`, `optimize`,
`config edit`, `completions fpath`, `script`, `backup restore` and
`plugin restore`; `build`, `init` and `reload regenerate` exit `74` the same
way. Correct the path, then run `wayu build`: it publishes the saved state,
and running it again changes nothing. `build` refreshes `init.<ext>` and
`turbo.<ext>` only where they exist: if the path you removed was one of
them, recreate it with `wayu init --shell <shell>` or
`wayu export --shell <shell>`. An invalid plugins.json still exits `78`, with
any file failure of the same run on stderr.

A failed write of `entries.json` is a different outcome: it also exits `74`,
but saves nothing, leaves the runtime as it was and does not say "saved".
`doctor --fix` lists an unfinished fix under "Manual fixes needed" and keeps
its own exit status. `wayu watch` prints the diagnostic and keeps watching.
`--dry-run` writes nothing, and a user-edited `init.<ext>` is never
rewritten. A command that runs hooks (see
[hooks.conf](config-reference.md#hooksconf)) still runs its post-hook for the
saved change, and the repairing `wayu build` runs no entry hook.

Tested by `tests/integration/exit_codes.odin` and
`tests/integration/test_publication.rb`.

## Environment variables

| Variable | Effect |
|---|---|
| `WAYU_CONFIG_DIR` | Config dir (wayu.toml, extra/tools, hooks.conf); default `~/.config/wayu`. Must be absolute (else exit `78`) |
| `WAYU_DEBUG` | Set to `1` to print debug-build diagnostics to stderr. |
| `WAYU_DATA_DIR` | Data dir (entries.json, functions/, scripts/, bin/, plugins, generated init files, completions, backups); default `${XDG_DATA_HOME:-~/.local/share}/wayu`. Must be absolute (else exit `78`) |
| `XDG_DATA_HOME` | Base of the default data dir (ignored when relative) |
| `SHELL` | Zsh, Bash or Fish. If the login shell is wayu or unknown, manager commands use `[shell] type`, then an existing init file (Zsh, Bash, Fish in that order), then Zsh. `--shell` takes precedence. |
| `WAYU_PLAIN` | Any nonempty value disables colors. Use `--plain` to remove the table frame and headings too. |
| `WAYU_LOCK_WAIT` | Seconds to wait for another wayu command, 60 by default. Use `0` to wait indefinitely. Invalid values outside the whole numbers 0–86400 warn and use 60. A waiting command reports the wait after one second and exits `74` at the limit. |
| `NO_COLOR` | Disable colors (wins over `FORCE_COLOR`) |
| `FORCE_COLOR`, `CLICOLOR_FORCE` | Keep colors when stdout is not a terminal |
| `EDITOR`, then `VISUAL` | Editor for config, hooks, functions and scripts. Arguments such as `code --wait` are allowed. |
| `COLUMNS` | Table width when not writing to a terminal |
| `XDG_CACHE_HOME` | Base of the `[tools]` evalcache |
| `WAYU_GIT_TIMEOUT` | Seconds per plugin Git command (1–86400). Default 600 for clones and fetches, 60 for remote checks, 30 for local commands |
| `ESCDELAY` | Warp editor: milliseconds that separate `Esc` from an Alt+key chord (default 100) |
