# Code Style

> Conventions and patterns observed in the wayu codebase. Follow these when contributing.

## Naming Conventions

| Category | Convention | Example |
|----------|-----------|---------|
| Functions | `snake_case` | `create_backup`, `handle_path_command` |
| Structs | `PascalCase` in older modules; `Ada_Case` in newer ones (`Native_Session`, `Shell_Publication`). Match the file you are editing | `ConfigEntry`, `BackupInfo`, `Native_Session` |
| Enum types | `PascalCase` (optional suffix) | `ShellType`, `ConfigEntryType`, `Alignment`, `BorderStyle` |
| Enum values (domain) | `SCREAMING_SNAKE` | `PATH`, `ALIAS`, `CONSTANTS` |
| Enum values (UI) | `PascalCase` | `Left`, `Center`, `Normal`, `Rounded` |
| Constants (`::`) | `SCREAMING_SNAKE_CASE` | `EXIT_SUCCESS`, `VERSION` |
| Global mutables | App state lives in the `wayu: AppContext` global (`src/main.odin`); other globals follow the file they are in | `wayu.dry_run`, `wayu.config`, `wayu.data` |
| File-private globals | `@(private = "file")` | `WAYU_INIT_CHECK` |
| Local variables | `snake_case` | `backup_dir`, `shell_env`, `read_ok` |
| Struct fields | `snake_case` | `original_file`, `error_message` |
| Files | `snake_case.odin` | `config_entry.odin`, `init_generator.odin` |
| Packages | `lowercase` / `snake_case` | `wayu`, `test_wayu` |
| Test functions | `test_<what>_<scenario>` | `test_create_backup_existing_file` |

### Function naming patterns

- `verb_noun`: `create_backup`, `detect_shell`, `parse_args`
- Module-scoped: `module_verb_noun`: `table_add_row`, `table_render`
- Handlers: `handle_<command>_command`: `handle_path_command`

## File Organization

- **One module concept per file** — `path.odin` for PATH, `backup.odin` for backups
- **Test files**: `test_<module>.odin` in `tests/unit/`

### Logical groupings in `src/`

```
Entry/CLI:         main, cli_parser, interfaces, completions, help
Commands:          path, alias, constants, secrets*, backup, plugin*, doctor, function, script*, search, templates, optimize, hooks, hot_reload, profile, turbo_export, toml*, config_command
Config infra:      config_entry, config_specs, entries, atomic_io, init_generator, preload, validation, shell, shell_words
Terminal UI:       colors, style (unicode width helpers), table, tui_core, tui_io, fuzzy
Native shell:      native_*, prompt, highlight (see AGENTS.md "Key Source Files")
```

## Import Style

```odin
package wayu

import "core:fmt"
import "core:os"
import "core:strings"
import "core:slice"
import "core:log"
import "core:mem"
```

- Omit the alias when it repeats the last import path component. Use
  `import "core:fmt"` and keep aliases only when the local name differs.
- Let `odinfmt` sort imports according to `odinfmt.json`.
- Leave a blank line after a completed brace-delimited construct before
  the next statement or declaration. The exception is an `if` followed
  immediately by a `defer` freeing memory.
- Follow every complete `defer` with a blank line, including before another
  `defer` or a closing brace.

## Memory Management Patterns

### Pattern 1: `defer delete()` for every allocation

```odin
config_file := toml_get_config_path() // <wayu.config>/wayu.toml
defer delete(config_file)

content, read_ok := safe_read_file(config_file)
if !read_ok { wayu_exit(EXIT_IOERR) }
defer delete(content)
```

**Rule**: Every `fmt.aprintf()` and `safe_read_file()` result gets `defer delete()`.

### Pattern 2: Conditional defer

```odin
if spec.type == .PATH {
    entry_to_save.name = expand_env_vars(entry.name)
    expanded_name = true
}
defer if expanded_name { delete(entry_to_save.name) }
```

Use when allocation is conditional to avoid double-free.

### Pattern 3: String builder — build + clone + destroy

```odin
builder := strings.builder_make()
defer strings.builder_destroy(&builder)

fmt.sbprintf(&builder, "text: %s", value)
return strings.clone(strings.to_string(builder))  // clone is critical!
```

The `strings.clone()` is mandatory because `builder_destroy` frees the internal buffer.

### Pattern 4: Temp allocator for transient data

```odin
lines := strings.split(content_str, "\n", context.temp_allocator)
// No need to defer delete - temp allocator manages this
```

