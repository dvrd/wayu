package integration

import wayu "../../src"
import "core:c"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(test)
native_management_commands :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	// No Wayu in PATH. Direct management commands must run this binary.
	cli.env = {
		fmt.tprintf("HOME=%s", cli.home),
		"SHELL=/bin/zsh",
		"NO_COLOR=1",
		"PATH=/usr/bin:/bin",
		"EXTERNAL_ONLY=not-a-managed-value",
	}

	checked_cli(t, cli, "-c", "init --shell zsh")
	checked_cli(t, cli, "-c", "const add EXAMPLE 'two words'")
	testing.expect_value(t, checked_cli(t, cli, "-c", "env get EXAMPLE"), "two words\n")
	table := checked_cli(t, cli, "-c", "const")
	testing.expect(t, strings.contains(table, "EXAMPLE") && strings.contains(table, "two words"))
	testing.expect(t, !strings.contains(table, "EXTERNAL_ONLY"))
	testing.expect_value(t, checked_cli(t, cli, "-c", "env"), table)
	testing.expect_value(t, checked_cli(t, cli, "-c", "constants"), table)
	testing.expect_value(
		t,
		checked_cli(t, cli, "-c", "env --json"),
		checked_cli(t, cli, "-c", "const list --json"),
	)
	testing.expect_value(
		t,
		checked_cli(
			t,
			cli,
			"-c",
			"const get EXAMPLE | tr a-z A-Z > \"$HOME/value\"; cat \"$HOME/value\"",
		),
		"TWO WORDS\n",
	)
	checked_cli(t, cli, "-c", "env remove EXAMPLE --yes")
	expect_exit(t, cli, 65, "-c", "const get EXAMPLE")
	expect_exit(t, cli, 64, "-c", "const list --unknown")
	testing.expect_value(t, checked_cli(t, cli, "-c", "version"), checked_cli(t, cli, "version"))

	names := make([dynamic]string, context.temp_allocator)
	for spec in wayu.WAYU_COMMAND_SPECS {
		if spec.command == .LOGIN {
			continue
		}

		append(&names, spec.names[0])
	}

	cmd := fmt.tprintf("command -v %s", strings.join(names[:], " ", context.temp_allocator))
	expected := fmt.tprintf("%s\n", strings.join(names[:], "\n", context.temp_allocator))
	testing.expect_value(t, checked_cli(t, cli, "-c", cmd), expected)
}

@(test)
native_management_collisions :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	set_cli_env(&cli, "PATH", "/usr/bin:/bin")
	checked_cli(t, cli, "init", "--shell", "zsh")
	testing.expect_value(
		t,
		checked_cli(t, cli, "-c", "env -i VALUE=isolated /usr/bin/printenv VALUE"),
		"isolated\n",
	)
	testing.expect_value(t, checked_cli(t, cli, "-c", "env VALUE=child printenv VALUE"), "child\n")
	testing.expect_value(
		t,
		checked_cli(t, cli, "-c", "export VALUE=parent; env printenv VALUE"),
		"parent\n",
	)
	testing.expect_value(
		t,
		checked_cli(t, cli, "-c", "list=parent; export list; printenv list"),
		"parent\n",
	)
	testing.expect_value(t, checked_cli(t, cli, "-c", "env ls -d /"), "/\n")
	for name in ([]string{"script", "watch", "build"}) {
		tool := fmt.tprintf("%s/%s", cli.home, name)
		write_fixture(t, tool, "#!/bin/sh\necho \"external $1\"\n")
		testing.expect_value(t, os.chmod(tool, {.Read_User, .Execute_User}), nil)
	}

	set_cli_env(
		&cli,
		"PATH",
		fmt.tprintf("%s:/usr/bin:/bin:%s", cli.home, filepath.dir(cli.binary)),
	)
	testing.expect_value(t, checked_cli(t, cli, "-c", "watch -n 2 date"), "external -n\n")
	testing.expect_value(t, checked_cli(t, cli, "-c", "script -q /dev/null"), "external -q\n")
	testing.expect_value(t, checked_cli(t, cli, "-c", "env -- build foo"), "external foo\n")
	testing.expect_value(
		t,
		checked_cli(t, cli, "-c", "warp help"),
		checked_cli(t, cli, "warp", "help"),
	)
	testing.expect_value(
		t,
		checked_cli(t, cli, "-c", "wayu warp help"),
		checked_cli(t, cli, "warp", "help"),
	)
	testing.expect_value(
		t,
		checked_cli(t, cli, "-c", "cd \"$HOME\"; touch found; find . -name found"),
		"./found\n",
	)
	testing.expect_value(t, checked_cli(t, cli, "-c", "const() { echo local; }; const"), "local\n")
	checked_cli(t, cli, "alias", "add", "env", "echo custom")
	testing.expect_value(t, checked_cli(t, cli, "-c", "env"), "custom\n")
	testing.expect_value(t, checked_cli(t, cli, "-c", "reload; echo ok"), "ok\n")
	testing.expect_value(
		t,
		checked_cli(t, cli, "-c", "act=list; function \"$act\""),
		checked_cli(t, cli, "function", "list"),
	)

	dir := fmt.tprintf("%s/alpha/project", cli.home)
	testing.expect_value(t, os.make_directory_all(dir), nil)
	expect_exit(t, cli, 0, "__warp_visit", dir)
	out := checked_cli(t, cli, "-c", "warp project && pwd")
	testing.expect(t, strings.has_suffix(strings.trim_space(out), "/alpha/project"))
}

@(test)
native_management_prompt :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	checked_cli(t, cli, "init", "--shell", "zsh")
	set_cli_env(&cli, "PATH", "/usr/bin:/bin")
	fd, pid := start_native_pty(t, cli)
	defer {
		posix.close(fd)
		posix.kill(pid, .SIGKILL)
		status: c.int
		for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	}

	expect_text(t, fd, "wayu> ")
	send(t, fd, "const ad\t DEMO_VALUE saved\r")
	expect_text(t, fd, "Constant added: DEMO_VALUE")
	expect_text(t, fd, "wayu> ")
	send(t, fd, "echo \"$DEMO_VALUE\"\r")
	expect_text(t, fd, "\x1b[?2004lsaved\r\n")
	expect_text(t, fd, "wayu> ")
	send(t, fd, "env ge\t DEMO_VALUE\r")
	expect_text(t, fd, "saved\r\n")
}
