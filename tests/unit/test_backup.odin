// test_backup.odin - Tests for backup module

package test_wayu

import wayu "../../src"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
test_create_backup_nonexistent_file :: proc(t: ^testing.T) {
	// When the source file doesn't exist, create_backup returns ("", false).
	// ok=false signals "no backup was made" — callers must treat this as a no-op, not an error.
	fake_file := test_tmp("wayu-test-nonexistent-file")

	backup_path, ok := wayu.create_backup(fake_file)
	defer if len(backup_path) > 0 do delete(backup_path)

	testing.expect(t, !ok, "Should return false for non-existent file (no backup made)")
	testing.expect(t, backup_path == "", "Should return empty path for non-existent file")
}

@(test)
test_create_backup_existing_file :: proc(t: ^testing.T) {
	// Point wayu.data to a temp dir so backup/ can be created there
	original_data := wayu.wayu.data
	wayu.wayu.data = test_tmp("wayu-test-backup")
	os.make_directory(test_tmp("wayu-test-backup"))
	os.make_directory(test_tmp("wayu-test-backup/backup"))
	defer {wayu.wayu.data = original_data; os.remove_all(test_tmp("wayu-test-backup"))}

	// Create a temporary file
	test_content := "test backup content\nline 2\n"
	test_file := test_tmp("wayu-test-backup-source")

	_ = os.write_entire_file(test_file, transmute([]byte)test_content)
	defer os.remove(test_file)

	// Create backup
	backup_path, ok := wayu.create_backup(test_file)
	defer if ok do delete(backup_path)
	defer if ok do os.remove(backup_path)

	testing.expect(t, ok, "Should create backup successfully")
	testing.expect(t, len(backup_path) > 0, "Should return backup path")
	testing.expect(
		t,
		strings.contains(backup_path, ".backup."),
		"Backup should have .backup. in name",
	)

	// Verify backup content
	if ok {
		backup_content, read_err := os.read_entire_file(backup_path, context.allocator)
		if read_err == nil {
			defer delete(backup_content)
			testing.expect(
				t,
				string(backup_content) == test_content,
				"Backup content should match original",
			)
		}
	}
}

@(test)
test_get_directory_path :: proc(t: ^testing.T) {
	// Test directory path extraction
	test_cases := []struct {
		input:    string,
		expected: string,
	} {
		{"/home/user/file.txt", "/home/user"},
		{"/tmp/test.conf", "/tmp"},
		{"file.txt", "."},
		{"/file.txt", ""},
	}

	for test_case in test_cases {
		result := wayu.get_directory_path(test_case.input)
		msg := fmt.aprintf(
			"get_directory_path('%s') should return '%s', got '%s'",
			test_case.input,
			test_case.expected,
			result,
		)
		testing.expect(t, result == test_case.expected, msg)
		delete(msg)
	}
}

@(test)
test_get_base_name :: proc(t: ^testing.T) {
	// Test base name extraction
	test_cases := []struct {
		input:    string,
		expected: string,
	} {
		{"/home/user/file.txt", "file.txt"},
		{"/tmp/test.conf", "test.conf"},
		{"file.txt", "file.txt"},
		{"/file.txt", "file.txt"},
	}

	for test_case in test_cases {
		result := wayu.get_base_name(test_case.input)
		msg := fmt.aprintf(
			"get_base_name('%s') should return '%s', got '%s'",
			test_case.input,
			test_case.expected,
			result,
		)
		testing.expect(t, result == test_case.expected, msg)
		delete(msg)
	}
}

@(test)
test_format_backup_time :: proc(t: ^testing.T) {
	// Test time formatting
	// Create a known time: 2022-01-01 12:30:45
	test_time := time.unix(1640995845, 0) // 2022-01-01 12:30:45 UTC

	formatted := wayu.format_backup_time(test_time)
	defer delete(formatted)

	// Should format as YYYY-MM-DD HH:MM:SS
	testing.expect(t, strings.contains(formatted, "2022-01-01"), "Should contain correct date")
	testing.expect(t, strings.contains(formatted, ":10:"), "Should contain correct time")
}

@(test)
test_list_backups_for_nonexistent_file :: proc(t: ^testing.T) {
	// Test listing backups for non-existent file
	fake_file := test_tmp("wayu-test-no-backups-file")

	backups := wayu.list_backups_for_file(fake_file)
	defer {
		for backup in backups {
			delete(backup.original_file)
			delete(backup.backup_file)
		}
		delete(backups)
	}

	testing.expect(t, len(backups) == 0, "Should return empty list for non-existent file")
}

