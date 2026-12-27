// backup.odin - Automatic backup system for config files

package wayu

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

// Backup metadata
BackupInfo :: struct {
	original_file: string,
	backup_file:   string,
	timestamp:     time.Time,
	size:          i64,
	seq:           int, // collision suffix (-N) for same-microsecond backups
	pre_restore:   bool, // taken by `backup restore` of the state it replaced
}

// Backups kept per file after every write.
BACKUP_KEEP_COUNT :: 5

// Filename suffix of the snapshot `backup restore` takes before restoring.
// A default restore skips these, so repeated restores don't ping-pong.
BACKUP_PRE_RESTORE_TAG :: ".pre-restore"

// Files already backed up by create_backup_cli in this process.
// A command that writes the same file many times (template apply,
// doctor --fix) keeps ONE backup: the state before the command ran.
// Allocated on the raw heap: lives for the whole process.
@(private = "file")
_backed_up_this_run: [dynamic]string

// Create backup of file with timestamp in backup/ directory
create_backup :: proc(file_path: string, tag := "") -> (backup_path: string, ok: bool) {
	// Ensure global config paths are initialized (idempotent — safe to call multiple times)
	init_shell_globals()
	debug("Creating backup for: %s", file_path)

	// Don't create backup of backup files. Only the file name counts: a
	// directory like ~/my.backup.d must not disable backups.
	if strings.contains(get_base_name(file_path), ".backup.") {
		debug("File is already a backup, skipping: %s", file_path)
		return "", true
	}

	if !os.exists(file_path) {
		// File doesn't exist yet — no backup needed, not an error.
		// Return false so callers can distinguish "no backup made" from "backup succeeded".
		debug("File doesn't exist, no backup needed")
		return "", false
	}

	// Read original file
	content, read_ok := safe_read_file(file_path, backup_size_limit(file_path))
	if !read_ok {
		debug("Failed to read original file for backup")
		return "", false
	}
	defer delete(content)

	// Create backup directory if it doesn't exist
	backup_dir := fmt.aprintf("%s/backup", wayu.data)
	defer delete(backup_dir)

	// Backups hold full wayu.toml copies, [env] secrets included: the
	// directory is 0700 and every backup 0600 (OKAMI-206). An existing dir
	// is tightened to 0700; a symlink or another user's dir is refused.
	if dok, derr := private_dir_ensure(backup_dir); !dok {
		debug("Backup directory refused: %s", derr)
		return "", false
	}

	base_name := backup_key(file_path)
	defer delete(base_name)

	// Generate backup filename with human-readable date format plus
	// microseconds. Second resolution alone let two backups taken within the
	// same second (doctor --fix write once per entry) overwrite
	// each other, losing the pristine pre-operation copy. The file is also
	// created exclusively (O_EXCL) with a `-N` suffix on collision, so an
	// existing backup is never clobbered.
	//
	// Format: <key>.backup.YYYY-MM-DD_HH-MM-SS.UUUUUU[-N] (UTC; see backup_key)
	stamp := backup_next_stamp(file_path)
	year, month, day := time.date(stamp)
	hour, min, sec, nanos := time.precise_clock_from_time(stamp)

	stem := fmt.aprintf(
		"%s/%s.backup.%04d-%02d-%02d_%02d-%02d-%02d.%06d",
		backup_dir,
		base_name,
		year,
		int(month),
		day,
		hour,
		min,
		sec,
		nanos / 1000,
	)
	defer delete(stem)

	MAX_BACKUP_SEQ :: 1000
	for seq in 0 ..< MAX_BACKUP_SEQ {
		candidate :=
			seq == 0 ? fmt.aprintf("%s%s", stem, tag) : fmt.aprintf("%s-%d%s", stem, seq, tag)

		f, open_err := os.open(candidate, {.Write, .Create, .Excl}, SECRET_FILE_PERMS)
		if open_err != nil {
			delete(candidate)
			if open_err == os.General_Error.Exist {
				continue
			}
			debug("Failed to create backup file: %v", open_err)
			return "", false
		}

		debug("Creating backup file: %s", candidate)
		n, write_err := os.write(f, content)
		close_err := os.close(f)
		if write_err != nil || close_err != nil || n != len(content) {
			os.remove(candidate)
			delete(candidate)
			debug("Failed to write backup file")
			return "", false
		}

		// entries.json and secrets.json are one state: keep secrets.json's
		// copy with every entries.json backup (OKAMI-303).
		if file_path == entries_file_path() && !backup_write_secrets_companion(candidate) {
			os.remove(candidate)
			delete(candidate)
			debug("Failed to copy secrets.json with the entries.json backup")
			return "", false
		}

		debug("Backup created successfully")
		return candidate, true
	}

	debug("Could not find a free backup filename for %s", base_name)
	return "", false
}

// The time a new backup of `file_path` is stamped with: now, or one
// microsecond after the newest existing backup when now is not later than it
// (the clock was set back, or the backups come from a machine whose clock is
// ahead). The backup just taken is thus always the newest of its series.
@(private = "file")
backup_next_stamp :: proc(file_path: string) -> time.Time {
	backups := list_backups_for_file(file_path)
	defer free_backup_infos(backups)

	// Compared at the resolution of the stamp in the file name.
	now := time.now()
	now._nsec -= now._nsec % i64(time.Microsecond)
	if len(backups) > 0 && time.diff(backups[0].timestamp, now) <= 0 {
		return time.time_add(backups[0].timestamp, time.Microsecond)
	}

	return now
}

// True when the newest backup of `file_path` already holds the file's
// current state, so another backup would add no restore point. False when
// anything cannot be read: a backup is then made.
//
// Only the newest backup counts, pre-restore snapshots included: skipping a
// state an older backup holds would break "the newest backup is the state
// before the last change".
backup_newest_holds_current :: proc(file_path: string) -> bool {
	backups := list_backups_for_file(file_path)
	defer free_backup_infos(backups)

	if len(backups) == 0 {
		return false
	}

	newest := backups[0].backup_file

	current, cerr := read_entire_file_capped(
		file_path,
		context.temp_allocator,
		backup_size_limit(file_path),
	)
	if cerr != nil {
		return false
	}

	saved, serr := read_entire_file_capped(
		newest,
		context.temp_allocator,
		backup_size_limit(file_path),
	)
	if serr != nil {
		return false
	}

	if get_base_name(file_path) == PLUGINS_JSON_NAME {
		if !plugins_json_same_state(string(current), string(saved)) {
			return false
		}
	} else if string(current) != string(saved) {
		return false
	}

	// entries.json and secrets.json are one state.
	if file_path == entries_file_path() {
		return backup_secrets_companion_state(newest) == .Same
	}

	return true
}

@(private = "file")
PLUGINS_JSON_NAME :: "plugins.json"

// Keys plugins.json gets new values for on every plugin command: they alone
// are not a new state. A new field of that kind must be added here, or
// `plugin check` pushes restore points out again.
@(private = "file", rodata)
PLUGINS_JSON_BOOKKEEPING := [?]string{`"last_updated":`, `"last_checked":`, `"remote_commit":`}

