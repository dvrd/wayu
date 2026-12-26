# agents.md

Agent instructions for AI coding assistants working in this repository.

# Rules

* Omit the alias when it repeats the last component of the import path. Write `import "core:encoding/endian"` and `import "shared:surf"`. Use an explicit alias when the code needs a different local name.

* Leave a blank line between the closing `}` of a completed brace-delimited construct and the next statement or declaration. This applies to structs, procedures, control-flow statements, and braced literals, including single-line forms.

*NOTE*: The only exception is an `if` immediately followed by a `defer` that frees memory. Keep those lines together:

```odin
data, err := os.read_entire_file(path, context.allocator)
if err != nil {
	return err
}
defer delete(data)

process(data)
```

Leave a blank line after every complete `defer` statement, including between consecutive defers and before a closing brace. For a deferred block, place the blank line after its closing brace.

## Project Overview

wayu is a native shell and shell configuration manager written in Odin. It manages PATH entries, aliases, environment constants, `[tools]` loaders, a native prompt (zsh, fish), plugins, functions and completions. User-edited files live in the config dir `~/.config/wayu/` (`WAYU_CONFIG_DIR`): wayu.toml, hooks.conf, extra.<ext>, tools.<ext>. Data wayu manages lives in the data dir `${XDG_DATA_HOME:-~/.local/share}/wayu/` (`WAYU_DATA_DIR`): entries.json (PATH entries, aliases, constants), plugins.json, functions/, scripts/, bin/, and the generated runtime files (init.<ext>, core.<ext>, path_sync.<ext>, plugins, completions, backups, the lock).

User docs: [README.md](README.md) (install, shell setup, upgrade), [docs/cli.md](docs/cli.md) (every command/flag, `--json` shapes, exit codes), [docs/config-reference.md](docs/config-reference.md) (wayu.toml, entries.json and the other config files), [docs/UPGRADING.md](docs/UPGRADING.md) (behavior changes per release), [docs/STABILITY.md](docs/STABILITY.md) (what is stable, migration and deprecation policy).

**Current version**: see `VERSION` constant in `src/main.odin` (single source of truth) — run `./bin/wayu --version` to print.
**Supported shells**: Zsh (primary), Bash, Fish (core.fish: [tools], functions/, live PATH sync, native prompt, turbo export)

## Build & Development Commands

> Build system is `./build_it` (an Odin binary at repo root, source in `build/build.odin`). There is no Taskfile.
> The Odin compiler is pinned in `.github/odin-release` as `<version>:<commit>` of `odin-lang/Odin` master (not an upstream release), with the LLVM major to build it with in `.github/odin-llvm`. CI and releases build that commit from source; `./build_it` warns when the local `odin` is another commit.

```bash
# Bootstrap after cloning and after changes in build/
odin build build -out:build_it

# Build
./build_it              # Production build (default)
./build_it debug        # Development build (debug symbols + ODIN_DEBUG)
./build_it check        # Type-check only — fastest way to verify compilation
./build_it install      # Install to /usr/local/bin ($PREFIX/bin; copies through sudo when not writable); refuses if Homebrew manages wayu (--force)

# Test
# Each test command has a time limit (unit 20 min, Odin integration 30, each Ruby suite 15); WAYU_TEST_TIME_LIMIT=<seconds> overrides it
./build_it test         # Unit tests (runs tests/unit/; leaks/bad frees fail; output + failed names shown)
./build_it test test_wayu.test_x,test_wayu.test_y   # run only these tests

# Run with args during dev
./build_it && ./bin/wayu path list
./build_it dev path list   # debug build + run
```

**Integration tests** (Odin and remaining Ruby suites; each suite builds `bin/wayu` first unless `WAYU_BIN` is set, and runs in a temp HOME):
```bash
./build_it integration          # every Odin and Ruby integration suite
./build_it integration integration.path_entries   # one Odin test
WAYU_BIN=$PWD/bin/wayu ./build_it integration integration.exit_codes   # skip the rebuild
```