@(test)
test_get_config_file_path :: proc(t: ^testing.T) {
	// Initialize shell globals before testing
	wayu.init_shell_globals()

	// Test config file path resolution
	test_cases := []struct {
		config_type: string,
		should_work: bool,
	}{{"path", true}, {"alias", true}, {"constants", true}, {"invalid", false}, {"", false}}

	for test_case in test_cases {
		result := wayu.get_config_file_path(test_case.config_type)
		defer if len(result) > 0 do delete(result)

		if test_case.should_work {
			msg := fmt.aprintf("Should return path for '%s'", test_case.config_type)
			testing.expect(t, len(result) > 0, msg)
			delete(msg)
			// Check that it's an absolute path
			testing.expect(t, strings.has_prefix(result, "/"), "Should be an absolute path")
		} else {
			msg := fmt.aprintf("Should return empty for invalid type '%s'", test_case.config_type)
			testing.expect(t, result == "", msg)
			delete(msg)
		}
	}
}

@(test)
test_backup_workflow :: proc(t: ^testing.T) {
	// Test complete backup workflow: create -> list -> restore
	original_data := wayu.wayu.data
	wayu.wayu.data = test_tmp("wayu-test-backup-wf")
	os.make_directory(test_tmp("wayu-test-backup-wf"))
	defer {wayu.wayu.data = original_data; os.remove_all(test_tmp("wayu-test-backup-wf"))}

	// Setup test file
	test_content := "original content for backup test\n"
	test_file := test_tmp("wayu-test-backup-workflow")

	_ = os.write_entire_file(test_file, transmute([]byte)test_content)
	defer os.remove(test_file)

	// Create first backup
	backup1_path, ok1 := wayu.create_backup(test_file)
	defer if ok1 do delete(backup1_path)
	defer if ok1 do os.remove(backup1_path)

	testing.expect(t, ok1, "Should create first backup")

	// Modify file
	modified_content := "modified content\n"
	_ = os.write_entire_file(test_file, transmute([]byte)modified_content)

	// No sleep: stamps carry microseconds plus a collision sequence, so
	// back-to-back backups are distinct and ordered (OKAMI-358).

	// Create second backup
	backup2_path, ok2 := wayu.create_backup(test_file)
	defer if ok2 do delete(backup2_path)
	defer if ok2 do os.remove(backup2_path)

	testing.expect(t, ok2, "Should create second backup")

	// List backups
	backups := wayu.list_backups_for_file(test_file)
	defer {
		for backup in backups {
			delete(backup.original_file)
			delete(backup.backup_file)
		}
		delete(backups)
	}

	// Should find at least 2 backups (may be more from previous test runs)
	testing.expect(t, len(backups) >= 2, "Should find at least two backups")

	// Verify backups are sorted by timestamp (most recent first)
	if len(backups) >= 2 {
		diff := time.diff(backups[0].timestamp, backups[1].timestamp)
		testing.expect(t, diff <= 0, "Backups should be sorted by timestamp (newest first)")
	}

	// Restore from backup
	restore_ok := wayu.restore_from_backup(test_file)
	testing.expect(t, restore_ok, "Should restore from backup")

	// Verify restored content
	restored_content, read_err := os.read_entire_file(test_file, context.allocator)
	if read_err == nil {
		defer delete(restored_content)
		testing.expect(
			t,
			string(restored_content) == modified_content,
			"Restored content should match most recent backup",
		)
	}
}

@(test)
test_cleanup_old_backups :: proc(t: ^testing.T) {
	// Test backup cleanup functionality
	original_data := wayu.wayu.data
	// Per-process paths: parallel test runs (e.g. several worktrees) must not collide.
	data_dir := test_tmp("wayu-test-backup-cleanup")
	wayu.wayu.data = data_dir
	os.make_directory(data_dir)
	defer {wayu.wayu.data = original_data; os.remove_all(data_dir)}

	// Create test file
	test_content := "content for cleanup test\n"
	test_file := test_tmp("wayu-test-cleanup")

	_ = os.write_entire_file(test_file, transmute([]byte)test_content)
	defer os.remove(test_file)

	// Create multiple backups
	backup_paths: [dynamic]string
	defer {
		for path in backup_paths {
			delete(path)
			os.remove(path)
		}
		delete(backup_paths)
	}

	for i in 0 ..< 7 {
		backup_path, ok := wayu.create_backup(test_file)
		if ok {
			append(&backup_paths, backup_path)
		}
	}

	testing.expect(t, len(backup_paths) == 7, "Should create 7 backups")

	// Clean up old backups (keep only 3)
	removed_count := wayu.cleanup_old_backups(test_file, 3)

	testing.expect(t, removed_count == 4, "Should remove 4 old backups")

	// Verify only 3 backups remain
	remaining_backups := wayu.list_backups_for_file(test_file)
	defer {
		for backup in remaining_backups {
			delete(backup.original_file)
			delete(backup.backup_file)
		}
		delete(remaining_backups)
	}

	testing.expect(t, len(remaining_backups) == 3, "Should have 3 backups remaining")
}