// Do two plugins.json texts differ in bookkeeping lines at most?
@(private = "file")
plugins_json_same_state :: proc(a, b: string) -> bool {
	next_line :: proc(rest: ^string) -> (line: string, ok: bool) {
		for l in strings.split_lines_iterator(rest) {
			if !plugins_json_bookkeeping_line(l) {
				return l, true
			}
		}

		return "", false
	}

	rest_a, rest_b := a, b
	for {
		line_a, ok_a := next_line(&rest_a)
		line_b, ok_b := next_line(&rest_b)
		if ok_a != ok_b || line_a != line_b {
			return false
		}

		if !ok_a {
			return true
		}
	}
}

// Is `line` one bookkeeping key and its string value, nothing else? A line
// with more on it (a hand-edited file) is compared like any other.
@(private = "file")
plugins_json_bookkeeping_line :: proc(line: string) -> bool {
	text := strings.trim_left(line, " ")
	for key in PLUGINS_JSON_BOOKKEEPING {
		if !strings.has_prefix(text, key) {
			continue
		}

		value := strings.trim_space(text[len(key):])
		value = strings.trim_suffix(value, ",")
		return(
			len(value) >= 2 &&
			value[0] == '"' &&
			strings.index_byte(value[1:], '"') == len(value) - 2 \
		)
	}

	return false
}

// ---------------------------------------------------------------------------
// secrets.json copies kept with entries.json backups
// ---------------------------------------------------------------------------
//
// A secret constant lives in two files: its marker in entries.json and its
// ciphertext in secrets.json. Every entries.json backup therefore has a
// companion <data>/backup/secrets/<backup file name>: a copy of secrets.json
// as it was (ciphertext only), or an empty file when there was none.
// `backup restore` of entries.json restores both; removing a backup removes
// both. A backup without a companion (older than this, or taken before a
// `secrets rekey`, which drops them: their ciphertext no longer decrypts)
// restores entries.json only.

// <data>/backup/secrets (temp-allocated).
backup_secrets_dir :: proc() -> string {
	return fmt.tprintf("%s/backup/secrets", wayu.data)
}

// The companion of an entries.json backup (temp-allocated).
backup_secrets_companion :: proc(backup_path: string) -> string {
	return fmt.tprintf("%s/%s", backup_secrets_dir(), get_base_name(backup_path))
}

@(private = "file")
backup_write_secrets_companion :: proc(backup_path: string) -> bool {
	dir := backup_secrets_dir()
	if dok, _ := private_dir_ensure(dir); !dok {
		return false
	}
	content: []byte
	src := fmt.tprintf("%s/%s", wayu.data, SECRETS_STORE_FILE)
	if os.exists(src) {
		data, err := read_entire_file_capped(src, context.temp_allocator)
		if err != nil {
			return false
		}
		content = data
	}
	dst := backup_secrets_companion(backup_path)
	f, err := os.open(dst, {.Write, .Create, .Trunc}, SECRET_FILE_PERMS)
	if err != nil {
		return false
	}
	n, werr := os.write(f, content)
	cerr := os.close(f)
	if werr != nil || cerr != nil || n != len(content) {
		os.remove(dst)
		return false
	}
	return true
}

@(private = "file")
Companion_State :: enum {
	Missing, // no copy (or not a regular file)
	Same, // holds the current secrets.json (empty: there is none)
	Different, // holds another one, or one of the two cannot be read
}

// How the secrets.json copy of an entries.json backup compares with the
// current secrets.json.
@(private = "file")
backup_secrets_companion_state :: proc(backup_path: string) -> Companion_State {
	companion := backup_secrets_companion(backup_path)
	if !is_regular_file_nofollow(companion) {
		return .Missing
	}

	saved, serr := read_entire_file_capped(companion, context.temp_allocator)
	if serr != nil {
		return .Different
	}

	current: []byte
	src := fmt.tprintf("%s/%s", wayu.data, SECRETS_STORE_FILE)
	if os.exists(src) {
		data, err := read_entire_file_capped(src, context.temp_allocator)
		if err != nil {
			return .Different
		}

		current = data
	}

	return .Same if string(saved) == string(current) else .Different
}

// Delete a backup file and, for an entries.json backup, its secrets.json copy.
backup_remove :: proc(backup_path: string) -> os.Error {
	companion := backup_secrets_companion(backup_path)
	if os.exists(companion) || is_symlink_nofollow(companion) {
		os.remove(companion) // unlinks a symlink itself, never its target
	}
	return os.remove(backup_path)
}

// Drop every secrets.json copy (`secrets rekey`: their ciphertext is under
// the old key). The entries.json backups stay.
backup_drop_secrets_companions :: proc() {
	dir := backup_secrets_dir()
	// remove_all opens a symlinked top-level dir and empties its target:
	// a symlink is only unlinked.
	if is_symlink_nofollow(dir) {
		os.remove(dir)
		return
	}
	os.remove_all(dir)
}

// Name a file's backups are stored under: "<key>.backup.<stamp>". Files wayu
// owns are keyed by their path relative to wayu.config / wayu.data: a file
// directly in the dir (wayu.toml, init.zsh, plugins.json, extra.zsh ...)
// keeps its base name; a nested one is '@' + the relative path with '/' as
// '%' (<data>/functions/init.zsh -> "@functions%init.zsh"), so it never
// shares a history with a top-level file of the same name (OKAMI-305).
// Any other file (the user's rc file)
// is keyed by its path with '/' as '%': relative to $HOME (~/.zshrc ->
// ".zshrc", $ZDOTDIR=~/.config/zsh -> ".config%zsh%.zshrc"), or absolute
// with a leading '%'. So two rc files with the same name keep separate
// histories.
backup_key :: proc(file_path: string, allocator := context.allocator) -> string {
	under :: proc(path, root: string) -> bool {
		return(
			len(root) > 0 &&
			len(path) > len(root) &&
			strings.has_prefix(path, root) &&
			path[len(root)] == '/' \
		)
	}
	// The longer root wins when one wayu dir is inside the other.
	root := ""
	for r in ([]string{wayu.config, wayu.data}) {
		if under(file_path, r) && len(r) > len(root) {
			root = r
		}
	}
	if len(root) > 0 {
		own := file_path[len(root) + 1:]
		if !strings.contains(own, "/") {
			return strings.clone(own, allocator)
		}
		nested, _ := strings.replace_all(own, "/", "%", context.temp_allocator)
		return strings.concatenate({"@", nested}, allocator)
	}
	rel := file_path
	home := os.get_env("HOME", context.temp_allocator)
	if under(file_path, home) {
		rel = file_path[len(home) + 1:]
	}
	key, allocated := strings.replace_all(rel, "/", "%", allocator)
	if !allocated {
		key = strings.clone(rel, allocator)
	}
	return key
}