Pass `context.temp_allocator` when data only lives within the current function.

### Pattern 5: Dynamic arrays of structs need nested cleanup

```odin
entries := make([dynamic]ConfigEntry)
defer {
    for &entry in entries {
        cleanup_entry(&entry)
    }
    delete(entries)
}
```

### Pattern 6: Clone for ownership transfer

```odin
// Clone when storing data that outlives its source
missing_entry := ConfigEntry{
    name = strings.clone(entry.name),
    value = strings.clone(entry.value),
}

// Clone when selection result needs to survive after items array freed
selected_copy := strings.clone(selected)
defer delete(selected_copy)
```

### Pattern 7: `fmt.tprintf()` for throwaway strings

```odin
// Temp-allocated, no cleanup needed
print_info(fmt.tprintf("Selected: %s", name))
```

Use `fmt.tprintf()` instead of `fmt.aprintf()` when the string doesn't need to outlive the current expression.

## Error Handling

### Return pattern: `(value, ok: bool)`

```odin
create_backup :: proc(file_path: string) -> (backup_path: string, ok: bool) {
    // ...
    return "", false  // error
    return path, true // success
}
```

No Result/Error types — just `ok` bools. The only struct-based error is `ValidationResult`.

### Three tiers of error printing

```odin
// Tier 1: Simple colored error (stderr) — for user-facing command errors
print_error("Missing required arguments for '%s %s'", spec.cli_name, action)

// Tier 2: Same output as tier 1 (stderr), the older name — kept for existing callers
print_error_simple("ERROR: %s", shell_msg)

// Tier 3: Rich error with suggestions (stderr) — for file/config errors
print_error_with_context(.FILE_NOT_FOUND, file_path)
// → "File not found: entries.json"
// → "Suggestion: Run wayu init to create configuration files"
```

### Exit code pattern

```odin
print_error("Bad input: %s", name)
wayu_exit(EXIT_DATAERR)  // 65
```

Always: `print_error*()` then `wayu_exit(EXIT_*)` as two separate calls.
`wayu_exit` restores the terminal before the process ends; a bare `os.exit`
is rejected by `tests/unit/test_exit_paths.odin`. A forked child is the one
exception: it leaves with `posix._exit(code)`, so it never runs the parent's
terminal cleanup.

| Code | Constant | When |
|------|----------|------|
| 0 | `EXIT_SUCCESS` | Success |
| 1 | `EXIT_GENERAL` | General error |
| 64 | `EXIT_USAGE` | Bad CLI arguments |
| 65 | `EXIT_DATAERR` | Invalid input data |
| 66 | `EXIT_NOINPUT` | File not found |
| 69 | `EXIT_UNAVAILABLE` | Required interpreter or compiler missing |
| 71 | `EXIT_OSERR` | Could not set up the terminal |
| 73 | `EXIT_CANTCREAT` | Can't create file |
| 74 | `EXIT_IOERR` | Read/write failure |
| 77 | `EXIT_NOPERM` | Reserved for permission failures |
| 78 | `EXIT_CONFIG` | Invalid configuration or missing setup |
| 126 | `EXIT_EXEC_NOT_RUNNABLE` | Command cannot be executed |
| 127 | `EXIT_EXEC_NOT_FOUND` | Command cannot be found |

Exit through `wayu_exit` so the terminal is restored.

### Safe file I/O wrappers

```odin
// These handle error printing internally — callers just check ok
content, read_ok := safe_read_file(config_file)
if !read_ok { wayu_exit(EXIT_IOERR) }

write_ok := safe_write_file(config_file, transmute([]byte)new_content)
if !write_ok { wayu_exit(EXIT_IOERR) }
```

### CLI usage errors

```odin
print_error("Missing required arguments for 'path add'")
fmt.printfln("Usage: wayu path add <path>")
fmt.printfln("Example:")
fmt.printfln("  wayu path add /usr/local/bin")
```

Structure: **ERROR → Usage → Example**

### CLI error handling

- **CLI**: Fails immediately. `create_backup_cli()` → error + abort
- **Destructive CLI ops**: Require `--yes` flag. Without it, show what would happen + exact flag to add.

## Code Patterns

### Strategy pattern for config types