@(test)
test_restore_nonexistent_backup :: proc(t: ^testing.T) {
	// Test restore when no backups exist
	fake_file := test_tmp("wayu-test-no-restore-file")

	result := wayu.restore_from_backup(fake_file)
	testing.expect(t, !result, "Should fail when no backups exist")
}
// Regression (#1): back-to-back backups within the same second used to share
// a second-resolution filename, so the second write overwrote the first and
// the pristine pre-operation copy was lost.
@(test)
test_rapid_backups_are_unique :: proc(t: ^testing.T) {
	original_data := wayu.wayu.data
	wayu.wayu.data = test_tmp("wayu-test-backup-rapid")
	os.make_directory(test_tmp("wayu-test-backup-rapid"))
	defer {wayu.wayu.data = original_data; os.remove_all(test_tmp("wayu-test-backup-rapid"))}

	test_file := test_tmp("wayu-test-backup-rapid-src")
	defer os.remove(test_file)

	contents := []string{"v0\n", "v1\n", "v2\n", "v3\n", "v4\n"}
	paths: [dynamic]string
	defer {for p in paths {delete(p)}; delete(paths)}

	for c in contents {
		_ = os.write_entire_file(test_file, transmute([]byte)c)
		p, ok := wayu.create_backup(test_file)
		testing.expect(t, ok, "backup should succeed")
		if ok {
			append(&paths, p)
		}
	}
	testing.expect_value(t, len(paths), len(contents))

	// All distinct, each holds the content it was taken from.
	for p, i in paths {
		for q, j in paths {
			if i != j {
				testing.expect(t, p != q, "backup paths must be unique")
			}
		}
		data, err := os.read_entire_file(p, context.allocator)
		if err == nil {
			testing.expect_value(t, string(data), contents[i])
			delete(data)
		}
	}

	// list_backups_for_file returns newest first: v4 .. v0.
	backups := wayu.list_backups_for_file(test_file)
	defer {
		for b in backups {delete(b.original_file); delete(b.backup_file)}
		delete(backups)
	}
	testing.expect_value(t, len(backups), len(contents))
	if len(backups) == len(contents) {
		for b, i in backups {
			testing.expect_value(t, b.backup_file, paths[len(paths) - 1 - i])
		}
	}

	// Cleanup keeps the newest N.
	removed := wayu.cleanup_old_backups(test_file, 2)
	testing.expect_value(t, removed, 3)
	testing.expect(t, os.exists(paths[4]) && os.exists(paths[3]), "newest backups kept")
	testing.expect(t, !os.exists(paths[0]), "oldest backup removed")
}

@(test)
test_parse_backup_suffix_formats :: proc(t: ^testing.T) {
	base, seq0, ok0 := wayu.parse_backup_suffix("2026-01-09_19-45-30.000250")
	testing.expect(t, ok0, "current format parses")
	y, m, d := time.date(base)
	testing.expect(t, y == 2026 && int(m) == 1 && d == 9, "date")
	testing.expect_value(t, seq0, 0)
	earlier, _, _ := wayu.parse_backup_suffix("2026-01-09_19-45-30.000249")
	testing.expect(t, time.diff(earlier, base) > 0, "fractional part must be honoured")

	// Collision sequence suffix.
	same, seq, ok := wayu.parse_backup_suffix("2026-01-09_19-45-30.000250-3")
	testing.expect(t, ok)
	testing.expect(t, time.diff(base, same) == 0, "seq does not change time")
	testing.expect_value(t, seq, 3)

	// Anything else is not a wayu backup (second resolution, unix seconds,
	// garbage, a bad sequence).
	for bad in ([]string {
			"2026-01-09_19-45-30",
			"1640995200",
			"abc123",
			"2026-01-09_19-45-30.000250-",
			"2026-01-09_19-45-30.000250x",
		}) {
		_, _, bad_ok := wayu.parse_backup_suffix(bad)
		testing.expectf(t, !bad_ok, "%q must not parse", bad)
	}
}

// Regression (#2): restore must refuse a corrupt wayu.toml backup and must
// back up the current file before overwriting it.
@(test)
test_restore_rejects_invalid_toml_backup :: proc(t: ^testing.T) {
	original_data := wayu.wayu.data
	wayu.wayu.data = test_tmp("wayu-test-restore-invalid")
	os.make_directory(test_tmp("wayu-test-restore-invalid"))
	os.make_directory(test_tmp("wayu-test-restore-invalid/backup"))
	os.make_directory(test_tmp("wayu-test-restore-invalid/cfg"))
	defer {wayu.wayu.data = original_data; os.remove_all(test_tmp("wayu-test-restore-invalid"))}

	target := test_tmp("wayu-test-restore-invalid/cfg/wayu.toml")
	good := "[paths]\nbin = \"/usr/bin\"\n"
	_ = os.write_entire_file(target, transmute([]byte)good)

	bad := "[paths\nnot = = toml\n"
	bad_backup := test_tmp(
		"wayu-test-restore-invalid/backup/wayu.toml.backup.2030-01-01_00-00-00.000000",
	)
	_ = os.write_entire_file(bad_backup, transmute([]byte)bad)

	ok := wayu.restore_from_backup(target)
	testing.expect(t, !ok, "restore of invalid TOML must fail")

	data, err := os.read_entire_file(target, context.allocator)
	if err == nil {
		testing.expect_value(t, string(data), good)
		delete(data)
	}
}