**Website** (`docs/`, GitHub Pages at wayu.dvrd.io): `./build_it docs` renders each docs page from `docs/*.md` (`build/markdown`) into `build/docs_shell.html` as static `docs/docs/<id>/index.html`, plus the overview, `docs/sitemap.xml` and the landing page's test count (`build/site.odin`, pages and their sidebar groups in `DOC_PAGES`). Run it after editing any of those: `./build_it docs --check` (CI) fails on a stale generated file. Hand-written: `docs/index.html` (the landing page, its styles and scripts inline), `docs/404.html`, `docs/ui.css` (tokens and components every page shares), `docs/docs/docs.css` / `docs.js`. The landing page's terminal replays recorded wayu output (the `demo-rec` JSON): record it again when that output changes.

## Branching & releases

- **`develop` is the integration branch.** All work (features, fixes, review
  follow-ups, whole roadmap phases) merges into `develop`; pushes there run CI
  but never release.
- **`main` is release-only.** Every push to `main` triggers
  `.github/workflows/bump.yml` → version bump, GitHub release, Homebrew update.
  Merge `develop` → `main` only when the maintainer explicitly says to ship;
  never push or merge to `main` on your own. A batch of phases ships as one
  version.
- PRs into `main` must come from `develop` (or `hotfix/*` for an urgent,
  maintainer-approved fix); `.github/workflows/main-guard.yml` fails any other
  source. A `hotfix/*` merged to `main` is merged back into `develop` right
  after.
- A phase/ticket is "done" when it is merged and CI-green on `develop`.
- Keep `docs/UPGRADING.md` "## Unreleased" up to date on `develop`: the
  release renames it to the version (`.github/scripts/upgrading-version.sh`)
  and publishes it as the release's upgrade notes (`release-notes.sh`).
- If the release commit and tag were pushed before a job failed, use
  “Re-run failed jobs” on the original run. If the version has no GitHub
  release, starting `bump.yml` manually on `main` also republishes the
  tagged version. Re-running all jobs uses the old commit, which is no
  longer the tip of `main`.
- After a release, `bump.yml`'s `sync-develop` job merges the release commit
  back into `develop` (VERSION, CHANGELOG, the renamed UPGRADING heading).
  When it fails (conflict, or notes added to `develop` after the release was
  cut), merge the tag into `develop` by hand before the next merge into
  `main`, keeping the newer notes under "## Unreleased"; otherwise `develop`
  reports the old version and the next release mislabels its notes.

## Commit convention (drives versioning)

Conventional Commits; `git-cliff` derives the next version from them (`cliff.toml` `[bump]`):

| Commit | Bump |
|---|---|
| `type!: …` or a `BREAKING CHANGE: <what users must know>` footer | major |
| `feat: …` | minor |
| `fix:`, `refactor:`, `perf:`, `revert:` | patch |
| nonbreaking `docs:`, `test:`, `ci:`, `chore:` | skipped |

Any **user-visible behavior change** (output, exit codes, flags, generated shell code, config semantics) is breaking even when it is a fix: mark it `fix(scope)!:` and write the footer — it becomes the release's "⚠ Upgrade notes". Keep the `!` when batching changes on `develop`. No AI attribution in commits/PRs (no `Co-Authored-By`, no "Generated with").

## Backward compatibility (from 7.0)

[docs/STABILITY.md](docs/STABILITY.md) is the contract. A change to a data
file format (`entries.json`, `plugins.json`, `secrets.json`) or to where wayu
keeps a file, directory or keychain item ships with an automatic one-time
migration in the same release: read the old form, write the new one (backup
first), verify it, print a one-time notice, and test it (old-form fixture).
Never require a manual step. Removing a command, flag or `wayu.toml` key
needs a deprecation warning for at least one minor release first.

