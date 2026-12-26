package integration

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// echo, printf, true, false, pwd, test and [ run inside the native shell.
// Their output and status match bash's builtins.
@(test)
native_utility_builtins :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	write_fixture(t, fmt.tprintf("%s/file", cli.home), "x")
	write_fixture(t, fmt.tprintf("%s/empty", cli.home), "")

	Case :: struct {
		script, out: string,
	}
	cases := []Case {
		{`echo hi there`, "hi there\n"},
		{`echo -n no newline`, "no newline"},
		{`echo -e 'a\tb'`, "a\tb\n"},
		{`echo -ne 'x\cdropped'`, "x"},
		{`echo -- -n; echo -nx`, "-- -n\n-nx\n"},
		{`echo '\t'`, "\\t\n"},
		{`printf '%s-%s\n' a b c d`, "a-b\nc-d\n"},
		{`printf '%d %o %x %X %u\n' -7 8 255 255 3`, "-7 10 ff FF 3\n"},
		{`printf '%5s|%-5s|%.2s\n' ab cd efgh`, "   ab|cd   |ef\n"},
		{`printf '%05d|%+d|% d|%.3d|%#x\n' 42 42 42 7 255`, "00042|+42| 42|007|0xff\n"},
		{`printf '%c|%b|\101\n' hello 'a\tb'`, "h|a\tb|A\n"},
		{`printf '%d %d\n' 0x1f "'A"`, "31 65\n"},
		{`printf '%*d|%%\n' 4 7`, "   7|%\n"},
		// A conversion the builtin doesn't implement runs the printf utility.
		{`printf '%.2f\n' 3.14159`, "3.14\n"},
		{`true && echo t; false || echo f`, "t\nf\n"},
		{`test -f "$HOME/file" && test -d "$HOME" && echo files`, "files\n"},
		{`test -s "$HOME/empty" || test -e "$HOME/none" || echo missing`, "missing\n"},
		{`[ -z "" ] && [ -n x ] && [ a = a ] && [ a != b ] && echo strings`, "strings\n"},
		{`[ 3 -lt 10 ] && [ 10 -ge 10 ] && [ " 5 " -eq 5 ] && echo integers`, "integers\n"},
		{
			`[ -f "$HOME/file" -a ! -d "$HOME/file" ] && [ x = y -o y = y ] && echo logic`,
			"logic\n",
		},
		{`[ \( a = a \) ] && [ ! \( a = b \) ] && echo parens`, "parens\n"},
		{`[ ] || echo empty; [ abc \< abd ] && echo less`, "empty\nless\n"},
		{
			`cd "$HOME" && pwd`,
			fmt.tprintf(
				"%s\n",
				os.get_absolute_path(cli.home, context.temp_allocator) or_else cli.home,
			),
		},
	}
	for c in cases {
		out, err, status := cli_streams(t, cli, "-c", c.script)
		testing.expectf(
			t,
			status == 0 && out == c.out,
			"%s: status %d, out %q, err %q; want %q",
			c.script,
			status,
			out,
			err,
			c.out,
		)
	}

	// Errors: test exits 2 with a message, like bash.
	out, err, status := cli_streams(t, cli, "-c", `[ x -eq 1 ] || echo "status $?"`)
	testing.expect_value(t, out, "status 2\n")
	testing.expect(t, strings.contains(err, "integer expression expected"))
	out, err, status = cli_streams(t, cli, "-c", `[ a = a || echo "status $?"`)
	testing.expect_value(t, out, "status 2\n")
	testing.expect(t, strings.contains(err, "missing ']'"))
	out, err, status = cli_streams(t, cli, "-c", `printf '%d\n' abc || echo "status $?"`)
	testing.expect_value(t, out, "0\nstatus 1\n")
	testing.expect(t, strings.contains(err, "invalid number"))
	_ = status

	// A closed reader is a write error in the shell process, not a signal
	// that ends it, so || and defer still run.
	sh_cli := cli
	sh_cli.binary = "/bin/sh"
	_, broken, _ := cli_streams(
		t,
		sh_cli,
		"-c",
		`"$1" -c 'defer echo cleanup >&2; sleep 0.2; echo x || echo "recovered $?" >&2' | true`,
		"sh",
		cli.binary,
	)
	testing.expectf(
		t,
		strings.contains(broken, "write error") &&
		strings.contains(broken, "recovered 1") &&
		strings.contains(broken, "cleanup"),
		"broken pipe: %q",
		broken,
	)

	// A huge field goes to the printf program instead of being built in memory.
	out, _, status = cli_streams(t, cli, "-c", `printf '[%*s]' 100000 x`)
	testing.expect_value(t, status, 0)
	testing.expect_value(t, len(out), 100002)

	// They are builtins, and a managed function with the same name wins.
	testing.expect_value(t, checked_cli(t, cli, "-c", `type echo`), "echo is a shell builtin\n")
	dir := fmt.tprintf("%s/.local/share/wayu/functions", cli.home)
	testing.expect_value(t, os.make_directory_all(dir), nil)
	write_fixture(t, fmt.tprintf("%s/echo.zsh", dir), "echo() { print -r -- \"managed $*\"; }\n")
	sh := cli
	sh.binary = "/bin/sh"
	if _, code := run_cli(t, sh, "-c", `command -v zsh`); code == 0 {
		testing.expect_value(t, checked_cli(t, cli, "-c", `echo hi`), "managed hi\n")
	}
}

