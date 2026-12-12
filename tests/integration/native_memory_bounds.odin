package integration

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Limits that keep a native session's memory bounded by what one command
// needs, not by how long a script runs or how its configuration nests.
@(test)
native_memory_bounds :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)
	_ = checked_cli(t, cli, "init", "--shell", "zsh")

	// Aliases that each run the previous one twice double with every level.
	// A line whose aliases expand past the limit is refused, not run.
	_ = checked_cli(t, cli, "alias", "add", "a0", "echo x; echo x")
	for i in 1 ..= 16 {
		_ = checked_cli(
			t,
			cli,
			"alias",
			"add",
			fmt.tprintf("a%d", i),
			fmt.tprintf("a%d; a%d", i - 1, i - 1),
		)
	}
	out, err, status := cli_streams(t, cli, "-c", "a4")
	testing.expect_value(t, status, 0)
	testing.expect_value(t, strings.count(out, "x\n"), 32)
	out, err, status = cli_streams(t, cli, "-c", "a16")
	testing.expect_value(t, status, 2)
	testing.expect_value(t, out, "")
	testing.expect(t, strings.contains(err, "aliases expand to more than"))

	// for and top-level commands release their memory per iteration and per
	// command; the values they store survive that.
	out = checked_cli(
		t,
		cli,
		"-c",
		`n=0
for i in 1 2 3; do x="v$i"; n=$((n + i)); done
f() { y="from-f"; }
f
defer echo deferred
echo "$x $n $y"`,
	)
	testing.expect_value(t, out, "v3 6 from-f\ndeferred\n")

	// Background jobs a script starts are collected as it goes, and at most
	// NATIVE_ACTIVE_JOB_LIMIT run at once: here they finish, so all start.
	out = checked_cli(
		t,
		cli,
		"-c",
		"for i in $(seq 1 50); do /usr/bin/true & done; wait; echo started",
	)
	testing.expect_value(t, out, "started\n")

	// read stops after 16 MiB of input without a newline (/dev/zero used to
	// spin forever), and defer refuses past 10,000 pending commands.
	out, err, status = cli_streams(t, cli, "-c", "read x </dev/zero || echo $?")
	testing.expect_value(t, out, "1\n")
	testing.expect(t, strings.contains(err, "read: line longer than 16 MiB"))
	out, err, status = cli_streams(
		t,
		cli,
		"-c",
		"i=0; while [ $i -lt 10001 ]; do defer true || break; i=$((i + 1)); done; echo $i",
	)
	testing.expect_value(t, out, "10000\n")
	testing.expect(t, strings.contains(err, "more than 10000 deferred commands"))

	// A FIFO named entries.json used to block every command and the login
	// shell; now it is refused at once, and the native shell still starts.
	entries := fmt.tprintf("%s/.local/share/wayu/entries.json", cli.home)
	testing.expect_value(t, os.remove(entries), nil)
	testing.expect_value(
		t,
		posix.mkfifo(fmt.ctprintf("%s", entries), {.IRUSR, .IWUSR}),
		posix.result.OK,
	)
	out, err, status = cli_streams(t, cli, "alias", "list")
	testing.expect_value(t, status, 78)
	testing.expect(t, strings.contains(err, "not a regular file"))
	out, err, status = cli_streams(t, cli, "-c", "echo still-runs")
	testing.expect_value(t, status, 0)
	testing.expect_value(t, out, "still-runs\n")
}