Raise the data format version for any field, enum value or meaning that an
older wayu would reject, misread or discard. Refuse newer versions before
writing and use the shared upgrade diagnostic. Keep
`test_entries_format_is_pinned` and `test_plugins_json_format_is_pinned`
in `tests/unit/test_data_versions.odin` in sync with the migration.

## Architecture

### Command Flow

1. `src/main.odin` — entry point; `parse_args` (`src/cli_parser.odin`) resolves `Command/Action/Args` from `WAYU_COMMAND_SPECS` (`src/completions.odin`) and validates flags
2. Command handlers (`path.odin`, `alias.odin`, `constants.odin`, …) process the action
3. Entry commands (path/alias/const) edit `<data>/entries.json` (`entries.odin`: strict read, whole-file rewrite under the config lock, atomic write), then regenerate `core.<ext>` / `path_sync.<ext>` (`init_generator.odin`)
4. Each file is backed up before its first write in a run

### Entry Points

- Running `wayu` starts the native shell. `wayu -c <command>` evaluates a command string.
- Management commands use explicit arguments, BSD sysexits.h exit codes, and `--yes` for destructive operations.

### Key Source Files

| File | Purpose |
|------|---------|
| `src/main.odin` | Entry point, argument parsing, init command, CLI dispatch |
| `src/cli_parser.odin` | CLI argument parsing: global flags, command + action resolution |
| `src/shell.odin` | Shell detection, extension mapping, rc/startup file paths, shell and fish quoting/escaping helpers (Fish init generation is `build_core_content_fish` in `src/init_generator.odin`) |
| `src/entries.odin` | Entry store `<data>/entries.json`: strict parse, stable serialize, atomic save, upsert/delete under the lock |
| `src/path.odin` | PATH management (entries.json) |
| `src/alias.odin` | Alias management + alias sources |
| `src/constants.odin` | Environment constant management |
| `src/config_entry.odin` | Generic config entry system: read/write, specs, entry types, path keys |
| `src/config_specs.odin` | ConfigEntrySpec per type (PATH, ALIAS, CONSTANTS) |
| `src/toml.odin` | TOML config mapping, schema checks (moved `[paths]`/`[aliases]`/`[env]` are errors), `wayu toml` commands |
| `src/toml_parse.odin` | The one TOML parser (error recovery, file order, line spans) — every wayu.toml reader uses it |
| `src/preload.odin` | Shell script templates for init (zsh/bash/fish) |
| `src/init_generator.odin` | Generates core.<ext> (the one file init.<ext> loads) + path_sync.<ext> |
| `src/plugin.odin` | Plugin command dispatch + builtin plugin catalog |
| `src/plugin_json.odin` | Plugin JSON config read/write + migration |
| `src/plugin_ops.odin` | Git ops, dependency resolution, conflict detection |
| `src/plugin_storage.odin` | Plugin command handlers (add, remove, list, update, etc.) |
| `src/plugin_restore.odin` | `plugin restore`: rebase copied metadata to the local data dir and reconstruct missing checkouts at recorded revisions |
| `src/plugin_loader.odin` | Generates runtime plugin loader shell scripts |
| `src/backup.odin` | Timestamped backups (once per CLI run, pruned to 5 on every write), restore by index/file |
| `src/doctor.odin` | Health check orchestrator + individual checks |
| `src/shell_words.odin` | Exact POSIX/fish shell-word tokenizer (quotes, escapes, expandability) |
| `src/validation.odin` | Input validation + error handling |
| `src/hooks.odin` | hooks.conf loading + execution; live pre/post hook procs (ConfigEntrySpec, path, plugin add, export) |
| `src/function.odin` | `wayu function` (<data>/functions/ files, editor skeletons) |
| `src/script.odin` | `wayu script` (new/edit/list/remove/import/build): <data>/scripts sources, <data>/bin links/binaries, staleness, import classification, doctor check |
| `src/script_langs.odin` | `SCRIPT_LANGS`: the one language table (ext, interpreters, shebang names, skeleton, compile step) |
| `src/config_command.odin` | `wayu config edit/extend/scan [--fix]` |
| `src/optimize.odin` | `wayu optimize`: pure rc-line classifier + block-aware scan, store merge (entries.json `fpath`/`generators`), rc rewrite with backups, `--notify` / `auto_optimize`, prompt-hook rc watch, doctor check, `completions fpath` |
| `src/search.odin` | `wayu search` / `find` / `f` |
| `src/templates.odin` | `wayu template` presets + `init --template` |
| `src/turbo_export.odin` | `wayu export` (turbo copy of core, `--eval`, `--check` compares content; zsh, bash, fish) |
| `src/secrets.odin` | Secret heuristic + masking; file modes for files holding [env] values |
| `src/secrets_store.odin` | Encrypted constants: ChaCha20-Poly1305 store (`secrets.json`), session cache + core loader, `const add --secret`/`--run-only`/get/rm, `wayu secrets` (incl. `run`: setenv + execvp), doctor check; `env_store_mark_secret` seam to the env store |
| `src/keystore.odin` | Master key backends (`[secrets] backend`): keychain, secret-service, file; this machine's age identity (`wayu-<id>-identity` / `identity.key`) |
| `src/age.odin` | bech32 (BIP-173), age keys (`age1…`, `AGE-SECRET-KEY-1…`, `age1pq` reserved), the age X25519 stanza wrap/unwrap |
| `src/secrets_recipients.odin` | Multi-machine secrets (experimental): `secrets.json` v2 header (recipients, rotations, recovery), data-key pinning + rotation proofs, `secrets identity/recipient/adopt/recovery`, v2 doctor checks, backup-restore re-wrap |
| `src/env_snapshot.odin` | Snapshot of the running env (PATH, aliases, env) for the list views' `source` column |
| `src/atomic_io.odin` | Atomic file replacement + inter-process config lock |
| `src/subprocess.odin` | `run_command`: subprocess without a shell, with timeouts (plugin clones, shells) |
| `src/completions.odin` | `WAYU_COMMAND_SPECS` (commands/actions/flags/--json; drives parser, help, completions) + wayu's own completions |
| `src/table.odin` | CLI table component |
| `src/rune_width_table.odin` | Generated by `tests/tui/gen_rune_width.py` (Unicode widths) — do not edit |
| `src/hot_reload.odin` | `wayu reload`/`watch`: file watcher, debounced core regeneration |
| `src/profile.odin` | `wayu build profile`: startup timing + per-section/tool/plugin breakdown (zsh, bash 5+) |
| `src/tui_core.odin` | Shared terminal lifecycle and rendering for interactive commands |
| `src/tui_io.odin` | Terminal I/O for `warp edit`: raw mode, input, screen buffer, events, colors; `wayu_exit` |
| `src/native_shell.odin` | The native shell: `Native_Session`, `run_native_shell` (the default entry point), parsing into pipelines, expansion, builtins, redirection, pipeline execution, `native_eval` |
| `src/native_language.odin` | Shell language: `Native_Parser` (keywords, lists, `if` bodies) and the node runner (`native_run_list`, `native_run_node`) |
| `src/native_builtins.odin` | Utility builtins run in the shell: `echo`, `printf`, `true`, `false`, `pwd`, `test`/`[` (bash behavior; unsupported printf conversions and test operators run the external utility) |
| `src/native_bindings.odin` | Variable bindings: `native_value`, `native_assign`, `native_bind` / `native_restore` (saved bindings) |
| `src/native_arithmetic.odin` | Arithmetic expression evaluator (`native_arithmetic`) |
| `src/native_defer.odin` | Deferred commands (`native_register_defer`, `native_run_deferred`) |
| `src/native_diagnostics.odin` | Source locations, function definitions (`native_define`), `native_eval_at`, failure reports |
| `src/native_jobs.odin` | Job and process tracking: status, wait, resume, reap |
| `src/native_config.odin` | Session configuration: resource limits, login PATH, config stamp and reload when files change |
| `src/native_editor.odin` | Line editor: edit/undo/redo, display, key decoding (`native_edit_line`), word motion |
| `src/native_history.odin` | Command history file: load, retain, sync between sessions, foreign shell history import |
| `src/native_history_search.odin` | History search (including atuin records): candidates, matching, parsing of atuin durations and times |
| `src/native_completion.odin` | Tab completion: commands, arguments, directories |
| `src/native_suggest.odin` | Inline suggestions (config, history and atuin matches) |
| `src/native_highlight.odin` | Live syntax highlighting of the line being edited (style table, regions, bracket matching) |
| `src/native_prompt.odin` | Native prompt rendering: values (pwd, git branch, ...), module formats, caching |
| `src/native_jump.odin` | Directory jump (`z`) scoring and visit store: record, age, score, match |
| `src/native_directory_browser.odin` | `wayu warp`: `warp_jump`, `handle_warp`, the directory picker and `warp edit` editor |
| `src/help.odin` | Help screen layout: usage lines, panels, example blocks, width and frame colors |
| `src/prompt.odin` | Native zsh + fish prompt (opt-in: `[prompt] enabled = true`) + vi-mode; values escaped |
| `src/highlight.odin` | Built-in zsh syntax highlighting (opt-in: `[settings] highlight`): style table (`HIGHLIGHT_STYLES`), `highlight_styles` reading/validation, emits `src/highlight.zsh` (embedded with `#load`) into core.zsh |
| `src/fuzzy.odin` | Fuzzy matching, interactive terminal selection |
| `src/interfaces.odin` | Shared types (TomlConfig, etc.), exit codes, debug |
| `src/colors.odin` | ANSI color profiles + output helpers |
| `src/style.odin` | Terminal width utilities (`visual_width`, rune widths) and `BorderStyle` |