// The file a backup key stands for, for display: "~/.config/zsh/.zshrc",
// "/etc/x", "functions/init.zsh" (a nested wayu file, relative to its dir),
// or the bare name for wayu's own top-level files and top-level ~ files.
backup_key_display :: proc(key: string, allocator := context.allocator) -> string {
	if !strings.contains(key, "%") {
		return strings.clone(key, allocator)
	}
	decoded, _ := strings.replace_all(key, "%", "/", context.temp_allocator)
	if strings.has_prefix(decoded, "@") {
		return strings.clone(decoded[1:], allocator)
	}
	if strings.has_prefix(decoded, "/") {
		return strings.clone(decoded, allocator)
	}
	return strings.concatenate({"~/", decoded}, allocator)
}

// Every backup group in the backup dir (the <key> of "<key>.backup.*"),
// wayu.toml first, entries.json second, then by name. Free with
// delete_backup_keys.
list_backup_keys :: proc(allocator := context.allocator) -> []string {
	dir := fmt.tprintf("%s/backup", wayu.data)
	dir_handle, err := os.open(dir)
	if err != nil {
		return {}
	}
	defer os.close(dir_handle)
	infos, read_err := os.read_dir(dir_handle, -1, context.allocator)
	if read_err != nil {
		return {}
	}
	defer os.file_info_slice_delete(infos, context.allocator)

	keys := make([dynamic]string, allocator)
	for info in infos {
		if info.type != .Regular {
			continue
		}
		i := strings.index(info.name, ".backup.")
		if i <= 0 {
			continue
		}
		key := info.name[:i]
		if slice.contains(keys[:], key) {
			continue
		}
		append(&keys, strings.clone(key, allocator))
	}
	slice.sort_by(keys[:], proc(a, b: string) -> bool {
		rank :: proc(k: string) -> int {
			switch k {
			case WAYU_TOML:
				return 0
			case ENTRIES_FILE:
				return 1
			}
			return 2
		}
		if rank(a) != rank(b) {
			return rank(a) < rank(b)
		}
		return a < b
	})
	return keys[:]
}

delete_backup_keys :: proc(keys: []string, allocator := context.allocator) {
	for k in keys {delete(k, allocator)}
	delete(keys, allocator)
}

// CLI version - fails immediately without prompt
// Used by all CLI commands to ensure non-interactive behavior.
// Returns true when the backup was created, the newest backup already holds the
// file's current state, or the file didn't exist yet (no-op).
// Returns false only when the file existed but the backup failed.
//
// Retention: after a new backup, only the newest BACKUP_KEEP_COUNT are kept.
// A file is backed up once per process (see
// _backed_up_this_run), so bulk commands can't flood the backup dir or
// prune away their own pre-command snapshot.
create_backup_cli :: proc(file_path: string, report_failure := true) -> bool {
	for f in _backed_up_this_run {
		if f == file_path {
			return true
		}
	}

	// A command that changes nothing must not push older restore points out.
	if backup_newest_holds_current(file_path) {
		debug("Newest backup already holds the current state of: %s", file_path)
		backup_mark_done_this_run(file_path)
		return true
	}

	file_existed := os.exists(file_path)

	backup_path, ok := create_backup(file_path)
	defer if ok do delete(backup_path)

	if !ok && file_existed {
		// File was present but backup failed — abort to prevent data loss.
		if report_failure {
			print_error("Failed to create backup for %s", file_path)
			fmt.println(" Aborting operation to prevent data loss.")
		}

		return false
	}

	if ok {
		backup_mark_done_this_run(file_path)
		prune_backups(file_path, BACKUP_KEEP_COUNT, backup_path)
	}
	return true
}

@(private = "file")
backup_mark_done_this_run :: proc(file_path: string) {
	if _backed_up_this_run.allocator.procedure == nil {
		_backed_up_this_run.allocator = runtime.heap_allocator()
	}

	append(&_backed_up_this_run, strings.clone(file_path, runtime.heap_allocator()))
}

// Forget which files were backed up in this process (tests that simulate
// several separate CLI invocations in one process).
@(require) // used only by the unit tests
backup_run_reset :: proc() {
	for f in _backed_up_this_run {delete(f, runtime.heap_allocator())}
	clear(&_backed_up_this_run)
}

// Remove all but the newest `keep` backups of `file_path`, silently and
// regardless of --dry-run (callers only reach here after a real backup).
// `protect` (a backup path) is never removed and counts toward `keep`.
@(private = "file")
prune_backups :: proc(file_path: string, keep: int, protect := "") {
	backups := list_backups_for_file(file_path)
	defer free_backup_infos(backups)
	kept := 0
	for b in backups {
		if b.backup_file == protect {
			kept += 1
		}
	}
	for b in backups {
		if b.backup_file == protect {
			continue
		}
		if kept < keep {
			kept += 1
			continue
		}
		debug("Pruning old backup: %s", b.backup_file)
		_ = backup_remove(b.backup_file)
	}
}

free_backup_infos :: proc(backups: []BackupInfo) {
	for b in backups {
		delete(b.original_file)
		delete(b.backup_file)
	}
	delete(backups)
}

// Pick the backup a restore uses. `selector` is "" (newest backup that is
// not a pre-restore snapshot, so repeated restores don't ping-pong), a
// 1-based index as printed by `wayu backup list`, or a backup file name /
// path from that list. Prints the reason and returns -1 when nothing fits.
select_backup :: proc(backups: []BackupInfo, selector: string) -> int {
	if len(selector) == 0 {
		for b, i in backups {
			if !b.pre_restore {
				return i
			}
		}
		if len(backups) > 0 {
			return 0
		}
		return -1
	}
	all_digits := true
	for c in selector {
		if c < '0' || c > '9' {
			all_digits = false; break
		}
	}
	// Decimal digits only: parse_int also takes "0x1", "+1", "1_0".
	if n, ok := strconv.parse_int(selector, 10); all_digits && ok {
		if n >= 1 && n <= len(backups) {
			return n - 1
		}
		print_error_simple(
			"No backup #%s (there are %d; see 'wayu backup list')",
			selector,
			len(backups),
		)
		return -1
	}
	for b, i in backups {
		if b.backup_file == selector || get_base_name(b.backup_file) == selector {
			return i
		}
	}
	print_error_simple("Not a backup of this file: %s (see 'wayu backup list')", selector)
	return -1
}