@(test)
test_restore_backs_up_current_first :: proc(t: ^testing.T) {
	original_data := wayu.wayu.data
	wayu.wayu.data = test_tmp("wayu-test-restore-pre")
	os.make_directory(test_tmp("wayu-test-restore-pre"))
	defer {wayu.wayu.data = original_data; os.remove_all(test_tmp("wayu-test-restore-pre"))}

	target := test_tmp("wayu-test-restore-pre-src")
	defer os.remove(target)

	_ = os.write_entire_file(target, transmute([]byte)string("old\n"))
	p, ok := wayu.create_backup(target)
	testing.expect(t, ok, "seed backup")
	if ok {
		delete(p)
	}
	_ = os.write_entire_file(target, transmute([]byte)string("current\n"))

	testing.expect(t, wayu.restore_from_backup(target), "restore succeeds")

	data, err := os.read_entire_file(target, context.allocator)
	if err == nil {
		testing.expect_value(t, string(data), "old\n")
		delete(data)
	}

	// The pre-restore "current" content must be preserved as the newest backup.
	backups := wayu.list_backups_for_file(target)
	defer {
		for b in backups {delete(b.original_file); delete(b.backup_file)}
		delete(backups)
	}
	testing.expect_value(t, len(backups), 2)
	if len(backups) > 0 {
		newest, rerr := os.read_entire_file(backups[0].backup_file, context.allocator)
		if rerr == nil {
			testing.expect_value(t, string(newest), "current\n")
			delete(newest)
		}
	}
}

// OKAMI-232: every CLI write prunes to BACKUP_KEEP_COUNT, and one process
// backs a file up only once (bulk commands keep their pre-command copy).
@(test)
test_backup_cli_retention_and_once_per_run :: proc(t: ^testing.T) {
	dir := test_tmp("wayu-test-backup-retention")
	original_data := wayu.wayu.data
	wayu.wayu.data = dir
	os.remove_all(dir)
	os.make_directory(dir)
	defer {wayu.wayu.data = original_data; os.remove_all(dir)}
	target := test_tmp("wayu-test-backup-retention-src")
	defer os.remove(target)
	defer wayu.backup_run_reset()

	count :: proc(f: string) -> int {
		b := wayu.list_backups_for_file(f)
		defer wayu.free_backup_infos(b)
		return len(b)
	}

	// Same process: only the first write is backed up.
	wayu.backup_run_reset()
	_ = os.write_entire_file(target, transmute([]byte)string("v0\n"))
	testing.expect(t, wayu.create_backup_cli(target))
	_ = os.write_entire_file(target, transmute([]byte)string("v1\n"))
	testing.expect(t, wayu.create_backup_cli(target))
	testing.expect_value(t, count(target), 1)

	// Simulated separate invocations: capped at BACKUP_KEEP_COUNT.
	for i in 0 ..< 12 {
		wayu.backup_run_reset()
		_ = os.write_entire_file(target, transmute([]byte)fmt.tprintf("w%d\n", i))
		testing.expect(t, wayu.create_backup_cli(target))
	}
	testing.expect_value(t, count(target), wayu.BACKUP_KEEP_COUNT)
}

// OKAMI-232: restore can pick a backup, and the default skips pre-restore
// snapshots so repeated restores don't ping-pong.
@(test)
test_restore_selects_backup :: proc(t: ^testing.T) {
	dir := test_tmp("wayu-test-restore-select")
	original_data := wayu.wayu.data
	wayu.wayu.data = dir
	os.remove_all(dir)
	os.make_directory(dir)
	defer {wayu.wayu.data = original_data; os.remove_all(dir)}
	target := test_tmp("wayu-test-restore-select-src")
	defer os.remove(target)

	read :: proc(f: string) -> string {
		d, err := os.read_entire_file(f, context.temp_allocator)
		return err == nil ? string(d) : ""
	}

	for v in ([]string{"a\n", "b\n", "c\n"}) {
		_ = os.write_entire_file(target, transmute([]byte)v)
		p, ok := wayu.create_backup(target)
		if ok {
			delete(p)
		}
	}
	_ = os.write_entire_file(target, transmute([]byte)string("d\n"))
	// list (newest first): c, b, a

	testing.expect(t, wayu.restore_from_backup(target), "default restore")
	testing.expect_value(t, read(target), "c\n")
	// list now: pre-restore(d), c, b, a

	// Second default restore: still c (skips the pre-restore copy of d). The
	// file already holds it, so nothing changes, the list included.
	testing.expect(t, wayu.restore_from_backup(target), "repeat restore")
	testing.expect_value(t, read(target), "c\n")
	testing.expect_value(t, backup_count(target), 4)

	// #4 is "a".
	testing.expect(t, wayu.restore_from_backup(target, "4"), "restore by index")
	testing.expect_value(t, read(target), "a\n")
	// list now: pre-restore(c), pre-restore(d), c, b, a

	// Undo via the pre-restore snapshot (newest, #1).
	testing.expect(t, wayu.restore_from_backup(target, "1"), "undo restore")
	testing.expect_value(t, read(target), "c\n")

	// Restores prune their own snapshots (OKAMI-273): still capped.
	// list now: pre-restore(a), pre-restore(c), pre-restore(d), c, b
	b := wayu.list_backups_for_file(target)
	defer wayu.free_backup_infos(b)
	testing.expect_value(t, len(b), wayu.BACKUP_KEEP_COUNT)

	// By file name (the oldest kept: "b"), and a bad selector fails without writing.
	last := b[len(b) - 1]
	_ = os.write_entire_file(target, transmute([]byte)string("e\n"))
	testing.expect(
		t,
		wayu.restore_from_backup(
			target,
			last.backup_file[strings.last_index(last.backup_file, "/") + 1:],
		),
	)
	testing.expect_value(t, read(target), "b\n")
	testing.expect(t, !wayu.restore_from_backup(target, "99"), "out of range")
	testing.expect(t, !wayu.restore_from_backup(target, "nope"), "unknown file")
	// Decimal digits only: "0x1" / "+1" are not #1.
	testing.expect(t, !wayu.restore_from_backup(target, "0x1"), "hex index")
	testing.expect(t, !wayu.restore_from_backup(target, "+1"), "signed index")
	testing.expect_value(t, read(target), "b\n")
}