### Config File Format

Reference: `docs/config-reference.md`.
- `wayu.toml` (config dir, user-edited): `[shell]`, `[settings]`, `[tools]`, `[prompt]` / `[prompt.*]`, `[scripts]`, `[secrets]` (key backend). Read through `src/toml_parse.odin` (strict for validate/doctor/backup, lenient elsewhere); wayu only writes it when creating it. `[paths]`/`[aliases]`/`[env]` there are errors (validate, doctor) naming the `wayu path|alias|const add` command.
- `entries.json` (data dir, managed): `{"version":1,"paths":[{"key","dir"}],"aliases":[{"name","value"}],"env":[{"name","value"}]}` (env entries may carry `"secret": true` and `"run_only": true`, serialized only when true; the encrypted value is in `secrets.json`, see `src/secrets_store.odin`); optional `"fpath":[dir]` and `"generators":[{"shell","cmd","args"}]` (written only when non-empty; `src/optimize.odin`). `src/entries.odin`: strict read (malformed → EXIT_CONFIG naming the file; missing → empty store), writes atomic under the lock, 0600, pretty-printed, stable order (array order = PATH priority / export order).
- `functions/`, `scripts/`, `bin/` (data dir, managed by `wayu function` / `wayu script`): the directories are the source of truth.
- Generated shell code: `src/init_generator.odin` compiles wayu.toml + entries.json into `core.<ext>` (the one file `init.<ext>` sources) and `path_sync.<ext>`; never edit those by hand.