// Restore `file_path` from a backup (see select_backup for `selector`).
//
// Safety contract:
//   * the backup content is validated before anything is written (wayu.toml:
//     toml_content_is_sane, entries.json: entries_parse), so a corrupt
//     backup can't replace a working config;
//   * a file that already equals the chosen backup is left alone: nothing is
//     written, backed up or pruned;
//   * the CURRENT file is backed up first (tagged pre-restore) unless the
//     newest backup already holds it, so a restore is itself undoable
//     (`wayu backup restore <type> 1`);
//   * after restoring wayu.toml or entries.json the generated shell init is
//     regenerated so the shell actually sees the restored state.
// The --yes confirmation gate lives in the CLI handler (restore_config_backup).
restore_from_backup :: proc(file_path: string, selector := "") -> bool {
	debug("Attempting to restore from backup: %s", file_path)

	backups := list_backups_for_file(file_path)
	defer free_backup_infos(backups)

	if len(backups) == 0 {
		if wayu.dry_run {
			print_header("DRY RUN - No changes will be made")
			value_panel(
				"Would restore from backup",
				{
					{"File", "", term_safe(file_path)},
					{"Backup", "", "(none found — restore would fail)"},
				},
			)
			return true
		}
		print_error_simple("No backups found for: %s", file_path)
		return false
	}

	// Choose BEFORE backing up the current file (which becomes the newest).
	idx := select_backup(backups, selector)
	if idx < 0 {
		return false
	}
	chosen := backups[idx]

	if backup_matches_file(file_path, chosen.backup_file) {
		print_info(
			"%s already matches backup %s; nothing to restore",
			file_path,
			chosen.backup_file,
		)
		return true
	}

	if wayu.dry_run {
		print_header("DRY RUN - No changes will be made")
		rows := make([dynamic]Help_Row, context.temp_allocator)
		append(
			&rows,
			Help_Row{"File", "", term_safe(file_path)},
			Help_Row{"Backup", "", term_safe(chosen.backup_file)},
		)
		if file_path == entries_file_path() &&
		   is_regular_file_nofollow(backup_secrets_companion(chosen.backup_file)) {
			append(&rows, Help_Row{"Also", "", "secrets.json (the copy taken with this backup)"})
		}

		value_panel("Would restore from backup", rows[:])
		fmt.printfln(" %sTo apply changes, remove --dry-run flag%s", get_muted(), RESET)
		return true
	}

	debug("Restoring from: %s", chosen.backup_file)
	content, read_ok := safe_read_file(chosen.backup_file, backup_size_limit(file_path))
	if !read_ok {
		return false
	}
	defer delete(content)

	switch get_base_name(file_path) {
	case WAYU_TOML:
		if !toml_content_is_sane(string(content)) {
			print_error_simple(
				"Backup %s is not valid TOML — refusing to restore it",
				chosen.backup_file,
			)
			return false
		}
	case ENTRIES_FILE:
		store, perr, ok := entries_parse(string(content))
		if !ok {
			print_error_simple(
				"Backup %s is not a valid entry store (%s) — refusing to restore it",
				chosen.backup_file,
				perr,
			)
			return false
		}
		entries_store_destroy(&store)
	}

	// The secrets.json copy taken with an entries.json backup is restored
	// with it (validated first); none: secrets.json is left as it is.
	live_entries := file_path == entries_file_path()
	secrets_copy: []byte
	has_secrets_copy := false
	if live_entries {
		companion := backup_secrets_companion(chosen.backup_file)
		// Only a regular file: a planted symlink would restore whatever it
		// points to as secrets.json.
		if is_regular_file_nofollow(companion) {
			data, err := read_entire_file_capped(companion, context.allocator)
			if err != nil {
				print_error_simple(
					"Cannot read %s: %s — aborting restore",
					companion,
					read_error_text(err),
				)
				return false
			}
			if len(data) > 0 {
				s, perr := secrets_store_parse(string(data))
				secrets_store_destroy(&s)
				if len(perr) > 0 {
					delete(data)
					print_error_simple(
						"%s is not a valid secrets store (%s) — refusing to restore it",
						companion,
						perr,
					)
					return false
				}
			}
			secrets_copy = data
			has_secrets_copy = true
		}
	}
	defer delete(secrets_copy)
	if has_secrets_copy {
		// Over a version 2 store: keep its recipients (secrets_restore_merge).
		merged, rewrapped, merr := secrets_restore_merge(secrets_copy)
		if len(merr) > 0 {
			print_error_simple("%s", merr)
			return false
		}
		if rewrapped {
			delete(secrets_copy)
			secrets_copy = merged
		}
	}

	// Back up the current state so the restore can be undone.
	if os.exists(file_path) && !backup_newest_holds_current(file_path) {
		pre_path, pre_ok := create_backup(file_path, BACKUP_PRE_RESTORE_TAG)
		if !pre_ok {
			print_error_simple("Could not back up current %s — aborting restore", file_path)
			return false
		}
		debug("Backed up current state to: %s", pre_path)
		delete(pre_path)
	}

	// entries.json and secrets.json are restored all or nothing: keep the
	// live entries.json bytes so a failed secrets.json write can put them back.
	prior_entries: []byte
	prior_entries_existed := false
	if has_secrets_copy {
		data, rerr := read_entire_file_capped(file_path, context.allocator)
		if rerr == nil {
			prior_entries = data
			prior_entries_existed = true
		} else if rerr != os.General_Error.Not_Exist {
			print_error_simple(
				"Cannot read %s: %s — aborting restore",
				file_path,
				read_error_text(rerr),
			)
			return false
		}
	}
	defer delete(prior_entries)

	if !safe_write_file(file_path, content) {
		return false
	}
	if has_secrets_copy {
		store_path := fmt.tprintf("%s/%s", wayu.data, SECRETS_STORE_FILE)
		secrets_ok := true
		if len(secrets_copy) == 0 {
			if os.exists(store_path) && os.remove(store_path) != nil {
				print_error_simple("Could not remove %s", store_path)
				secrets_ok = false
			}
		} else {
			if err := write_file_atomic(store_path, secrets_copy); err != nil {
				print_error_simple("Could not restore %s: %v", store_path, err)
				secrets_ok = false
			} else {
				restrict_file_mode(store_path)
			}
		}
		if !secrets_ok {
			rolled_back := false
			if prior_entries_existed {
				if write_file_atomic(file_path, prior_entries) == nil {
					restrict_file_mode(file_path)
					rolled_back = true
				}
			} else {
				rolled_back = os.remove(file_path) == nil
			}
			if rolled_back {
				print_error_simple(
					"Restore aborted: %s could not be restored; %s was left unchanged",
					store_path,
					file_path,
				)
			} else if !prior_entries_existed {
				print_error_simple(
					"Restore incomplete: %s is restored but %s is not; %s did not exist before the restore",
					file_path,
					store_path,
					file_path,
				)
			} else {
				print_error_simple(
					"Restore incomplete: %s is restored but %s is not; the previous %s is in the pre-restore backup",
					file_path,
					store_path,
					file_path,
				)
			}
			return false
		}
		secrets_cache_invalidate()
	}
	// Keep the retention cap across repeated restores. The newest entry holds
	// the state just replaced; the chosen backup is protected explicitly.
	prune_backups(file_path, BACKUP_KEEP_COUNT, chosen.backup_file)

	// entries.json holds secrets: keep it owner-only whatever the backup's mode.
	if get_base_name(file_path) == ENTRIES_FILE {
		restrict_file_mode(file_path)
	}

	// Only regenerate when restoring the live config (not an arbitrary
	// file that happens to be named wayu.toml).
	live_toml := fmt.aprintf("%s/%s", wayu.config, WAYU_TOML)
	defer delete(live_toml)
	if file_path == live_toml || file_path == entries_file_path() {
		if !regenerate_init_core_silently() {
			print_error_simple("%s", PUBLISH_SAVED_ERROR)
			wayu_exit(EXIT_IOERR)
		}
	}

	print_success("Restored from backup: %s", chosen.backup_file)
	return true
}