// Bash versions disagree on these conversions. Pin Wayu's results directly
// without asking the reference shell to print two gigabytes of padding.
@(test)
native_printf_boundaries :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	testing.expect_value(t, checked_cli(t, cli, "-c", `printf '[%c]' ""`), "[]")
	out, err, code := cli_streams(t, cli, "-c", `printf '%d' 12abc`)
	testing.expect_value(t, code, 1)
	testing.expect_value(t, out, "12")
	testing.expect(t, strings.contains(err, "invalid number"))

	out, err, code = cli_streams(t, cli, "-c", `printf '[%*d]' 2147483648 42`)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, out, "[]")
	testing.expect(t, strings.contains(err, "field width out of range"))

	// The system utility decides how to handle oversized literal fields.
	// Check the actual delegation, including the operand and exit status.
	utility := fmt.tprintf("%s/printf", cli.home)
	write_fixture(t, utility, "#!/bin/sh\nprintf '%s\\n' \"$@\"\nexit 37\n")
	testing.expect_value(t, os.chmod(utility, {.Read_User, .Execute_User}), nil)
	set_cli_env(&cli, "PATH", cli.home)
	for field in ([]string{"%99999999999d", "%.99999999999s"}) {
		out, err, code = cli_streams(t, cli, "-c", fmt.tprintf("printf '%s' 1", field))
		testing.expect_value(t, code, 37)
		testing.expect_value(t, out, fmt.tprintf("%s\n1\n", field))
		testing.expect(t, strings.contains(err, "printf exited with status 37"))
	}
}

@(test)
native_strict_numbers_and_environment :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	// Intel macOS Bash raises SIGFPE for both expressions. Wayu rejects the
	// overflowing quotient, but the remainder is representable.
	quotient := `x=-9223372036854775807; echo $(( (x - 1) / -1 )) || echo "rc=$?"`
	remainder := `x=-9223372036854775807; echo $(( (x - 1) % -1 )) || echo "rc=$?"`
	testing.expect_value(t, checked_cli(t, cli, "-c", quotient), "rc=1\n")
	testing.expect_value(t, checked_cli(t, cli, "-c", remainder), "0\n")

	set_cli_env(&cli, "PWD", "/not-the-current-directory")
	out := checked_cli(t, cli, "-c", `test "$PWD" = "$(pwd -P)" && echo valid`)
	testing.expect_value(t, out, "valid\n")
	for script in ([]string {
			"exit 1_0",
			"exit 0x10",
			"f() { return 0x10; }; f",
			"exit +-3",
			"exit 9223372036854775808",
		}) {
		expect_exit(t, cli, 64, "-c", script)
	}

	expect_exit(t, cli, 2, "-c", "test 1_0 -eq 10")
	expect_exit(t, cli, 2, "-c", "test -t 0x1")

	// These status and read semantics vary across the reference shells.
	// Pin Wayu directly so upgrading Bash cannot change the expectation.
	expect_exit(t, cli, 2, "-c", "[ -t abc ]")
	expect_exit(t, cli, 2, "-c", "echo e |& cat")
	expect_exit(t, cli, 127, "-c", "PATH=; wayu_no_such_external")
	recovered, diagnostic, code := cli_streams(t, cli, "-c", `. "$HOME/nope.sh" || echo "$?"`)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, recovered, "1\n")
	testing.expect(t, strings.contains(diagnostic, "cannot read"))
	write_fixture(t, fmt.tprintf("%s/binary", cli.home), "a\x00b\n")
	testing.expect_value(
		t,
		checked_cli(t, cli, "-c", `read -r x < "$HOME/binary"; echo "$x"`),
		"ab\n",
	)

	expect_exit(t, cli, 1, "-c", `printf "%5"`)
	expect_exit(t, cli, 1, "-c", `printf "%5-d" 42`)
	numbers, err, rc := cli_streams(
		t,
		cli,
		"-c",
		`printf -- "-%d %d %u" 99999999999999999999 -9223372036854775808 18446744073709551615`,
	)
	testing.expect_value(t, rc, 0)
	testing.expect_value(
		t,
		numbers,
		"-9223372036854775807 -9223372036854775808 18446744073709551615",
	)
	testing.expect(t, strings.contains(err, "out of range"))

	checked_cli(t, cli, "init", "--shell", "zsh")
	checked_cli(t, cli, "path", "add", cli.home)
	set_cli_env(&cli, "PATH", "")
	testing.expect_value(
		t,
		checked_cli(t, cli, "-c", `echo "$PATH"`),
		fmt.tprintf("%s\n", cli.home),
	)
}