### Exit Codes

Always use the `EXIT_*` constants from `src/interfaces.odin`, and exit with `wayu_exit(code)`: **never call `os.exit` directly** (`tests/unit/test_exit_paths.odin` enforces it).

| Constant | Value | When to use |
|---|---|---|
| EXIT_SUCCESS | 0 | Success |
| EXIT_FAILURE | 1 | General error |
| EXIT_USAGE | 64 | Bad CLI arguments |
| EXIT_DATAERR | 65 | Input data error |
| EXIT_NOINPUT | 66 | File not found / unreadable |
| EXIT_UNAVAILABLE | 69 | Required tool missing (script interpreter/compiler) |
| EXIT_OSERR | 71 | Could not set up the terminal |
| EXIT_CANTCREAT | 73 | Cannot create output file |
| EXIT_IOERR | 74 | I/O error |
| EXIT_NOPERM | 77 | Permission denied |
| EXIT_CONFIG | 78 | Config error |
| EXIT_EXEC_NOT_RUNNABLE | 126 | `secrets run`: command not executable |
| EXIT_EXEC_NOT_FOUND | 127 | `secrets run`: command not found |

## Formatting

Format every Odin file you touch with odinfmt (from ols) using the repo's `odinfmt.json` (found automatically from the file's directory): `odinfmt -w src/foo.odin`. Skip `src/rune_width_table.odin` (generated). odinfmt moves a trailing `// comment` inside a multi-line `+` string concatenation one line down on every run: put such comments on their own line above the statement. Running odinfmt twice must change nothing.