// Would restoring `backup_file` change nothing? The bytes must be equal, for
// the live entries.json also those of secrets.json when the backup has a copy.
@(private = "file")
backup_matches_file :: proc(file_path, backup_file: string) -> bool {
	current, cerr := read_entire_file_capped(
		file_path,
		context.temp_allocator,
		backup_size_limit(file_path),
	)
	if cerr != nil {
		return false
	}

	saved, serr := read_entire_file_capped(
		backup_file,
		context.temp_allocator,
		backup_size_limit(file_path),
	)
	if serr != nil || string(current) != string(saved) {
		return false
	}

	return(
		file_path != entries_file_path() ||
		backup_secrets_companion_state(backup_file) != .Different \
	)
}

// List all backups for a file from backup/ directory
list_backups_for_file :: proc(file_path: string) -> []BackupInfo {
	key := backup_key(file_path)
	defer delete(key)
	return list_backups_for_key(key, file_path)
}

// Backups stored under `key` (see backup_key), newest first; each
// original_file is a clone of `original`.
list_backups_for_key :: proc(key: string, original: string) -> []BackupInfo {
	file_path := original
	// Search in backup/ directory instead of alongside original file
	dir := fmt.aprintf("%s/backup", wayu.data)
	defer delete(dir)

	pattern := fmt.aprintf("%s.backup.", key)
	defer delete(pattern)

	dir_handle, err := os.open(dir)
	if err != nil {
		return {}
	}
	defer os.close(dir_handle)

	file_infos, read_err := os.read_dir(dir_handle, -1, context.allocator)
	if read_err != nil {
		return {}
	}
	defer os.file_info_slice_delete(file_infos, context.allocator)

	backups := make([dynamic]BackupInfo)
	defer delete(backups)

	for info in file_infos {
		// Regular files only (read_dir does not follow symlinks): a symlink
		// planted in backup/ is never listed, restored or pruned through.
		if strings.has_prefix(info.name, pattern) && info.type == .Regular {
			full_path := fmt.aprintf("%s/%s", dir, info.name)

			// Extract timestamp (+ collision sequence) from filename
			suffix := info.name[len(pattern):]
			pre_restore := strings.has_suffix(suffix, BACKUP_PRE_RESTORE_TAG)
			if pre_restore {
				suffix = suffix[:len(suffix) - len(BACKUP_PRE_RESTORE_TAG)]
			}
			timestamp, seq, stamp_ok := parse_backup_suffix(suffix)
			if !stamp_ok {
				delete(full_path)
				continue
			}

			backup := BackupInfo {
				original_file = strings.clone(file_path),
				backup_file   = full_path,
				timestamp     = timestamp,
				size          = info.size,
				seq           = seq,
				pre_restore   = pre_restore,
			}
			append(&backups, backup)
		}
	}

	// Sort most recent first: timestamp, then collision sequence, then name
	// (deterministic tie-break).
	slice.sort_by(backups[:], proc(a, b: BackupInfo) -> bool {
		d := time.diff(a.timestamp, b.timestamp)
		if d != 0 {
			return d < 0
		}
		if a.seq != b.seq {
			return a.seq > b.seq
		}
		return a.backup_file > b.backup_file
	})

	result := make([]BackupInfo, len(backups))
	for i in 0 ..< len(backups) {
		result[i] = backups[i]
	}
	return result
}

// Parse the stamp of a backup file name, the part after "<key>.backup."
// (BACKUP_PRE_RESTORE_TAG already stripped):
//   YYYY-MM-DD_HH-MM-SS.UUUUUU[-N]   (UTC, microseconds, collision sequence)
// ok=false for anything else: such a file is not a wayu backup.
parse_backup_suffix :: proc(s: string) -> (t: time.Time, seq: int, ok: bool) {
	// Layout of the fixed part; 'd' = ASCII digit.
	LAYOUT :: "dddd-dd-dd_dd-dd-dd.dddddd"
	if len(s) < len(LAYOUT) {
		return
	}
	for c, i in transmute([]u8)string(LAYOUT) {
		if c == 'd' {
			if s[i] < '0' || s[i] > '9' {
				return
			}
		} else if s[i] != c {
			return
		}
	}
	num :: proc(s: string) -> int {
		n := 0
		for c in transmute([]u8)s {n = n * 10 + int(c - '0')}
		return n
	}
	rest := s[len(LAYOUT):]
	if len(rest) > 0 {
		if len(rest) < 2 || rest[0] != '-' {
			return
		}
		for c in transmute([]u8)rest[1:] {
			if c < '0' || c > '9' {
				return
			}
		}
		seq = num(rest[1:])
	}
	parsed, valid := time.datetime_to_time(
		num(s[0:4]),
		num(s[5:7]),
		num(s[8:10]),
		num(s[11:13]),
		num(s[14:16]),
		num(s[17:19]),
		num(s[20:26]) * 1000,
	)
	if !valid {
		return
	}
	return parsed, seq, true
}

// Clean up old backups (keep last N)
cleanup_old_backups :: proc(file_path: string, keep_count: int = 5) -> int {
	key := backup_key(file_path)
	defer delete(key)
	return cleanup_old_backups_key(key, keep_count)
}

cleanup_old_backups_key :: proc(key: string, keep_count: int = 5) -> int {
	debug("Cleaning up old backups for: %s (keep %d)", key, keep_count)

	backups := list_backups_for_key(key, key)
	defer free_backup_infos(backups)

	// Dry-run mode check
	if wayu.dry_run {
		if len(backups) > keep_count {
			print_info("DRY RUN: Would remove %d old backup(s)", len(backups) - keep_count)
		}
		return 0
	}

	if len(backups) <= keep_count {
		debug("No cleanup needed, %d backups <= %d limit", len(backups), keep_count)
		return 0
	}

	// Remove oldest backups
	removed_count := 0
	for i in keep_count ..< len(backups) {
		debug("Removing old backup: %s", backups[i].backup_file)
		err := backup_remove(backups[i].backup_file)
		if err == nil {
			removed_count += 1
		}
	}

	debug("Cleaned up %d old backups", removed_count)
	return removed_count
}

// List all backups with pretty printing
print_backup_list :: proc(file_path: string) {
	backups := list_backups_for_file(file_path)
	defer {
		for backup in backups {
			delete(backup.original_file)
			delete(backup.backup_file)
		}
		delete(backups)
	}

	if len(backups) == 0 {
		if !wayu.plain_output {
			print_info("No backups found for: %s", file_path)
		}
		return
	}

	table := backup_table_new(backups)
	defer table_destroy(&table)

	backup_table_add(&table, get_base_name(file_path), backups)
	output := table_render(table, get_cli_terminal_width())
	defer delete(output)
	fmt.print(output)
	print_list_footer(count_noun(len(backups), "backup", "backups"))
}

