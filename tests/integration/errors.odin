package integration

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(test)
errors :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)
	missing := fmt.tprintf("%s/nonexistent", cli.home)
	out, status := run_cli(t, cli, "completions", "add", "test", missing)
	testing.expect_value(t, status, 66)
	testing.expectf(
		t,
		strings.contains(out, "File not found") && strings.contains(out, missing),
		"%s",
		out,
	)

	if posix.geteuid() == 0 {
		fmt.eprintln("SKIP errors: root can read a mode-000 completion file")
	} else {
		locked := fmt.tprintf("%s/locked", cli.home)
		write_fixture(t, locked, "test content")
		if err := os.chmod(locked, {}); err != nil {
			testing.fail_now(t, fmt.tprintf("chmod: %v", err))
		}

		out, status = run_cli(t, cli, "completions", "add", "test", locked)
		testing.expect_value(t, status, 74)
		testing.expectf(t, has_any(out, "Permission denied", "Failed to read"), "%s", out)
	}

	out, status = run_cli(t, cli, "path", "list")
	testing.expect_value(t, status, 78)
	testing.expectf(t, has_any(out, "not initialized", "wayu init"), "%s", out)
	out, status = run_cli(t, cli, "path", "add", missing)
	testing.expect_value(t, status, 66)
	testing.expectf(
		t,
		has_any(out, "does not exist", "Directory not found", "Could not resolve absolute path"),
		"%s",
		out,
	)
	out, status = run_cli(t, cli, "alias", "add", "bad;name", "command")
	testing.expect_value(t, status, 65)
	testing.expectf(t, has_any(out, "Invalid", "contains invalid character"), "%s", out)
	out, status = run_cli(t, cli, "completions", "rm", "nonexistent")
	testing.expect_value(t, status, 66)
	testing.expectf(t, has_any(out, "wayu completions list", "to see available"), "%s", out)
	out, status = run_cli(t, cli, "alias", "list")
	testing.expect_value(t, status, 78)
	testing.expectf(t, has_any(out, "wayu init", "initialize"), "%s", out)

	out, status = run_cli(t, cli, "alias", "add", "if", "cmd")
	testing.expect_value(t, status, 65)
	testing.expectf(t, strings.contains(out, "reserved"), "%s", out)
}