// OKAMI-273: repeated restores never exceed BACKUP_KEEP_COUNT, and neither
// the chosen backup nor the new pre-restore snapshot is pruned.
@(test)
test_restore_prunes_but_keeps_chosen :: proc(t: ^testing.T) {
	dir := test_tmp("wayu-test-restore-prune")
	original_data := wayu.wayu.data
	wayu.wayu.data = dir
	os.remove_all(dir)
	os.make_directory(dir)
	defer {wayu.wayu.data = original_data; os.remove_all(dir)}
	target := test_tmp("wayu-test-restore-prune-src")
	defer os.remove(target)

	for v in ([]string{"a\n", "b\n", "c\n", "d\n", "e\n"}) {
		_ = os.write_entire_file(target, transmute([]byte)v)
		p, ok := wayu.create_backup(target)
		if ok {
			delete(p)
		}
	}
	_ = os.write_entire_file(target, transmute([]byte)string("now\n"))

	// #5 is the oldest ("a"); restoring it must keep it.
	for _ in 0 ..< 3 {
		testing.expect(t, wayu.restore_from_backup(target, "5"))
	}
	b := wayu.list_backups_for_file(target)
	defer wayu.free_backup_infos(b)
	testing.expect_value(t, len(b), wayu.BACKUP_KEEP_COUNT)
	if len(b) == wayu.BACKUP_KEEP_COUNT {
		testing.expect(t, b[0].pre_restore, "newest is the snapshot just taken")
		oldest, err := os.read_entire_file(b[len(b) - 1].backup_file, context.temp_allocator)
		testing.expect(t, err == nil && string(oldest) == "a\n", "chosen backup kept")
	}
	d, err := os.read_entire_file(target, context.temp_allocator)
	testing.expect(t, err == nil && string(d) == "a\n", "restored a")
}

// OKAMI-273: a '.backup.' in a directory name doesn't disable backups, and
// files outside wayu's dirs keep separate histories per path.
@(test)
test_backup_key_and_backup_dir_names :: proc(t: ^testing.T) {
	dir := test_tmp("wayu-test-backup-key")
	original_data := wayu.wayu.data
	wayu.wayu.data = dir
	os.remove_all(dir)
	os.make_directory(dir)
	defer {wayu.wayu.data = original_data; os.remove_all(dir)}

	sub := test_tmp("wayu-test-backup-key-my.backup.d")
	os.make_directory(sub)
	defer os.remove_all(sub)
	f := fmt.tprintf("%s/.zshrc", sub)
	_ = os.write_entire_file(f, transmute([]byte)string("x\n"))
	p, ok := wayu.create_backup(f)
	testing.expect(t, ok && len(p) > 0, "backup made despite .backup. in the directory")
	if ok {
		delete(p)
	}

	own := wayu.backup_key(fmt.tprintf("%s/init.zsh", dir), context.temp_allocator)
	testing.expect_value(t, own, "init.zsh")
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) > 0 {
		testing.expect_value(
			t,
			wayu.backup_key(fmt.tprintf("%s/.zshrc", home), context.temp_allocator),
			".zshrc",
		)
		k := wayu.backup_key(fmt.tprintf("%s/.config/zsh/.zshrc", home), context.temp_allocator)
		testing.expect_value(t, k, ".config%zsh%.zshrc")
		testing.expect_value(
			t,
			wayu.backup_key_display(k, context.temp_allocator),
			"~/.config/zsh/.zshrc",
		)
	}
	abs := wayu.backup_key("/etc/zshrc", context.temp_allocator)
	testing.expect_value(t, abs, "%etc%zshrc")
	testing.expect_value(t, wayu.backup_key_display(abs, context.temp_allocator), "/etc/zshrc")
}