// The backups table: file, its number (`backup restore FILE N`), size, time,
// and a Note column ("pre-restore") once a backup has one.
backup_table_new :: proc(backups: ..[]BackupInfo) -> Table {
	note := false
	for group in backups {
		for b in group {
			note = note || b.pre_restore
		}
	}

	headers := make([dynamic]string, context.temp_allocator)
	append(&headers, "⏪ File", "#", "Size", "Created")
	if note {
		append(&headers, "Note")
	}

	return new_table(headers[:])
}

// One file's backups, newest first. The file name is on its first row only,
// except under --plain, where every row is complete.
backup_table_add :: proc(table: ^Table, file_name: string, backups: []BackupInfo) {
	for backup, i in backups {
		time_str := format_backup_time(backup.timestamp)
		defer delete(time_str)

		row := make([dynamic]string, context.temp_allocator)
		append(
			&row,
			file_name if i == 0 || wayu.plain_output else "",
			fmt.tprintf("%d", i + 1),
			fmt.tprintf("%.1f KB", f32(backup.size) / 1024.0),
			strings.clone(time_str, context.temp_allocator),
		)
		if len(table.headers) == 5 {
			append(&row, "pre-restore" if backup.pre_restore else "")
		}

		table_add_row(table, row[:])
	}
}

get_base_name :: proc(file_path: string) -> string {
	last_slash := strings.last_index(file_path, "/")
	if last_slash == -1 {
		return file_path
	}
	return file_path[last_slash + 1:]
}

// Format backup timestamp (UTC, as in the file name) for display:
// "YYYY-MM-DD HH:MM:SS UTC", or ISO-8601 "YYYY-MM-DDTHH:MM:SSZ" with `iso`.
format_backup_time :: proc(timestamp: time.Time, iso := false) -> string {
	year, month, day := time.date(timestamp)
	hour, min, sec := time.clock(timestamp)

	if iso {
		return fmt.aprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", year, int(month), day, hour, min, sec)
	}
	return fmt.aprintf("%04d-%02d-%02d %02d:%02d:%02d UTC", year, int(month), day, hour, min, sec)
}

// Handle backup command
handle_backup_command :: proc(action: Action, args: []string) {
	#partial switch action {
	case .LIST:
		if wayu.json_output {
			print_all_backups_json()
			return
		}
		if len(args) == 0 {
			list_all_backups()
		} else {
			list_backups_for_config(args[0])
		}
	case .RESTORE:
		if len(args) == 0 || len(args) > 2 {
			print_error_simple("Usage: wayu backup restore <config-type> [N|backup-file]")
			help_examples(
				"Examples",
				{
					{"Newest backup", "wayu backup restore path"},
					{"Backup #3 from 'wayu backup list'", "wayu backup restore path 3"},
				},
			)
			wayu_exit(EXIT_USAGE)
		}

		restore_config_backup(args[0], args[1] if len(args) == 2 else "")
	case .REMOVE:
		if len(args) == 0 {
			cleanup_all_old_backups()
		} else {
			cleanup_config_backups(args[0])
		}
	case .GET:
		print_error_simple("get action not supported for backup command")
		fmt.println(" The get action only applies to plugins")
		wayu_exit(EXIT_USAGE)
	case .HELP:
		print_backup_help()
	case .UNKNOWN:
		fmt.eprintln("Unknown backup action")
		print_backup_help()
		wayu_exit(EXIT_USAGE)
	case .ADD:
		print_error_simple("Backups are created automatically when modifying files")
		fmt.println(" Use 'wayu backup list' to see existing backups")
		wayu_exit(EXIT_USAGE)
	case .CLEAN:
		print_error_simple("clean action not supported for backup command")
		fmt.println(" The clean action only applies to path entries")
		wayu_exit(EXIT_USAGE)
	case .DEDUP:
		print_error_simple("dedup action not supported for backup command")
		fmt.println(" The dedup action only applies to path entries")
		wayu_exit(EXIT_USAGE)
	}
}

// The groups `backup list` / `backup rm` act on: wayu.toml and entries.json
// always (so they are shown even with no backups), then every other group in
// the backup dir (the rc file from init, plugins.json, ...). Free with delete_backup_keys.
backup_list_groups :: proc() -> []string {
	keys := list_backup_keys()
	out := make([dynamic]string, 0, len(keys) + 2)
	for k in ([]string{WAYU_TOML, ENTRIES_FILE}) {
		if !slice.contains(keys, k) {
			append(&out, strings.clone(k))
		}
	}
	append(&out, ..keys)
	delete(keys)
	slice.sort_by(out[:], proc(a, b: string) -> bool {
		rank :: proc(k: string) -> int {
			switch k {
			case WAYU_TOML:
				return 0
			case ENTRIES_FILE:
				return 1
			}
			return 2
		}
		if rank(a) != rank(b) {
			return rank(a) < rank(b)
		}
		return a < b
	})
	return out[:]
}

// Emit the same data as list_all_backups as a JSON document.
// Shape: { "backups": [ {"file": "<config>", "count": N, "entries": [ ... ]}, ... ]
// "file" is wayu.toml, another wayu file name, or the rc file's path
// (~/.config/zsh/.zshrc); "timestamp" is ISO-8601 UTC.
print_all_backups_json :: proc() {
	keys := backup_list_groups()
	defer delete_backup_keys(keys)

	fmt.println("{")
	fmt.println(`  "backups": [`)

	first_file := true
	for key in keys {
		file_name := backup_key_display(key, context.temp_allocator)
		backups := list_backups_for_key(key, key)
		defer free_backup_infos(backups)

		if !first_file {
			fmt.println(",")
		}
		first_file = false

		// `{` is a struct-verb opener in Odin's fmt — emit via %c.
		file_name_j := json_escape(file_name)
		defer delete(file_name_j)
		fmt.printf(
			"    %c\"file\": \"%s\", \"count\": %d, \"entries\": [",
			'{',
			file_name_j,
			len(backups),
		)
		if len(backups) == 0 {
			fmt.print("]")
			fmt.print('}')
			continue
		}
		fmt.println()

		for backup, i in backups {
			time_str := format_backup_time(backup.timestamp, iso = true)
			defer delete(time_str)
			if i > 0 {
				fmt.println(",")
			}
			// Paths come from $HOME and may contain `"`, `\` or control
			// characters — escape so the document stays valid JSON.
			path_j := json_escape(backup.backup_file)
			defer delete(path_j)
			fmt.printf(
				"      %c\"index\": %d, \"timestamp\": \"%s\", \"size_bytes\": %d, \"path\": \"%s\", \"pre_restore\": %v%c",
				'{',
				i + 1,
				time_str,
				backup.size,
				path_j,
				backup.pre_restore,
				'}',
			)
		}
		fmt.println()
		fmt.print("    ]")
		fmt.print('}')
	}

	fmt.println()
	fmt.println("  ]")
	fmt.println("}")
}