@(test)
native_expands_constants :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	checked_cli(t, cli, "init", "--shell", "zsh")
	checked_cli(t, cli, "const", "add", "BASE", "~/one two")
	checked_cli(t, cli, "const", "add", "CHILD", `${BASE}/$HOME:${MISSING:-${BASE}}`)
	checked_cli(
		t,
		cli,
		"const",
		"add",
		"STATIC",
		`${MISSING:-$(touch $HOME/ran)} ${MISSING:=bad} $1 $$`,
	)
	checked_cli(t, cli, "const", "add", "UNICODE", "λx")
	checked_cli(t, cli, "const", "add", "COUNT", `${#UNICODE}${UNICODE:+set}${MISSING+set}`)
	out := checked_cli(
		t,
		cli,
		"-c",
		`echo "$CHILD"; echo "$STATIC"; echo "$COUNT"; test ! -e "$HOME/ran"`,
	)
	testing.expect_value(
		t,
		out,
		fmt.tprintf(
			"%s/one two/%s:%s/one two\n$(touch %s/ran) %s $1 $$\n2set\n",
			cli.home,
			cli.home,
			cli.home,
			cli.home,
			`${MISSING:=bad}`,
		),
	)
}

@(test)
native_reload_constant_dependencies :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	checked_cli(t, cli, "const", "add", "RELOAD_BASE", "seed")
	checked_cli(t, cli, "const", "add", "RELOAD_PARENT", "${RELOAD_BASE:-fallback}")
	checked_cli(t, cli, "const", "add", "RELOAD_LEAF", "$RELOAD_PARENT/bin")
	script := `echo "$RELOAD_LEAF"
"$W" const rm RELOAD_BASE > /dev/null
echo "$RELOAD_LEAF"
RELOAD_PARENT=local
"$W" const rm RELOAD_PARENT > /dev/null
echo "$RELOAD_PARENT:$RELOAD_LEAF"
`
	sh := cli
	sh.binary = "/bin/sh"
	out := checked_cli(t, sh, "-c", `printf '%s' "$2" | W="$1" "$1" -s`, "sh", cli.binary, script)
	testing.expect_value(t, out, "seed/bin\nfallback/bin\nlocal:local/bin\n")
}

// A reload replays the same ordered inputs. Only earlier assignments and
// genuine session overrides can change what the next entry sees.
@(test)
native_reload_replays_inputs :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	set_cli_env(&cli, "REPLAY_ROOT", "/seed")
	set_cli_env(&cli, "REPLAY_EMPTY", "")
	checked_cli(t, cli, "const", "add", "REPLAY_ROOT", "$REPLAY_ROOT/bin")
	checked_cli(t, cli, "const", "add", "REPLAY_SELF", "${REPLAY_SELF:-base}/lib")
	checked_cli(t, cli, "const", "add", "REPLAY_FIRST", "${REPLAY_LAST:-${REPLAY_ROOT}}")
	checked_cli(t, cli, "const", "add", "REPLAY_SET", "${REPLAY_EMPTY+set}")
	checked_cli(t, cli, "const", "add", "REPLAY_EMPTY", "${REPLAY_EMPTY-absent}x")
	checked_cli(t, cli, "const", "add", "REPLAY_LAST", "later")

	probe := `echo "$REPLAY_ROOT:$REPLAY_SELF:$REPLAY_FIRST:$REPLAY_SET:$REPLAY_EMPTY:$REPLAY_LAST"`
	script := fmt.tprintf(
		"%s\nreload\n%s\n\"$W\" alias add unrelated true >/dev/null\n%s\n",
		probe,
		probe,
		probe,
	)
	sh := cli
	sh.binary = "/bin/sh"
	out := checked_cli(t, sh, "-c", `printf '%s' "$2" | W="$1" "$1" -s`, "sh", cli.binary, script)
	line :: "/seed/bin:base/lib:/seed/bin:set:x:later\n"
	testing.expect_value(t, out, line + line + line)

	// A real change to a later binding must still be visible. Only the
	// previous managed value is excluded from the next expansion.
	override := `REPLAY_LAST=local
reload
echo "$REPLAY_FIRST:$REPLAY_LAST"
"$W" alias add next_change true > /dev/null
echo "$REPLAY_FIRST:$REPLAY_LAST"
unset REPLAY_LAST
reload
echo "$REPLAY_FIRST:$REPLAY_LAST"
`
	out = checked_cli(t, sh, "-c", `printf '%s' "$2" | W="$1" "$1" -s`, "sh", cli.binary, override)
	testing.expect_value(t, out, "local:local\nlocal:local\n/seed/bin:\n")
}