// OKAMI-305: wayu files are keyed by their path relative to the config/data
// dir, so <data>/functions/init.zsh and <data>/init.zsh, or
// <data>/functions/extra.zsh and <config>/extra.zsh, keep separate histories.
@(test)
test_backup_key_relative_to_wayu_dirs :: proc(t: ^testing.T) {
	data := test_tmp("wayu-test-backup-relkey-data")
	config := test_tmp("wayu-test-backup-relkey-config")
	orig_data, orig_config := wayu.wayu.data, wayu.wayu.config
	wayu.wayu.data, wayu.wayu.config = data, config
	for d in ([]string{data, config}) {
		os.remove_all(d)
		os.make_directory(d)
	}
	os.make_directory(fmt.tprintf("%s/functions", data))
	defer {
		wayu.wayu.data, wayu.wayu.config = orig_data, orig_config
		os.remove_all(data)
		os.remove_all(config)
	}

	fn_init := fmt.tprintf("%s/functions/init.zsh", data)
	fn_extra := fmt.tprintf("%s/functions/extra.zsh", data)
	top_init := fmt.tprintf("%s/init.zsh", data)
	cfg_extra := fmt.tprintf("%s/extra.zsh", config)

	k := wayu.backup_key(fn_init, context.temp_allocator)
	testing.expect_value(t, k, "@functions%init.zsh")
	testing.expect_value(
		t,
		wayu.backup_key_display(k, context.temp_allocator),
		"functions/init.zsh",
	)
	testing.expect_value(t, wayu.backup_key(top_init, context.temp_allocator), "init.zsh")
	testing.expect_value(t, wayu.backup_key(cfg_extra, context.temp_allocator), "extra.zsh")

	for f in ([]string{fn_init, fn_extra, top_init, cfg_extra}) {
		_ = os.write_entire_file(f, transmute([]byte)string("x\n"))
		p, ok := wayu.create_backup(f)
		testing.expect(t, ok, f)
		if ok {
			delete(p)
		}
	}
	for f in ([]string{fn_init, fn_extra, top_init, cfg_extra}) {
		b := wayu.list_backups_for_file(f)
		testing.expectf(t, len(b) == 1, "%s: %d backups, want 1", f, len(b))
		wayu.free_backup_infos(b)
	}
}

// Security audit: the backup dir is tightened to 0700, symlinks planted in
// backup/ are never listed (so never restored or pruned through), and
// dropping the secrets.json copies never empties a symlinked dir's target.
@(test)
test_backup_dir_symlinks_and_mode :: proc(t: ^testing.T) {
	root := test_tmp("wayu-test-backup-sec")
	os.remove_all(root)
	original_data := wayu.wayu.data
	wayu.wayu.data = root
	defer {wayu.wayu.data = original_data; os.remove_all(root)}
	os.make_directory(root)
	bdir := strings.concatenate({root, "/backup"}, context.temp_allocator)
	os.make_directory(
		bdir,
		{
			.Read_User,
			.Write_User,
			.Execute_User,
			.Read_Group,
			.Execute_Group,
			.Read_Other,
			.Execute_Other,
		},
	)
	os.chmod(
		bdir,
		{
			.Read_User,
			.Write_User,
			.Execute_User,
			.Read_Group,
			.Execute_Group,
			.Read_Other,
			.Execute_Other,
		},
	)

	src := strings.concatenate({root, "/source.txt"}, context.temp_allocator)
	_ = os.write_entire_file(src, transmute([]byte)string("data\n"))
	path, ok := wayu.create_backup(src)
	defer if ok do delete(path)
	testing.expect(t, ok, "backup should be created")
	fi, serr := os.stat(bdir, context.temp_allocator)
	testing.expect(
		t,
		serr == nil && fi.mode & ~os.Permissions{.Read_User, .Write_User, .Execute_User} == {},
		"backup dir must be tightened to 0700",
	)

	// A symlink named like a backup of the same key, pointing outside.
	target := strings.concatenate({root, "/outside.txt"}, context.temp_allocator)
	_ = os.write_entire_file(target, transmute([]byte)string("not a backup\n"))
	key := wayu.backup_key(src)
	defer delete(key)
	link := fmt.tprintf("%s/%s.backup.2099-01-01_00-00-00.000000", bdir, key)
	os.symlink(target, link)
	infos := wayu.list_backups_for_file(src)
	for info in infos {
		testing.expectf(t, info.backup_file != link, "symlink listed as a backup: %s", link)
		delete(info.original_file)
		delete(info.backup_file)
	}
	testing.expect_value(t, len(infos), 1)
	delete(infos)

	// backup/secrets as a symlink to a dir: only the link goes.
	victim := strings.concatenate({root, "/victim"}, context.temp_allocator)
	os.make_directory(victim)
	vfile := strings.concatenate({victim, "/keep.txt"}, context.temp_allocator)
	_ = os.write_entire_file(vfile, transmute([]byte)string("keep\n"))
	os.symlink(victim, wayu.backup_secrets_dir())
	wayu.backup_drop_secrets_companions()
	testing.expect(t, os.exists(vfile), "the symlink target's files must survive")
	testing.expect(t, !os.exists(wayu.backup_secrets_dir()), "the symlink itself is removed")
}