// List backups for all config files
list_all_backups :: proc() {
	keys := backup_list_groups()
	defer delete_backup_keys(keys)

	groups := make([dynamic][]BackupInfo, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	defer for g in groups {
		free_backup_infos(g)
	}

	other_files := false
	total_backups := 0
	for key in keys {
		backups := list_backups_for_key(key, key)
		if len(backups) == 0 {
			free_backup_infos(backups)
			continue
		}

		if key != WAYU_TOML && key != ENTRIES_FILE {
			other_files = true
		}

		append(&groups, backups)
		append(&names, backup_key_display(key, context.temp_allocator))
		total_backups += len(backups)
	}

	if total_backups == 0 {
		if !wayu.plain_output {
			print_info("No backups found")
			fmt.println("Backups are created automatically when you modify configuration files.")
		}
		return
	}

	table := backup_table_new(..groups[:])
	defer table_destroy(&table)

	for g, i in groups {
		backup_table_add(&table, names[i], g)
	}

	output := table_render(table, get_cli_terminal_width())
	defer delete(output)
	fmt.print(output)
	print_list_footer(
		fmt.tprintf(
			"%s in %s",
			count_noun(total_backups, "backup", "backups"),
			count_noun(len(groups), "file", "files"),
		),
	)
	if other_files {
		// `backup restore` takes wayu.toml, entries.json and the shell
		// startup files (by the name shown above); the others are plain copies.
		print_list_footer(
			fmt.tprintf(
				"Shell startup files: 'wayu backup restore <name above>'. Other files: copy a backup back by hand from %s/backup (see 'wayu backup list --json' for paths)",
				wayu.data,
			),
		)
	}
}

// List backups for specific config type
list_backups_for_config :: proc(config_type: string) {
	config_file := get_config_file_path(config_type)
	if config_file == "" {
		print_error_simple("Unknown config type: %s", config_type)
		fmt.println(
			" Valid types: toml, entries (or path, alias, constants), or a shell startup file (.zshrc, .bashrc, ...)",
		)
		wayu_exit(EXIT_DATAERR)
	}
	defer delete(config_file)

	print_backup_list(config_file)
}

// Restore backup for specific config type
restore_config_backup :: proc(config_type: string, selector := "") {
	config_file := get_config_file_path(config_type)
	if config_file == "" {
		print_error_simple("Unknown config type: %s", config_type)
		fmt.println(
			" Valid types: toml, entries (or path, alias, constants), or a shell startup file (.zshrc, .bashrc, ...)",
		)
		wayu_exit(EXIT_DATAERR)
	}
	defer delete(config_file)

	// path/alias/constants all live in the single entries.json, so restoring
	// any of them reverts the WHOLE file. Make that explicit.
	is_entries := get_base_name(config_file) == ENTRIES_FILE
	shared_note :=
		"entries.json holds PATH entries, aliases AND constants — restoring reverts all of them." if \
			is_entries else \
			"Restoring reverts the entire wayu.toml."
	if !is_entries && get_base_name(config_file) != WAYU_TOML {
		shared_note = fmt.tprintf(
			"Restoring replaces the whole %s with the backup.",
			optimize_tilde(config_file),
		)
	}

	// Resolve an explicit selector up front: a bad index/name is a data
	// error (65), not an I/O failure.
	backups := list_backups_for_file(config_file)
	defer free_backup_infos(backups)
	idx := -1
	if len(backups) > 0 {
		idx = select_backup(backups, selector)
		if idx < 0 {
			wayu_exit(EXIT_DATAERR)
		}
	}

	if !wayu.dry_run && !wayu.yes_flag {
		print_error("This operation requires confirmation.")
		fmt.println()
		name := get_base_name(config_file)
		if idx >= 0 {
			value_panel(
				"Restore",
				{
					{"File", "", term_safe(name)},
					{"Backup", "", term_safe(backups[idx].backup_file)},
					{"Before", "", fmt.tprintf("the current %s will be backed up first", name)},
				},
			)
		} else {
			value_panel("Restore", {{"File", "", term_safe(name)}, {"Backup", "", "none found"}})
		}

		print_backup_note(shared_note)
		fmt.println()
		command := fmt.tprintf("wayu backup restore %s --yes", config_type)
		if len(selector) > 0 {
			command = fmt.tprintf("wayu backup restore %s %s --yes", config_type, selector)
		}

		help_examples("Confirm", {{"Add --yes to proceed", command}})
		wayu_exit(EXIT_USAGE)
	}

	// Select the backup again under the lock, as with every other writer.
	// Preview must not create a lock file.
	if !wayu.dry_run {
		config_lock_acquire_or_exit()
	}

	defer if !wayu.dry_run do config_lock_release()

	// Malformed stores can be repaired by restoring a backup. An intact
	// newer format must instead be opened by a newer wayu.
	if is_entries {
		newer := false
		store, err, ok := entries_read(newer_out = &newer)
		if ok {
			entries_store_destroy(&store)
		}

		if newer {
			print_error_simple("%s", err)
			wayu_exit(EXIT_CONFIG)
		}
	}

	print_backup_note(shared_note)
	if !restore_from_backup(config_file, selector) && !wayu.dry_run {
		wayu_exit(EXIT_IOERR)
	}
}

// " Note: entries.json holds …" above a restore.
@(private = "file")
print_backup_note :: proc(note: string) {
	fmt.printfln(" %sNote:%s %s", get_help_accent(), RESET, note)
}

// The old backups `backup rm FILE` would remove, as a table: backup file,
// its number in 'wayu backup list FILE' (`first` for the first one), and
// when it was taken.
@(private = "file")
print_old_backups :: proc(backups: []BackupInfo, first: int) {
	table := new_table([]string{"⏪ Backup", "#", "Created"})
	defer table_destroy(&table)

	for backup, i in backups {
		time_str := format_backup_time(backup.timestamp)
		defer delete(time_str)

		table_add_row(
			&table,
			[]string {
				get_base_name(backup.backup_file),
				fmt.tprintf("%d", first + i),
				strings.clone(time_str, context.temp_allocator),
			},
		)
	}

	output := table_render(table, get_cli_terminal_width())
	defer delete(output)

	fmt.print(output)
}

// Clean up old backups for all config files
cleanup_all_old_backups :: proc() {
	keys := backup_list_groups()
	defer delete_backup_keys(keys)

	// Old backups per group (beyond the newest BACKUP_KEEP_COUNT).
	excess := make([]int, len(keys))
	defer delete(excess)
	total_to_remove := 0
	for key, i in keys {
		backups := list_backups_for_key(key, key)
		excess[i] = max(len(backups) - BACKUP_KEEP_COUNT, 0)
		total_to_remove += excess[i]
		free_backup_infos(backups)
	}

	if total_to_remove == 0 {
		print_info("No old backups to clean up")
		return
	}

	// One row per file with old backups: the file and how many go.
	print_excess :: proc(keys: []string, excess: []int, total: int) {
		table := new_table([]string{"⏪ File", "Old backups"})
		defer table_destroy(&table)

		for key, i in keys {
			if excess[i] == 0 {
				continue
			}

			table_add_row(
				&table,
				[]string {
					backup_key_display(key, context.temp_allocator),
					fmt.tprintf("%d", excess[i]),
				},
			)
		}

		output := table_render(table, get_cli_terminal_width())
		defer delete(output)

		fmt.print(output)
		print_list_footer(
			count_noun(total, "old backup", "old backups"),
			fmt.tprintf("the newest %d of each file are kept", BACKUP_KEEP_COUNT),
		)
	}

	// Dry-run mode check
	if wayu.dry_run {
		print_header("DRY RUN - No changes will be made")
		fmt.println()
		print_warning("Would remove %d old backup(s):", total_to_remove)
		print_excess(keys, excess, total_to_remove)
		fmt.println()
		fmt.printfln(" %sTo apply changes, remove --dry-run flag%s", get_muted(), RESET)
		return
	}

	// Check for --yes flag (required for confirmation)
	if !wayu.yes_flag {
		print_error("This operation requires confirmation.")
		fmt.println()
		fmt.printfln(" Found %d old backup(s) to remove:", total_to_remove)
		print_excess(keys, excess, total_to_remove)
		fmt.println()
		help_examples("Confirm", {{"Add --yes to proceed", "wayu backup rm --yes"}})
		wayu_exit(EXIT_USAGE)
	}

	// Proceed with removal
	total_removed := 0
	for key in keys {
		total_removed += cleanup_old_backups_key(key, BACKUP_KEEP_COUNT)
	}

	if total_removed > 0 {
		print_success("Cleaned up %d old backup(s)", total_removed)
	} else {
		print_info("No old backups to clean up")
	}
}

// Clean up old backups for specific config type
cleanup_config_backups :: proc(config_type: string) {
	config_file := get_config_file_path(config_type)
	if config_file == "" {
		print_error_simple("Unknown config type: %s", config_type)
		fmt.println(
			" Valid types: toml, entries (or path, alias, constants), or a shell startup file (.zshrc, .bashrc, ...)",
		)
		wayu_exit(EXIT_DATAERR)
	}
	defer delete(config_file)

	// First, count how many backups will be removed
	backups := list_backups_for_file(config_file)
	defer {
		for backup in backups {
			delete(backup.original_file)
			delete(backup.backup_file)
		}
		delete(backups)
	}

	if len(backups) <= 5 {
		print_info("No old backups to clean up for %s", config_type)
		return
	}

	to_remove := len(backups) - 5

	// Dry-run mode check
	if wayu.dry_run {
		print_header("DRY RUN - No changes will be made")
		fmt.println()
		print_warning("Would remove %d old backup(s) for %s:", to_remove, config_type)
		print_old_backups(backups[5:], 6)
		fmt.println()
		fmt.printfln(" %sTo apply changes, remove --dry-run flag%s", get_muted(), RESET)
		return
	}

	// Check for --yes flag (required for confirmation)
	if !wayu.yes_flag {
		print_error("This operation requires confirmation.")
		fmt.println()
		fmt.printfln(" Found %d old backup(s) to remove for %s:", to_remove, config_type)
		print_old_backups(backups[5:], 6)
		fmt.println()
		help_examples(
			"Confirm",
			{{"Add --yes to proceed", fmt.tprintf("wayu backup rm %s --yes", config_type)}},
		)
		wayu_exit(EXIT_USAGE)
	}

	removed := cleanup_old_backups(config_file, 5)
	if removed > 0 {
		print_success("Cleaned up %d old backup(s) for %s", removed, config_type)
	} else {
		print_info("No old backups to clean up for %s", config_type)
	}
}

// A panel of label/value rows (plugin info, a restore preview). Unlike
// help_panel the values are never wrapped: a path or URL wider than the
// panel stays whole on its line, so it can be copied. Values must already be
// terminal-safe.
value_panel :: proc(title: string, rows: []Help_Row) {
	label_w := 0
	for row in rows {
		label_w = max(label_w, visual_width(row.name))
	}

	lines := make([]string, len(rows), context.temp_allocator)
	for row, i in rows {
		lines[i] = fmt.tprintf(
			"%s%s%s%s%s",
			get_primary(),
			row.name,
			RESET,
			strings.repeat(" ", label_w - visual_width(row.name) + 2, context.temp_allocator),
			row.desc,
		)
	}

	help_box(title, lines)
}

// Get config file path for backup operations
get_config_file_path :: proc(config_type: string) -> string {
	// PATH entries, aliases and constants share entries.json, so those
	// types (and "entries") resolve to it; "toml" is wayu.toml.
	switch config_type {
	case "entries", "path", "alias", "constants":
		return entries_file_path(context.allocator)
	case "toml":
		return fmt.aprintf("%s/%s", wayu.config, WAYU_TOML)
	case:
		return startup_file_for_backup_name(config_type)
	}
}

// A shell startup file (zsh, bash or fish; see shell_startup_files) named
// by its backup group as `backup list` shows it (".zshrc",
// "~/.config/zsh/.zshrc"), its key or its path. `wayu optimize` backs these
// up before rewriting them. "" (not allocated) when `name` is none of them.
startup_file_for_backup_name :: proc(name: string) -> string {
	if len(name) == 0 {
		return ""
	}
	for sh in ([]ShellType{.ZSH, .BASH, .FISH}) {
		for f in shell_startup_files(sh, context.temp_allocator) {
			key := backup_key(f, context.temp_allocator)
			if name == f ||
			   name == key ||
			   name == backup_key_display(key, context.temp_allocator) ||
			   name == optimize_tilde(f) {
				return strings.clone(f)
			}
		}
	}
	return ""
}

// Help for backup command
print_backup_help :: proc() {
	help_usage(
		"wayu backup list [config-type]",
		"wayu backup restore <config-type> [N|file] --yes",
		"wayu backup remove [config-type]",
		"wayu backup help",
	)
	help_description(
		"Manage configuration backups. 'restore' restores the newest backup, or #N / a file from 'wayu backup list'; 'remove' cleans up old backups.",
	)
	if spec := find_command_spec_by_name("backup"); spec != nil {
		help_actions_panel(spec)
		help_options_panel(spec, {{"--yes", "-y", "Confirm restore and remove"}})
	}

	help_panel(
		"Config types",
		{
			{"toml", "", "wayu.toml"},
			{
				"entries",
				"",
				"entries.json (path, alias and constants are the same file: a restore reverts all PATH entries, aliases and constants)",
			},
		},
	)
	help_examples(
		"Examples",
		{
			{"List all backups", "wayu backup list"},
			{"List path backups only", "wayu backup list path"},
			{"Restore path configuration from backup", "wayu backup restore path --yes"},
			{"Restore #3 from 'wayu backup list'", "wayu backup restore path 3 --yes"},
			{"Clean up old backups", "wayu backup rm"},
		},
	)
	help_notes(
		"Notes",
		{
			"Backups are created automatically before modifications",
			"Only the last 5 backups are kept per file; one backup per command",
			fmt.tprintf("Backup files are stored in %s/backup/", wayu.data),
			"Restore backs up the current file first ([pre-restore]); without N it uses the newest backup that is not a [pre-restore] one",
		},
	)
}

@(private = "file")
backup_size_limit :: proc(path: string) -> int {
	if strings.has_prefix(path, fmt.tprintf("%s/scripts/", wayu.data)) do return SCRIPT_FILE_BYTES_MAX
	return CONFIG_FILE_BYTES_MAX
}