## Code Patterns

```odin
// Always defer cleanup
config_file := toml_get_config_path() // <wayu.config>/wayu.toml
defer delete(config_file)

// Validate inputs before use — format only, do NOT check path existence on disk
result := validate_path(path)
if !result.valid {
    print_error(result.error_message)
    wayu_exit(EXIT_DATAERR)
}

// Backup before any write
backup_path, ok := create_backup(config_file)
defer if ok do delete(backup_path)

// Guard destructive operations with --yes
if !wayu.yes_flag {
    print_error("This operation requires confirmation.")
    wayu_exit(EXIT_USAGE)
}
```

Every exit goes through `wayu_exit(code)` (`src/tui_io.odin`), which restores the terminal first when a terminal picker owns it: on Linux the Odin runtime's `os.exit` is a raw `exit_group` that skips atexit handlers, so a bare `os.exit` reachable from a picker would leave the shell in raw mode on the alternate screen. Forked children use `posix._exit`.

Any code that switches the terminal out of its cooked modes registers with the restore registry in `src/terminal.odin`: call `terminal_raw_enter(fd, saved_modes, …)` right after the `tcsetattr` into raw mode succeeds and `terminal_raw_leave()` where it puts the saved modes back. `wayu_exit`, the atexit handler and the fatal-signal handlers restore the terminal through `terminal_raw_restore()` (async-signal-safe; nested raw modes keep the outermost saved state), so an exit while the picker, the TUI or the native line editor owns the terminal never leaves it raw. Read the window size with `terminal_size(fd)`.

## Testing Structure

```
tests/
├── unit/          # Odin unit tests, one file per module (test_cli_doc.odin checks docs/cli.md against WAYU_COMMAND_SPECS)
├── integration/   # End-to-end CLI behavior: Odin suites (*.odin; exit_codes.odin runs docs/cli.md's exit code table) and Ruby suites (test_*.rb; run_all.rb; fixtures/init-prev.zsh = previous release's init.zsh)
│                   # test_native_reference.rb compares Wayu with bash -e on fixtures/native_reference/corpus.txt. --update rewrites known_differences.txt for review.
├── fault/         # Allocation-failure tests run in CI
├── scenarios/     # Ruby scenario campaigns (campaign.json/.md, entry_model.rb, publication_phases.rb)
├── ecosystem/     # Tool ecosystem smoke test (fetch.py, smoke.rb, tools.json)
├── highlight_diff/ # Highlight corpus comparison (run.rb, corpus.txt, expected.txt)
├── tui/           # Unicode width table generator
├── release/       # Upgrade, candidate and clean-shell trials run in CI and locally
└── benchmark/     # startup.sh: shell startup timing (hyperfine); compare.sh: vs other zsh setups (zsh-bench); budget.sh: CI startup budget
```