// Backups `file` has.
@(private = "file")
backup_count :: proc(file: string) -> int {
	b := wayu.list_backups_for_file(file)
	defer wayu.free_backup_infos(b)

	return len(b)
}

// Contents of a file, "" when it cannot be read (temp-allocated).
@(private = "file")
file_text :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	return string(data) if err == nil else ""
}

@(private = "file")
put_text :: proc(path: string, text: string) {
	_ = os.write_entire_file(path, transmute([]byte)text)
}

// What a separate wayu command does before it writes `file`.
@(private = "file")
backup_as_new_command :: proc(file: string) -> bool {
	wayu.backup_run_reset()
	return wayu.create_backup_cli(file)
}

// A command that changes nothing must not push older restore points out.
@(test)
test_backup_cli_skips_a_repeated_state :: proc(t: ^testing.T) {
	dir := test_tmp("wayu-test-backup-repeat")
	original_data := wayu.wayu.data
	wayu.wayu.data = dir
	os.remove_all(dir)
	os.make_directory(dir)
	defer {wayu.wayu.data = original_data; os.remove_all(dir)}

	defer wayu.backup_run_reset()

	target := fmt.tprintf("%s/file.txt", dir)

	put_text(target, "v0\n")
	testing.expect(t, backup_as_new_command(target))
	testing.expect_value(t, backup_count(target), 1)
	testing.expect(t, backup_as_new_command(target))
	testing.expect_value(t, backup_count(target), 1)

	put_text(target, "v1\n")
	testing.expect(t, backup_as_new_command(target))
	testing.expect_value(t, backup_count(target), 2)

	// Back to v0: only the newest backup (v1) counts.
	put_text(target, "v0\n")
	testing.expect(t, backup_as_new_command(target))
	testing.expect_value(t, backup_count(target), 3)
	testing.expect(t, backup_as_new_command(target))
	testing.expect_value(t, backup_count(target), 3)
}

// Backups stamped later than now (the clock was set back, or the data dir
// came from another machine) must not get the new backup pruned at once.
@(test)
test_new_backup_survives_later_stamps :: proc(t: ^testing.T) {
	dir := test_tmp("wayu-test-backup-later")
	original_data := wayu.wayu.data
	wayu.wayu.data = dir
	os.remove_all(dir)
	os.make_directory(dir)
	defer {wayu.wayu.data = original_data; os.remove_all(dir)}

	defer wayu.backup_run_reset()

	target := fmt.tprintf("%s/file.txt", dir)

	// Learn the name up to and including ".backup.".
	put_text(target, "probe\n")
	probe, ok := wayu.create_backup(target)
	testing.expect(t, ok, "probe backup")
	if !ok {
		return
	}
	defer delete(probe)

	MARK :: ".backup."
	prefix := probe[:strings.last_index(probe, MARK) + len(MARK)]
	os.remove(probe)

	planted: [5]string
	for &p, i in planted {
		p = fmt.tprintf("%s2031-01-0%d_00-00-00.000000", prefix, i + 1)
		put_text(p, fmt.tprintf("p%d\n", i + 1))
	}
	latest, _, stamp_ok := wayu.parse_backup_suffix("2031-01-05_00-00-00.000000")
	testing.expect(t, stamp_ok)

	put_text(target, "live\n")
	testing.expect(t, backup_as_new_command(target))

	b := wayu.list_backups_for_file(target)
	defer wayu.free_backup_infos(b)

	testing.expect_value(t, len(b), 5)
	if len(b) > 0 {
		testing.expect_value(t, file_text(b[0].backup_file), "live\n")
		testing.expect(
			t,
			time.diff(latest, b[0].timestamp) > 0,
			"stamped after every existing backup",
		)
	}
	testing.expect(t, !os.exists(planted[0]), "the oldest backup is pruned")
	for p in planted[1:] {
		testing.expectf(t, os.exists(p), "%s must be kept", p)
	}
}

@(test)
test_restore_of_identical_backup_does_nothing :: proc(t: ^testing.T) {
	dir := test_tmp("wayu-test-restore-same")
	original_data := wayu.wayu.data
	wayu.wayu.data = dir
	os.remove_all(dir)
	os.make_directory(dir)
	defer {wayu.wayu.data = original_data; os.remove_all(dir)}

	target := fmt.tprintf("%s/file.txt", dir)
	for v in ([]string{"a\n", "b\n"}) {
		put_text(target, v)
		p, ok := wayu.create_backup(target)
		testing.expect(t, ok)
		delete(p)
	}

	testing.expect(t, wayu.restore_from_backup(target))
	testing.expect_value(t, file_text(target), "b\n")

	b := wayu.list_backups_for_file(target)
	defer wayu.free_backup_infos(b)

	testing.expect_value(t, len(b), 2)
	for info in b {
		testing.expect(t, !info.pre_restore, "no snapshot is taken")
	}
}