```odin
ConfigEntrySpec :: struct {
    type:          ConfigEntryType,
    cli_name:      string,
    fields_count:  int,
    store_add:     proc(entry: ConfigEntry) -> (ok: bool, err: string),
    store_remove:  proc(name: string) -> (ok: bool, err: string),
    store_list:    proc(),
    store_get:     proc(name: string),
    // Field labels, hooks and help options omitted.
}

// Alias and constant commands use this dispatcher. PATH has its own handler.
handle_entry_command :: proc(spec: ^ConfigEntrySpec, action: Action, args: []string) { ... }
```

### Config file read-modify-write

```odin
extra_file := fmt.aprintf("%s/extra.%s", wayu.config, wayu.shell_ext)
defer delete(extra_file)

content, read_ok := safe_read_file(extra_file)
if !read_ok { wayu_exit(EXIT_IOERR) }
defer delete(content)

lines := strings.split(string(content), "\n", context.temp_allocator)

// ... modify lines ...

// Back up first: no backup, no write.
if !create_backup_cli(extra_file) { wayu_exit(EXIT_IOERR) }

final_content := strings.join(lines, "\n")
defer delete(final_content)

write_ok := safe_write_file(extra_file, transmute([]byte)final_content)
if !write_ok { wayu_exit(EXIT_IOERR) }
```

### Adaptive colors

```odin
// Always use adaptive getters, never raw ANSI constants
color := get_primary()   // Returns TrueColor, ANSI256, or ANSI based on terminal
print_success("Done!")   // Uses get_success() internally
```


### Table rendering

```odin
table := new_table([]string{"Name", "Value"})
defer table_destroy(&table)

table_add_row(&table, []string{"key", "value"})

output := table_render(table, get_cli_terminal_width())
defer delete(output)
fmt.print(output)
```

### Dry-run guard

```odin
if wayu.dry_run {
    print_header("DRY RUN - No changes will be made")
    fmt.printfln("Would add to entries.json:")
    fmt.printfln("  %s", line)
    fmt.printfln("To apply changes, remove --dry-run flag")
    return
}
```

## Testing Patterns

### Unit test structure

```odin
@(test)
test_create_backup_existing_file :: proc(t: ^testing.T) {
    // Setup
    fake_file := test_tmp("backup-source")
    defer os.remove(fake_file)

    _ = os.write_entire_file(fake_file, transmute([]byte)string("test content"))

    // Act
    backup_path, ok := wayu.create_backup(fake_file)
    defer if len(backup_path) > 0 do delete(backup_path)

    // Assert
    testing.expect(t, ok, "Should succeed for existing file")
    testing.expect(t, len(backup_path) > 0, "Should return backup path")
}
```

- `@(test)` annotation on every test proc
- `testing.expect(t, condition, message)` for assertions
- `testing.expect_value(t, got, expected)` for value comparisons
- Test data in per-process directories via `test_tmp(name)` (tests run concurrently across worktrees)
- Cleanup with `defer os.remove()` or `defer delete()`

### Integration tests (Odin)

Use the shared CLI fixture for a fresh HOME and the binary under test. Pass arguments separately so spaces and shell metacharacters reach the CLI intact.

```odin
@(test)
path_help :: proc(t: ^testing.T) {
    cli := new_cli(t)
    defer os.remove_all(cli.home)
    output := checked_cli(t, cli, "path", "help")
    testing.expect(t, strings.contains(output, "EXAMPLES"))
}
```

## Do's and Don'ts

### Do

- Use `defer delete()` for every `fmt.aprintf()` result
- Use `safe_read_file()` / `safe_write_file()` instead of raw `os.read_entire_file`
- Create backups before any file modification
- Use `context.temp_allocator` for transient `strings.split()` calls
- Use adaptive color getters (`get_primary()`, `get_success()`) not raw ANSI codes
- Use `strings.clone()` when storing data that outlives its source
- Follow the `print_error() + wayu_exit(EXIT_*)` pattern
- Test the affected shells, including Fish when changing shared startup code
- Add `@(test)` annotation to all test procs

### Don't

- Don't use `fmt.aprintf()` without a corresponding `delete()` or `defer delete()`
- Keep management commands scriptable. `wayu init` asks at a terminal and prints loader lines for redirected input. `--yes` confirms destructive changes only.
- Don't use raw ANSI escape codes — use the style/color system (known debt: `table.odin` has inline ANSI codes)
- Don't forget `strings.clone()` on builder output: `strings.clone(strings.to_string(builder))`
- Don't skip the `--yes` flag check for destructive CLI operations
- Don't use `fmt.tprintf()` for strings that need to outlive the current scope