**Startup budget** (`tests/benchmark/budget.sh`, CI workflow `startup-budget.yml`, ubuntu + macOS): fixed config in a temp HOME (PATH entries, aliases, constants, a file-backend secret, one `[tools]` entry, native prompt), median of interleaved `zsh -i -c exit` / `bash -i -c exit` runs with wayu vs an empty rc; fails when wayu adds more than max(30 ms, 2x the empty shell). Run it locally with `./build_it && tests/benchmark/budget.sh` before merging anything that touches generated shell code; the header has the calibration. Raise the budget only with numbers.

Set `WAYU_TEST_TIME_LIMIT` in seconds for a unit run, Odin integration run
or individual Ruby suite. `WAYU_TEST_COMMAND_TIMEOUT` limits a single
captured integration command to 120 seconds by default (1–86400).
Use `TestCommand` for Ruby captures and the shared integration helper for
Odin child processes.

Unit tests: `tests/unit/test_<module>.odin`. Scratch files/dirs go under `test_tmp(name)` (`tests/unit/test_tmp.odin`, per-process root) — never a fixed `/tmp/...` path: other worktrees run the suite concurrently. Process-lifetime caches in `src/` allocate from `runtime.heap_allocator()`, or the first test to fill them reports a leak. Integration tests spawn the compiled binary and check stdout/stderr/exit codes. `./build_it integration` runs the Odin suites first, then the Ruby suites; naming tests (`./build_it integration integration.NAME`) runs only those Odin tests and skips the Ruby suites.

## Shell-Specific Notes

- Shell files use `.zsh`, `.bash` or `.fish` extensions, chosen by `src/shell.odin` from `$SHELL` / `--shell`
- wayu's own completions (zsh/bash/fish) are generated from `WAYU_COMMAND_SPECS` in `src/completions.odin` — add new commands/actions there (a unit test checks every `Command` has a row); `arg_names`/`arg_name_actions` make an action's first argument complete existing entries via the hidden `wayu completions names <kind>`
- `src/preload.odin` has separate templates for each shell with shell-specific syntax
- The PATH apply in `core.<ext>` prepends the PATH entries' dirs in order without duplicates; open shells re-apply `path_sync.<ext>` from a prompt hook (`_wayu_paths_sync`) when the list changed

## CLI Interface Contract

- `--help` / `-h`: works globally and per-command
- `--version` / `-v`: prints `wayu vX.Y.Z`
- `--no-color`: disables ANSI colors (equivalent to `NO_COLOR=1`)
- `--yes` / `-y`: confirm destructive operations (required by: `path clean`, `path dedup`, `backup restore`, `backup rm`, `plugin remove`, `function remove`, `script remove`, `config scan --fix`, `doctor --fix`, `optimize`, `secrets recipient rm`, `secrets adopt`, `secrets recovery rm`); without it they exit 64
- `--`: ends flag parsing; in `alias add` / `const add` the rest of the line after the first value word is the value (see `docs/cli.md`). Unknown options exit 64
- `--json`: machine-readable output for `path|alias|const|plugin|backup|script list`, `secrets recipient list`, `search`, `doctor` (the `json` bit_set in `WAYU_COMMAND_SPECS`; elsewhere exit 64). Schemas are documented in `docs/cli.md` "JSON output" and pinned by `integration.cli_output` in `tests/integration/cli_output.odin` — update both when a shape changes
- `docs/cli.md` is the CLI contract: when you add/rename a command, action or flag in `WAYU_COMMAND_SPECS`, or change an exit code, update it (`tests/unit/test_cli_doc.odin` and `tests/integration/exit_codes.odin` fail otherwise)
- `wayu doctor` exits `EXIT_CONFIG` (78) when any check reports an error, so it can gate CI
- `--dry-run`: show what would happen without writing

## Known Stubs / In-Progress Areas

None currently. List acknowledged incomplete features here (do not add workarounds; implement them properly).