@(test)
test_restore_snapshot_only_for_a_new_state :: proc(t: ^testing.T) {
	dir := test_tmp("wayu-test-restore-snapshot")
	original_data := wayu.wayu.data
	wayu.wayu.data = dir
	os.remove_all(dir)
	os.make_directory(dir)
	defer {wayu.wayu.data = original_data; os.remove_all(dir)}

	target := fmt.tprintf("%s/file.txt", dir)
	for v in ([]string{"a\n", "b\n"}) {
		put_text(target, v)
		p, ok := wayu.create_backup(target)
		testing.expect(t, ok)
		delete(p)
	}

	// The newest backup already holds b: no snapshot.
	testing.expect(t, wayu.restore_from_backup(target, "2"))
	testing.expect_value(t, file_text(target), "a\n")
	testing.expect_value(t, backup_count(target), 2)

	// It does not hold a: snapshot first.
	testing.expect(t, wayu.restore_from_backup(target, "1"))
	testing.expect_value(t, file_text(target), "b\n")

	b := wayu.list_backups_for_file(target)
	defer wayu.free_backup_infos(b)

	testing.expect_value(t, len(b), 3)
	if len(b) > 0 {
		testing.expect(t, b[0].pre_restore, "the newest is the snapshot")
		testing.expect_value(t, file_text(b[0].backup_file), "a\n")
	}
}

// plugins.json gets new check times on every plugin command: they alone are
// not a new state. The rule is for that file only.
@(test)
test_backup_ignores_plugin_bookkeeping :: proc(t: ^testing.T) {
	SAMPLE :: `{
  "version": "1.0",
  "last_updated": "2026-01-01T00:00:00Z",
  "plugins": [
    {
      "name": "p",
      "git": {
        "commit": "aaaaaaa",
        "last_checked": "2026-01-01T00:00:00Z",
        "remote_commit": "aaaaaaa"
      }
    }
  ]
}
`

	dir := test_tmp("wayu-test-backup-plugins")
	original_data := wayu.wayu.data
	wayu.wayu.data = dir
	os.remove_all(dir)
	os.make_directory(dir)
	defer {wayu.wayu.data = original_data; os.remove_all(dir)}

	defer wayu.backup_run_reset()

	checked, _ := strings.replace_all(
		SAMPLE,
		"2026-01-01T00:00:00Z",
		"2026-02-02T00:00:00Z",
		context.temp_allocator,
	)
	checked, _ = strings.replace_all(
		checked,
		`"remote_commit": "aaaaaaa"`,
		`"remote_commit": "ccccccc"`,
		context.temp_allocator,
	)
	updated, _ := strings.replace_all(
		checked,
		`"commit": "aaaaaaa"`,
		`"commit": "bbbbbbb"`,
		context.temp_allocator,
	)

	Case :: struct {
		name: string,
		want: [3]int,
	}

	for c in ([]Case{{"plugins.json", {1, 1, 2}}, {"other.json", {1, 2, 3}}}) {
		file := fmt.tprintf("%s/%s", dir, c.name)
		for text, i in ([]string{SAMPLE, checked, updated}) {
			put_text(file, text)
			testing.expect(t, backup_as_new_command(file))
			n := backup_count(file)
			testing.expectf(t, n == c.want[i], "%s step %d: %d backups", c.name, i + 1, n)
		}
	}
}

// entries.json and secrets.json are one state: a new secrets.json alone is a
// new restore point.
@(test)
test_backup_of_entries_counts_the_secrets_copy :: proc(t: ^testing.T) {
	dir := test_tmp("wayu-test-backup-entries-secrets")
	original_data := wayu.wayu.data
	wayu.wayu.data = dir
	os.remove_all(dir)
	os.make_directory(dir)
	defer {wayu.wayu.data = original_data; os.remove_all(dir)}

	defer wayu.backup_run_reset()

	entries := wayu.entries_file_path()
	secrets := fmt.tprintf("%s/secrets.json", dir)
	put_text(entries, `{"version":1,"paths":[],"aliases":[],"env":[]}` + "\n")
	put_text(secrets, "s1")

	testing.expect(t, backup_as_new_command(entries))
	testing.expect_value(t, backup_count(entries), 1)
	testing.expect(t, backup_as_new_command(entries))
	testing.expect_value(t, backup_count(entries), 1)

	expect_companions :: proc(t: ^testing.T, entries: string, want: []string) {
		b := wayu.list_backups_for_file(entries)
		defer wayu.free_backup_infos(b)

		testing.expect_value(t, len(b), len(want))
		if len(b) != len(want) {
			return
		}
		for info, i in b {
			companion := wayu.backup_secrets_companion(info.backup_file)
			testing.expect(t, os.exists(companion), "companion exists")
			testing.expect_value(t, file_text(companion), want[i])
		}
	}

	put_text(secrets, "s2")
	testing.expect(t, backup_as_new_command(entries))
	expect_companions(t, entries, {"s2", "s1"})

	os.remove(secrets)
	testing.expect(t, backup_as_new_command(entries))
	expect_companions(t, entries, {"", "s2", "s1"})
}
