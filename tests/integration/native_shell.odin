package integration

import wayu "../../src"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(test)
native_language_posix :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	cases := [?][2]string {
		{`f() { echo "${1:-def}"; }; f`, "def\n"},
		{`f() { echo "${1}"; }; f one`, "one\n"},
		{`E=; f() { echo "n=$#"; }; f $E`, "n=0\n"},
		{`E=; for x in $E; do echo "[$x]"; done`, ""},
		{`if false; then :; else echo "st=$?"; fi`, "st=1\n"},
		{`:; echo ok`, "ok\n"},
		{`f() { echo "${2:-none}" "${#}"; }; f a`, "none 1\n"},
		{`f() { echo "${@}"; }; f a b`, "a b\n"},
		{`f() { echo "${10}"; }; f 1 2 3 4 5 6 7 8 9 ten`, "ten\n"},
		{`E=; printf '[%s]' "$E"`, "[]"},
		{`if true; then echo y; else echo n; fi; echo "st=$?"`, "y\nst=0\n"},
		{`if false; then echo y; fi; echo "st=$?"`, "st=0\n"},
		{`while :; do break; done; echo out`, "out\n"},
		{`printf 'echo sourced\n' > "$HOME/s.wy"; . "$HOME/s.wy"`, "sourced\n"},
	}
	for c in cases {
		out := checked_cli(t, cli, "-c", c[0])
		testing.expect_value(t, out, c[1])
	}
}

@(test)
native_shell :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)
	file := fmt.tprintf("%s/output", cli.home)
	checked_cli(t, cli, "init", "--shell", "zsh")
	checked_cli(t, cli, "alias", "add", "shout", "tr a-z A-Z")
	checked_cli(t, cli, "const", "add", "EXAMPLE", "seed")
	checked_cli(t, cli, "path", "add", cli.home)
	code := `cd "$HOME"; export V=sample; printf '%s\n' "$V"'suffix' '$V' "$EXAMPLE" | shout > output; printf end >> output; cat < output`
	out := checked_cli(t, cli, "-c", code)
	testing.expect_value(t, out, "SAMPLESUFFIX\n$V\nSEED\nend")
	testing.expect_value(t, read_fixture(t, file), out)
	out = checked_cli(
		t,
		cli,
		"-c",
		`cd "$HOME"; sh -c 'echo out; echo err >&2' > both 2>&1; cat both`,
	)
	testing.expect_value(t, out, "out\nerr\n")
	stdout, stderr, rc := cli_streams(
		t,
		cli,
		"-c",
		`cd "$HOME"; cd missing 2> error || true; printf restored >&2; cat error`,
	)
	testing.expect_value(t, rc, 0)
	testing.expect(t, strings.contains(stdout, "cd: cannot enter missing"))
	testing.expect_value(t, stderr, "restored")
	env := checked_cli(t, cli, "-c", "printenv PATH")
	testing.expect(t, strings.has_prefix(env, fmt.tprintf("%s:", cli.home)))
	out = checked_cli(
		t,
		cli,
		"-c",
		`false && printf wrong; false || printf '%s\n' "$?"; true || printf wrong`,
	)
	testing.expect_value(t, out, "1\n")
	expect_exit(t, cli, 23, "-c", "exit 23; false")
	expect_exit(t, cli, 127, "-c", "wayu_missing_test_executable")
	expect_exit(t, cli, 2, "-c", "printf side-effect > \"$HOME/bad\"; printf |")
	expect_exit(t, cli, 2, "-c", `echo bad > "$HOME/bad"; if true; then echo missing-fi`)
	expect_exit(t, cli, 0, "-c", `if false; then printf wrong > "$HOME/bad"; fi`)
	testing.expect(t, !os.exists(fmt.tprintf("%s/bad", cli.home)))
	out = checked_cli(t, cli, "-c", "yes ok | head -n 100000 | wc -l")
	testing.expect_value(t, strings.trim_space(out), "100000")
	out = checked_cli(t, cli, "-c", "sleep 0.1 & jobs; fg")
	testing.expect(t, strings.contains(out, "Running sleep"))
}

@(test)
native_shell_entry_points :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	sh := cli
	sh.binary = "/bin/sh"
	out, err, status := cli_streams(
		t,
		sh,
		"-c",
		`printf '%s\n' 'export FIRST=hello' 'echo "$FIRST world"' 'exit 17' | "$1"`,
		"pipe-to-wayu",
		cli.binary,
	)
	testing.expect_value(t, status, 17)
	testing.expect_value(t, out, "hello world\n")
	testing.expect_value(t, err, "")

	expect_exit(t, cli, 64, "shell")
	expect_exit(t, cli, 64, "shell", "run", "exit 0")
	expect_exit(t, cli, 64, "-c")
	testing.expect_value(t, checked_cli(t, cli, "-c", ""), "")
}

@(test)
native_alias_sources :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	checked_cli(t, cli, "init", "--shell", "zsh")
	checked_cli(t, cli, "alias", "add", "shared", "echo managed")
	for dir in ([]string{"patterns/from_dir", "patterns/shared", "flat"}) {
		testing.expect_value(t, os.make_directory_all(fmt.tprintf("%s/%s", cli.home, dir)), nil)
	}

	for file in ([]string{"patterns/ignored_file", "flat/from_file", "flat/from_dir"}) {
		write_fixture(t, fmt.tprintf("%s/%s", cli.home, file), "")
	}

	write_fixture(
		t,
		fmt.tprintf("%s/.config/wayu/alias-sources.conf", cli.home),
		"dir ~/missing echo missing\ndir ~/patterns echo dir-{name}\ndir ~/flat echo file-{name}\n",
	)
	out := checked_cli(t, cli, "-c", "from_dir 'one two'; from_file; shared")
	testing.expect_value(t, out, "dir-from_dir one two\nfile-from_file\nmanaged\n")
	expect_exit(t, cli, 127, "-c", "ignored_file")
}

@(test)
native_managed_functions :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)
	dir := fmt.tprintf("%s/.local/share/wayu/functions", cli.home)
	testing.expect_value(t, os.make_directory_all(dir), nil)
	for shell in ([]string{"bash", "zsh", "fish"}) {
		sh := cli
		sh.binary = "/bin/sh"
		_, code := run_cli(t, sh, "-c", `command -v "$1"`, "which", shell)
		if code != 0 {
			fmt.eprintfln("SKIP native_managed_functions: %s is unavailable", shell)
			continue
		}
		name := fmt.tprintf("from_%s", shell)
		body := strings.concatenate(
			{name, `() { printf '<%s>\n' "$@" "$NATIVE_VALUE"; }`, "\n"},
			context.temp_allocator,
		)
		if shell == "fish" {
			body = fmt.tprintf(
				"function %s\n printf '<%%s>\\n' $argv \"$NATIVE_VALUE\"\nend\n",
				name,
			)
		}
		write_fixture(t, fmt.tprintf("%s/%s.%s", dir, name, shell), body)
		out := checked_cli(
			t,
			cli,
			"-c",
			fmt.tprintf(`export NATIVE_VALUE=shared; %s "one two" "it's three" ""`, name),
		)
		testing.expect_value(t, out, "<one two>\n<it's three>\n<>\n<shared>\n")
	}
}

@(test)
native_jump_tool_config :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)
	config := fmt.tprintf("%s/.config/wayu", cli.home)
	dest := fmt.tprintf("%s/project with spaces", cli.home)
	testing.expect_value(t, os.make_directory_all(config), nil)
	testing.expect_value(t, os.make_directory_all(dest), nil)
	bin := fmt.tprintf("%s/zoxide", cli.home)
	write_fixture(t, bin, "#!/bin/sh\ntouch \"$HOME/invoked-zoxide\"\nexit 42\n")
	testing.expect_value(t, os.chmod(bin, {.Read_User, .Write_User, .Execute_User}), nil)
	set_cli_env(&cli, "PATH", fmt.tprintf("%s:/usr/bin:/bin", cli.home))
	file := fmt.tprintf("%s/wayu.toml", config)
	write_fixture(t, file, "[tools]\nzoxide = { args = \"init zsh\" }\n")
	sh := cli
	sh.binary = "/bin/sh"
	home := strings.trim_space(checked_cli(t, sh, "-c", `cd "$HOME" && pwd -P`))
	physical_dest := fmt.tprintf("%s/project with spaces", home)
	checked_cli(t, cli, "__warp_visit", physical_dest)
	out := checked_cli(
		t,
		cli,
		"-c",
		`z; cd "$HOME/project with spaces"; z -; z project spaces; pwd; z -; pwd`,
	)
	testing.expect_value(t, out, fmt.tprintf("%s\n%s\n", physical_dest, home))
	expect_exit(t, cli, 1, "-c", "z missing")
	testing.expect(t, !os.exists(fmt.tprintf("%s/invoked-zoxide", cli.home)))
	write_fixture(t, file, "[tools]\nzoxide = { args = \"init zsh --cmd jump --hook none\" }\n")
	out = checked_cli(t, cli, "-c", "jump project spaces; pwd")
	testing.expect_value(t, out, fmt.tprintf("%s\n", physical_dest))
	expect_exit(t, cli, 127, "-c", "z")
}

@(test)
native_jump_without_zoxide :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)
	set_cli_env(&cli, "PATH", "/usr/bin:/bin")
	for dir in ([]string{"alpha/project", "beta/project"}) {
		testing.expect_value(t, os.make_directory_all(fmt.tprintf("%s/%s", cli.home, dir)), nil)
	}
	checked_cli(
		t,
		cli,
		"-c",
		`cd "$HOME/alpha/project"; cd "$HOME/beta/project"; cd "$HOME/alpha/project"; cd "$HOME"`,
	)
	path := fmt.tprintf("%s/.local/share/wayu/directories.json", cli.home)
	testing.expect(t, !os.exists(path), "noninteractive cd wrote the visit store")
	for dir in ([]string{"alpha", "beta", "alpha"}) {
		checked_cli(t, cli, "__warp_visit", fmt.tprintf("%s/%s/project", cli.home, dir))
	}

	before := read_fixture(t, path)
	out := checked_cli(t, cli, "-c", `z PROJECT && pwd; z beta proj && pwd`)
	testing.expect_value(t, read_fixture(t, path), before)
	lines := strings.split(strings.trim_space(out), "\n", context.temp_allocator)
	testing.expect_value(t, len(lines), 2)
	testing.expect(t, strings.has_suffix(lines[0], "/alpha/project"))
	testing.expect(t, strings.has_suffix(lines[1], "/beta/project"))
	expect_exit(t, cli, 1, "-c", "z absent-directory")

	// Earlier releases persisted integer counts and nanosecond timestamps.
	now := time.to_unix_nanoseconds(time.now())
	write_fixture(
		t,
		path,
		fmt.tprintf(
			`{{"%s/alpha/project":{{"count":40,"last_visit":1}},"%s/beta/project":{{"count":3,"last_visit":%d}}}}`,
			cli.home,
			cli.home,
			now,
		),
	)
	testing.expect(
		t,
		strings.has_suffix(
			strings.trim_space(checked_cli(t, cli, "warp", "project")),
			"/beta/project",
		),
	)
	out = checked_cli(t, cli, "-c", "wayu warp project && pwd")
	testing.expect(t, strings.has_suffix(strings.trim_space(out), "/beta/project"))
	expect_exit(t, cli, 1, "-c", "wayu warp absent-directory")
	out = checked_cli(t, cli, "-c", "z project && pwd")
	testing.expectf(
		t,
		strings.has_suffix(strings.trim_space(out), "/beta/project"),
		"jump output %q; stored visits %s",
		out,
		read_fixture(t, path),
	)
}

// Holds <data>/<name> with a blocking lockf from the test process, like
// another wayu process would. Close the returned file to release it.
hold_data_lock :: proc(t: ^testing.T, cli: CLI, name: string) -> ^os.File {
	data := fmt.tprintf("%s/.local/share/wayu", cli.home)
	testing.expect_value(t, os.make_directory_all(data), nil)
	f, err := os.open(
		fmt.tprintf("%s/%s", data, name),
		{.Read, .Write, .Create},
		os.perm_number(0o600),
	)
	if err != nil {
		testing.fail_now(t, fmt.tprintf("open %s: %v", name, err))
	}

	if posix.lockf(posix.FD(os.fd(f)), .LOCK, 0) != .OK {
		os.close(f)
		testing.fail_now(t, fmt.tprintf("lock %s", name))
	}

	return f
}

native_interactive_cd :: proc(t: ^testing.T, cli: CLI) {
	fd, pid := start_native_pty(t, cli)
	defer {
		posix.close(fd)
		posix.kill(pid, .SIGKILL)
		status: c.int
		for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	}

	expect_text(t, fd, "wayu> ")
	send(t, fd, "cd \"$HOME/a\" && echo done\r")
	expect_text(t, fd, "\x1b[?2004ldone\r\n")
}

@(test)
native_cd_ignores_config_lock :: proc(t: ^testing.T) {
	// A held config lock (plugin update, build) never delays a cd, and the
	// visit is still recorded.
	{
		cli := new_cli(t)
		defer os.remove_all(cli.home)

		testing.expect_value(t, os.make_directory_all(fmt.tprintf("%s/a", cli.home)), nil)
		lock := hold_data_lock(t, cli, ".wayu.lock")
		start := time.tick_now()
		native_interactive_cd(t, cli)
		elapsed := time.tick_since(start)
		_ = posix.lockf(posix.FD(os.fd(lock)), .ULOCK, 0)
		os.close(lock)

		testing.expectf(t, elapsed < 2 * time.Second, "cd took %v", elapsed)
		path := fmt.tprintf("%s/.local/share/wayu/directories.json", cli.home)
		testing.expect(t, strings.contains(read_fixture(t, path), "/a\""))
	}

	// Fresh HOME without a data dir: the first cd creates it and records the visit.
	{
		cli := new_cli(t)
		defer os.remove_all(cli.home)

		testing.expect_value(t, os.make_directory_all(fmt.tprintf("%s/a", cli.home)), nil)
		testing.expect(t, !os.exists(fmt.tprintf("%s/.local/share/wayu", cli.home)))
		native_interactive_cd(t, cli)
		path := fmt.tprintf("%s/.local/share/wayu/directories.json", cli.home)
		testing.expect(t, os.exists(path))
		testing.expect(t, strings.contains(read_fixture(t, path), "/a\""))
	}

	// Another process updating directories.json: the visit is skipped, not waited for.
	{
		cli := new_cli(t)
		defer os.remove_all(cli.home)

		testing.expect_value(t, os.make_directory_all(fmt.tprintf("%s/a", cli.home)), nil)
		path := fmt.tprintf("%s/.local/share/wayu/directories.json", cli.home)
		lock := hold_data_lock(t, cli, ".directories.lock")
		before := `{"/elsewhere":{"count":1,"last_visit":1}}`
		write_fixture(t, path, before)
		start := time.tick_now()
		native_interactive_cd(t, cli)
		elapsed := time.tick_since(start)
		_ = posix.lockf(posix.FD(os.fd(lock)), .ULOCK, 0)
		os.close(lock)

		testing.expectf(t, elapsed < 2 * time.Second, "cd took %v", elapsed)
		testing.expect_value(t, read_fixture(t, path), before)
	}
}

@(test)
warp_shell_init_visits :: proc(t: ^testing.T) {
	for shell in ([]string{"zsh", "bash", "fish"}) {
		cli := new_cli(t)
		defer os.remove_all(cli.home)
		sh := cli
		sh.binary = "/bin/sh"
		exe, found := run_cli(t, sh, "-c", `command -v "$1"`, "which", shell)
		if found != 0 {
			fmt.eprintfln("SKIP warp_shell_init_visits: %s is unavailable", shell)
			continue
		}
		sh.binary = strings.trim_space(exe)
		checked_cli(t, cli, "init", "--shell", shell)
		dir := fmt.tprintf("%s/sample project", cli.home)
		testing.expect_value(t, os.make_directory_all(dir), nil)
		source_core := fmt.tprintf(`source "$HOME/.local/share/wayu/core.%s"; `, shell)
		prompt := "_wayu_paths_sync; " if shell == "bash" else ""
		code := strings.concatenate(
			{
				source_core,
				`cd "$HOME/sample project"; `,
				prompt,
				source_core,
				`cd "$HOME"; `,
				prompt,
				"wayu warp project && pwd; ",
				prompt,
				prompt,
			},
			context.temp_allocator,
		)
		option := "-f" if shell == "zsh" else "--norc" if shell == "bash" else "--no-config"
		out, err, status := cli_streams(t, sh, option, "-ic", code)
		testing.expectf(
			t,
			status == 0 && strings.trim_space(out) == dir,
			"%s: %s %s",
			shell,
			out,
			err,
		)
		data := read_fixture(t, fmt.tprintf("%s/.local/share/wayu/directories.json", cli.home))
		visits: map[string]struct {
			count:      f64,
			last_visit: i64,
		}
		testing.expect_value(
			t,
			json.unmarshal(transmute([]u8)data, &visits, allocator = context.temp_allocator),
			nil,
		)
		testing.expect_value(t, visits[dir].count, 2)
		testing.expect_value(t, visits[cli.home].count, 1)
	}
}

@(test)
native_shell_language :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	checked_cli(t, cli, "init", "--shell", "zsh")
	write_fixture(t, fmt.tprintf("%s/.config/wayu/login.wy", cli.home), "login_mode=yes")
	out := checked_cli(
		t,
		cli,
		"-lc",
		`mkcd() { mkdir -p "$1" && cd "$1"; }
mkcd "$HOME/dir with spaces"
basename "$PWD"
echo "${login_mode:-missing}"
name=outer
name=inner printenv name
if printenv name; then echo leaked; elif test "$name" = outer; then echo local; fi
export name
printenv name
show() { for item in "$@"; do echo "$item"; done; return 7; }
show 'two words' three || echo "$?"
n=yes
until test "$n" = no; do n=no; done
while test "$n" = no; do n=done; done
echo "$n"
value=$(printf 'a b\n\n')
echo "${value:-$(echo wrong)}" "${missing:-$(echo fallback)}"
type mkcd
command -v cd
where mkcd
for x in $(printf 'a b'); do echo "$x"; done`,
	)
	testing.expect_value(
		t,
		out,
		"dir with spaces\nyes\ninner\nlocal\nouter\ntwo words\nthree\n7\ndone\na b fallback\nmkcd is a function\ncd\nmkcd is a function\na\nb\n",
	)
	testing.expect_value(
		t,
		checked_cli(
			t,
			cli,
			"-lc",
			`echo "$0:$#:$1"; for x in a b c; do if test "$x" = a; then continue; fi; echo "$x"; break; done`,
			"script",
			"arg",
		),
		"script:1:arg\nb\n",
	)
	expect_exit(t, cli, 1, "-c", "v=$(false)")
	expect_exit(t, cli, 1, "-c", "command -v wayu_missing_command_xyz")
}

@(test)
native_script_files :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	path := fmt.tprintf("%s/a script.wy", cli.home)
	body := `type cd
printf '<%s>\n' "$0" "$@"
exit 19`
	write_fixture(t, path, body)
	out, err, status := cli_streams(t, cli, path, "--help", "", "a b")
	testing.expect_value(t, status, 19)
	testing.expect_value(t, err, "")
	testing.expect_value(
		t,
		out,
		fmt.tprintf("cd is a shell builtin\n<%s>\n<--help>\n<>\n<a b>\n", path),
	)
	expect_exit(t, cli, 126, "-c", `cd "$HOME"; "./a script.wy"`)
	testing.expect_value(t, os.symlink(cli.binary, fmt.tprintf("%s/wayu", cli.home)), nil)
	set_cli_env(&cli, "PATH", fmt.tprintf("%s:/usr/bin:/bin", cli.home))
	write_fixture(t, path, fmt.tprintf("#!/usr/bin/env wayu\n%s", body))
	testing.expect_value(t, os.chmod(path, {.Read_User, .Execute_User}), nil)
	out, err, status = cli_streams(
		t,
		cli,
		"-c",
		`cd "$HOME"; "./a script.wy" 'x y' > result || exit "$?"`,
	)
	testing.expect_value(t, status, 19)
	testing.expect_value(t, err, "")
	testing.expect_value(
		t,
		read_fixture(t, fmt.tprintf("%s/result", cli.home)),
		"cd is a shell builtin\n<./a script.wy>\n<x y>\n",
	)

	expect_exit(t, cli, 66, fmt.tprintf("%s/missing.wy", cli.home))

	// execvp uses /bin/sh for executable text without a shebang. Keep
	// interpreters off PATH so accidental suffix lookups are observable.
	set_cli_env(&cli, "PATH", cli.home)
	for suffix in ([]string{"wy", "sh", "bash", "zsh", "fish", "nu"}) {
		script := fmt.tprintf("setup.%s", suffix)
		filename := fmt.tprintf("%s/%s", cli.home, script)
		write_fixture(t, filename, `case "$1" in "x y") printf ok;; *) exit 9;; esac`)
		command := fmt.tprintf(`cd "$HOME"; ./%s 'x y'`, script)
		expect_exit(t, cli, 126, "-c", command)
		expect_exit(t, cli, 126, "-c", script)
		testing.expect_value(t, os.chmod(filename, {.Read_User, .Execute_User}), nil)
		testing.expect_value(t, checked_cli(t, cli, "-c", command), "ok")
		testing.expect_value(t, checked_cli(t, cli, "-c", fmt.tprintf("%s 'x y'", script)), "ok")
	}

	override := fmt.tprintf("%s/override.zsh", cli.home)
	write_fixture(t, override, "#!/bin/sh\nprintf 'shebang won'\n")
	testing.expect_value(t, os.chmod(override, {.Read_User, .Execute_User}), nil)
	testing.expect_value(t, checked_cli(t, cli, "-c", "override.zsh"), "shebang won")
}

@(test)
native_shell_reliability :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	out := checked_cli(
		t,
		cli,
		"-c",
		`cd "$HOME"; printf 'a\\b\nlast' >input; read -r x <input; printf '<%s>\n' "$x"; printf tail >partial; read y <partial || echo "$? $y"`,
	)
	testing.expect_value(t, out, "<a\\b>\n1 tail\n")
	out = checked_cli(
		t,
		cli,
		"-c",
		`cd "$HOME"; umask 077; umask 888 2>/dev/null || echo "$?"; umask; sh -c 'umask'; touch private; ls -l private`,
	)
	testing.expect(t, strings.has_prefix(out, "64\n0077\n"))
	testing.expect(t, strings.contains(out, "-rw-------"))
	out = checked_cli(
		t,
		cli,
		"-c",
		`cd "$HOME"; sh -c 'sleep 0.15; echo ready >done' & wait; cat done`,
	)
	testing.expect_value(t, out, "ready\n")
	invalid_out, err, status := cli_streams(t, cli, "-c", `printf 'ran%s' "$((2/0))"`)
	testing.expect(t, status != 0)
	testing.expect_value(t, invalid_out, "")
	testing.expect(t, strings.contains(err, "arithmetic expansion"))
	testing.expect_value(
		t,
		checked_cli(t, cli, "-c", `echo '$((2+3))' "$(echo ok)"`),
		"$((2+3)) ok\n",
	)
}


@(test)
native_shell_arithmetic_and_wait :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	out := checked_cli(
		t,
		cli,
		"-c",
		`n=8; value=$((n * (2+3) - $n / 2)); echo "$value" "${missing:-$((5%3))}" "$(echo "$((2+3))")"`,
	)
	testing.expect_value(t, out, "36 2 5\n")

	out = checked_cli(
		t,
		cli,
		"-c",
		`sh -c 'exit 12' & a=$!; sh -c 'sleep 0.1; exit 7' | sh -c 'cat; exit 19' & b=$!; wait "$b" || echo "$?"; jobs >/dev/null; wait "$a" || echo "$?"; wait %1 2>/dev/null || echo "$?"`,
	)
	testing.expect_value(t, out, "19\n12\n127\n")
	out = checked_cli(
		t,
		cli,
		"-c",
		`sh -c 'exit 7' & sh -c 'exit 13' & wait %1 %2 || echo "$?"; wait nope 2>/dev/null || echo "$?"`,
	)
	testing.expect_value(t, out, "13\n64\n")
}

// More background jobs finish than Wayu keeps statuses for, before anything
// collects them. The newest job's status is still there for `wait "$!"`.
@(test)
native_wait_keeps_newest_status :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	out := checked_cli(
		t,
		cli,
		"-c",
		`for i in $(seq 1 300); do sh -c "exit $((i % 50 + 1))" & done; last=$!; sleep 1; wait "$last" || echo "newest $?"; wait %300 2>/dev/null || echo "consumed $?"`,
	)
	testing.expect_value(t, out, "newest 1\nconsumed 127\n")
}

@(test)
native_shell_unhandled_status :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	for script in ([]string {
			"sh -c 'exit 17'; echo skipped",
			"f() { sh -c 'exit 17'; echo skipped; }; f; echo skipped",
			"for i in a b; do sh -c 'exit 17'; echo skipped; done; echo skipped",
			"while true; do sh -c 'exit 17'; echo skipped; done; echo skipped",
			`echo "$(sh -c 'exit 17')"; echo skipped`,
			`for i in $(sh -c 'exit 17'); do echo skipped; done; echo skipped`,
			"false || sh -c 'exit 17'; echo skipped",
		}) {
		out, err, status := cli_streams(t, cli, "-c", script)
		testing.expect_value(t, status, 17)
		testing.expect_value(t, out, "")
		testing.expectf(t, strings.contains(err, "17"), "%s: %s", script, err)
	}

	for script in ([]string {
			"sh -c 'exit 17' || echo recovered",
			"false && echo skipped; true || echo skipped; echo recovered",
			"if false; then echo skipped; else echo recovered; fi",
			"while false; do echo skipped; done; until true; do echo skipped; done; echo recovered",
			"f() { false; echo skipped; }; if f; then echo skipped; else echo recovered; fi",
			"for i in a b; do false; echo skipped; done || echo recovered",
			`echo "$(false)" || echo recovered`,
			`echo "$((1/0))" || echo recovered`,
			`cat < "$HOME/no-such-file" || echo recovered`,
		}) {
		out, err, status := cli_streams(t, cli, "-c", script)
		testing.expectf(
			t,
			status == 0 && out == "recovered\n" && err == "",
			"%s: %d | %q | %q",
			script,
			status,
			out,
			err,
		)
	}
}

@(test)
native_reload :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	checked_cli(t, cli, "init", "--shell", "zsh")
	tools := fmt.tprintf("%s/tools", cli.home)
	testing.expect_value(t, os.make_directory_all(tools), nil)
	write_fixture(t, fmt.tprintf("%s/reload_tool", tools), "#!/bin/sh\necho tool\n")
	testing.expect_value(
		t,
		os.chmod(fmt.tprintf("%s/reload_tool", tools), {.Read_User, .Write_User, .Execute_User}),
		nil,
	)
	entries := fmt.tprintf("%s/.local/share/wayu/entries.json", cli.home)

	// Each line is read and run before the next, so a change a wayu command
	// makes applies from the following line.
	script := strings.join(
		{
			`"$W" alias add hi 'echo hello' > /dev/null`,
			`hi`,
			`"$W" const add NATIVE_RELOAD seed > /dev/null`,
			`echo "$NATIVE_RELOAD"`,
			`"$W" path add "$HOME/tools" > /dev/null`,
			`reload_tool`,
			`"$W" alias remove hi --yes > /dev/null`,
			`hi 2> /dev/null || echo alias-gone`,
			`"$W" const remove NATIVE_RELOAD --yes > /dev/null`,
			`echo "${NATIVE_RELOAD:-unset}"`,
			`"$W" path remove "$HOME/tools" --yes > /dev/null`,
			`command -v reload_tool || echo path-gone`,
			`"$W" alias add kept 'echo kept' > /dev/null`,
			`cp "$E" "$HOME/entries.good"; printf '{bad' > "$E"`,
			`reload 2> /dev/null || echo "reload=$?"`,
			`kept`,
			`cp "$HOME/entries.good" "$E"; reload; echo "reload=$?"`,
			`NATIVE_LOCAL=local`,
			`"$W" const add NATIVE_LOCAL managed > /dev/null`,
			`echo "$NATIVE_LOCAL"`,
			`printf 'reload() { echo function-reload; }\n' > "$F/reload.bash"`,
			`reload`,
			"",
		},
		"\n",
		context.temp_allocator,
	)
	sh := cli
	sh.binary = "/bin/sh"
	out, err, status := cli_streams(
		t,
		sh,
		"-c",
		`mkdir -p "$4" && printf '%s' "$3" | W="$1" E="$2" F="$4" "$1"`,
		"reload-test",
		cli.binary,
		entries,
		script,
		fmt.tprintf("%s/.local/share/wayu/functions", cli.home),
	)
	testing.expect_value(t, status, 0)
	testing.expect_value(
		t,
		out,
		"hello\nseed\ntool\nalias-gone\nunset\npath-gone\nreload=78\nkept\nreload=0\nmanaged\nfunction-reload\n",
	)
	// The malformed file is reported once: by the prompt check, not again by `reload`.
	testing.expect(t, strings.count(err, "not valid JSON") == 1)
}

@(test)
native_host_only_alias :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	checked_cli(t, cli, "init", "--shell", "zsh")
	out := checked_cli(t, cli, "alias", "add", "hostcmd", "echo from-host", "--host-only")
	testing.expect(t, strings.contains(out, "zsh, bash and fish only"), out)
	checked_cli(t, cli, "alias", "add", "both", "echo from-both")
	core := read_fixture(t, fmt.tprintf("%s/.local/share/wayu/core.zsh", cli.home))
	testing.expect(t, strings.contains(core, "alias hostcmd='echo from-host'"), core)

	// The native shell does not define it.
	out = checked_cli(t, cli, "-c", "both; hostcmd 2> /dev/null || echo skipped")
	testing.expect_value(t, out, "from-both\nskipped\n")

	list := checked_cli(t, cli, "alias", "list", "--json")
	testing.expect(
		t,
		strings.contains(
			list,
			`{"alias": "hostcmd", "command": "echo from-host", "source": "wayu", "host_only": true}`,
		),
		list,
	)
	testing.expect(
		t,
		strings.contains(list, `{"alias": "both", "command": "echo from-both", "source": "wayu"}`),
		list,
	)

	// `add` replaces the whole definition, scope included.
	checked_cli(t, cli, "alias", "add", "hostcmd", "echo now-native")
	testing.expect_value(t, checked_cli(t, cli, "-c", "hostcmd"), "now-native\n")

	expect_exit(t, cli, 64, "alias", "list", "--host-only")
	expect_exit(t, cli, 64, "alias", "remove", "both", "--host-only", "--yes")
}

@(test)
native_starts_with_malformed_entries :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	checked_cli(t, cli, "init", "--shell", "zsh")
	checked_cli(t, cli, "alias", "add", "first", "echo first")
	// Backs up the file holding `first`.
	checked_cli(t, cli, "alias", "add", "second", "echo second")
	entries := fmt.tprintf("%s/.local/share/wayu/entries.json", cli.home)
	write_fixture(t, entries, "{bad")

	// The session opens, without the store's aliases.
	out, err, status := cli_streams(t, cli, "-c", "first 2> /dev/null || echo started")
	testing.expect_value(t, status, 0)
	testing.expect_value(t, out, "started\n")
	testing.expect(t, strings.contains(err, "not valid JSON"), err)
	testing.expect(t, strings.contains(err, "started without its PATH entries"), err)

	// Restoring the file from inside the session loads it at the next line.
	script := strings.join(
		{
			`first 2> /dev/null || echo missing`,
			`"$W" backup restore entries --yes > /dev/null`,
			`first`,
			"",
		},
		"\n",
		context.temp_allocator,
	)
	sh := cli
	sh.binary = "/bin/sh"
	out, err, status = cli_streams(
		t,
		sh,
		"-c",
		`printf '%s' "$2" | W="$1" "$1"`,
		"malformed-test",
		cli.binary,
		script,
	)
	testing.expect_value(t, status, 0)
	testing.expect_value(t, out, "missing\nfirst\n")
}

@(test)
native_login_system_path :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin {
		return
	}

	cli := new_cli(t)
	defer os.remove_all(cli.home)

	checked_cli(t, cli, "init", "--shell", "zsh")
	sh := cli
	sh.binary = "/bin/sh"
	// A login session builds the PATH that zsh's /etc/zprofile gets from
	// path_helper; a non-login one keeps the inherited PATH.
	out, _, status := cli_streams(
		t,
		sh,
		"-c",
		`PATH=/usr/bin:/bin; eval "$(/usr/libexec/path_helper -s)"; echo "$PATH"; PATH=/usr/bin:/bin "$1" -l -c 'echo $PATH'; PATH=/usr/bin:/bin "$1" -c 'echo $PATH'`,
		"login-path",
		cli.binary,
	)
	testing.expect_value(t, status, 0)
	lines := strings.split_lines(strings.trim_right(out, "\n"), context.temp_allocator)
	testing.expect(t, len(lines) == 3, out)
	if len(lines) == 3 {
		testing.expect_value(t, lines[1], lines[0])
		testing.expect_value(t, lines[2], "/usr/bin:/bin")
	}
}

@(test)
native_alias_runs_wayu_alias :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	checked_cli(t, cli, "init", "--shell", "zsh")
	script := strings.join(
		{
			`alias add gpf 'echo pushed' > /dev/null`,
			`gpf`,
			`alias list --json | grep -c '"alias": "gpf"'`,
			`type alias`,
			`alias remove gpf --yes > /dev/null`,
			`gpf 2> /dev/null || echo gone`,
			`alias() { echo function-alias; }`,
			`alias`,
			"",
		},
		"\n",
		context.temp_allocator,
	)
	sh := cli
	sh.binary = "/bin/sh"
	out, err, status := cli_streams(
		t,
		sh,
		"-c",
		`printf '%s' "$2" | "$1"`,
		"alias-test",
		cli.binary,
		script,
	)
	testing.expect_value(t, status, 0)
	testing.expect_value(
		t,
		out,
		"pushed\n1\nalias is a shell builtin (wayu alias)\ngone\nfunction-alias\n",
	)
	testing.expect_value(t, err, "")
}

@(test)
warp_from_a_removed_directory :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	set_cli_env(&cli, "PATH", "/usr/bin:/bin")
	set_cli_env(&cli, "W", cli.binary)
	dir := fmt.tprintf("%s/alpha/project", cli.home)
	testing.expect_value(t, os.make_directory_all(dir), nil)
	expect_exit(t, cli, 0, "__warp_visit", dir)
	for cmd, i in ([]string {
			`"$W" warp project`,
			"wayu warp project && pwd",
			"z project && pwd",
			`"$W" warp absent-directory`,
		}) {
		out, status := run_cli(
			t,
			cli,
			"-c",
			fmt.tprintf(`mkdir "$HOME/gone"; cd "$HOME/gone"; rmdir "$HOME/gone"; %s`, cmd),
		)
		if i < 3 {
			testing.expectf(
				t,
				status == 0 && strings.has_suffix(strings.trim_space(out), "/alpha/project"),
				"%s: %d %s",
				cmd,
				status,
				out,
			)
		} else {
			testing.expectf(
				t,
				status == 1 && strings.contains(out, "no matching directory"),
				"%s: %d %s",
				cmd,
				status,
				out,
			)
		}
	}
}

@(test)
native_negation :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	cases := [?]struct {
		script, output: string,
		code:           int,
		error:          string,
	} {
		{`! false; echo "s=$?"`, "s=0\n", 0, ""},
		{`! true; echo "s=$?"`, "s=1\n", 0, ""},
		{`if ! false; then echo A; else echo B; fi`, "A\n", 0, ""},
		{`if ! true; then echo A; else echo B; fi`, "B\n", 0, ""},
		{`! false && echo yes`, "yes\n", 0, ""},
		{`true && ! false && echo yes`, "yes\n", 0, ""},
		{`! true || echo recovered`, "recovered\n", 0, ""},
		{`! echo hi | grep -q zzz; echo "s=$?"`, "s=0\n", 0, ""},
		{`! echo hi | grep -q hi; echo "s=$?"`, "s=1\n", 0, ""},
		{`while ! true; do echo loop; break; done; echo after`, "after\n", 0, ""},
		{`until ! false; do echo loop; break; done; echo after`, "after\n", 0, ""},
		{`f() { ! true; echo in; }; f; echo "s=$?"`, "in\ns=0\n", 0, ""},
		{`f() { ! true; }; f || echo "f=$?"`, "f=1\n", 0, ""},
		{`f() { ! true; }; f; echo unreachable`, "", 1, "f exited with status 1"},
		{`x=$(! true; echo sub); echo "x=$x"`, "x=sub\n", 0, ""},
		{`! x=1; echo "s=$? x=$x"`, "s=1 x=1\n", 0, ""},
		{`! cd /nonexistent-dir-xyz 2>/dev/null; echo "s=$?"`, "s=0\n", 0, ""},
		{`! if false; then :; fi; echo "s=$?"`, "s=1\n", 0, ""},
		{`! wayu_missing_command_034; echo "s=$?"`, "s=0\n", 0, ""},
		{`f() { ! return 3; }; f || echo "f=$?"`, "f=3\n", 0, ""},
		{`for i in 1 2; do ! break; done; echo "s=$?"`, "s=0\n", 0, ""},
		{`! exit 4`, "", 4, ""},
		{
			`echo ! a; echo a ! b; [ ! -f /nonexistent-file-xyz ] && echo t`,
			"! a\na ! b\nt\n",
			0,
			"",
		},
		{`"!" false`, "", 127, "cannot find the command !"},
		{`!false`, "", 127, "cannot find the command !false"},
		{`echo before; !`, "", 2, "expected a command after !"},
		{`echo before; ! ; echo x`, "", 2, "expected a command after !"},
		{`echo before; ! ! true`, "", 2, "expected a command after !"},
		{`echo before; if ! ; then :; fi`, "", 2, "expected a command after !"},
		{`echo before; ! f() { :; }`, "", 2, "expected a command after !"},
		{`echo before; ! false &`, "", 2, "a negated command cannot run in the background"},
		{`echo before; true | ! false`, "", 2, "unexpected ! inside a pipeline"},
	}

	for c in cases {
		out, err, rc := cli_streams(t, cli, "-c", c.script)
		testing.expect_value(t, out, c.output)
		testing.expect_value(t, rc, c.code)
		if c.error == "" {
			testing.expect_value(t, err, "")
		} else {
			testing.expect(t, strings.contains(err, c.error), err)
		}
	}

	checked_cli(t, cli, "init", "--shell", "zsh")
	checked_cli(t, cli, "alias", "add", "nope", "false")
	checked_cli(t, cli, "alias", "add", "recover", "false && echo recovered")
	testing.expect_value(t, checked_cli(t, cli, "-c", `! nope; echo "s=$?"`), "s=0\n")
	testing.expect_value(t, checked_cli(t, cli, "-c", "! recover"), "recovered\n")
}

@(test)
native_refused_constructs :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	for c in ([?][2]string {
			{"if [[ -n x ]]; then echo A; else echo B; fi", "[[ (use [ or test)"},
			{"[[ -n x ]] && echo yes", "[[ (use [ or test)"},
			{"true | [[ -n x ]]", "[[ (use [ or test)"},
			{"function f { echo hi; }", "function (define a function as name() { ...; })"},
			{"function f() { echo hi; }", "function (define a function as name() { ...; })"},
			{"select x in a b; do echo $x; done", "select"},
			{"coproc cat", "coproc"},
		}) {
		out, err, rc := cli_streams(t, cli, "-c", fmt.tprintf("echo before; %s", c[0]))
		testing.expect_value(t, out, "")
		testing.expect_value(t, rc, 2)
		testing.expect(
			t,
			strings.contains(err, fmt.tprintf("unsupported shell construct %s", c[1])),
			err,
		)
	}

	testing.expect_value(
		t,
		checked_cli(t, cli, "-c", "echo [[ function select coproc"),
		"[[ function select coproc\n",
	)
	_, quoted_err, quoted_rc := cli_streams(t, cli, "-c", `"[[" x`)
	testing.expect_value(t, quoted_rc, 127)
	testing.expect(t, strings.contains(quoted_err, "cannot find the command [["))

	for name in wayu.NATIVE_REFUSED_BUILTINS {
		msg := fmt.tprintf(
			"wayu: %s is a builtin of other shells that the native shell does not have",
			name,
		)
		for c in ([?][2]string {
				{"%s; echo unreachable", ""},
				{"if %s; then echo A; else echo B; fi", "B\n"},
				{"%s || echo recovered", "recovered\n"},
			}) {
			out, err, rc := cli_streams(t, cli, "-c", fmt.tprintf(c[0], name))
			testing.expect_value(t, out, c[1])
			testing.expect_value(t, rc, 127 if c[1] == "" else 0)
			testing.expect_value(t, strings.count(err, msg), 1)
			if c[1] == "" {
				testing.expect(
					t,
					strings.contains(err, fmt.tprintf("%s exited with status 127", name)),
					err,
				)
			}
		}
	}

	for script in ([?]string{"ulimit -n 64 && echo applied", `echo x | shift; echo "s=$?"`}) {
		out, err, rc := cli_streams(t, cli, "-c", script)
		testing.expect_value(t, out, "")
		testing.expect_value(t, rc, 127)
		testing.expect(t, strings.contains(err, "is a builtin of other shells"), err)
	}

	testing.expect_value(t, checked_cli(t, cli, "-c", "shift() { echo mine; }; shift"), "mine\n")
	checked_cli(t, cli, "-c", "true ulimit")
	if os.exists("/usr/bin/ulimit") {
		testing.expect(t, len(checked_cli(t, cli, "-c", "/usr/bin/ulimit -n")) > 0)
	}
}

@(test)
native_parameter_fields :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	cases := [?][2]string {
		{`printf '[%s]' "$@"`, "[x y][][z]"},
		{`printf '[%s]' "${@}"`, "[x y][][z]"},
		{`printf '[%s]' "a$@b"`, "[ax y][][zb]"},
		{`printf '[%s]' "a${@}b"`, "[ax y][][zb]"},
		{`printf '[%s]' $@`, "[x][y][z]"},
		{`printf '[%s]' ${@}`, "[x][y][z]"},
		{`printf '[%s]' $*`, "[x][y][z]"},
		{`printf '[%s]' "$*"`, "[x y  z]"},
		{`IFS=,; printf '[%s]' "${*}"`, "[x y,,z]"},
		{`f() { for a in "${@}"; do echo unexpected; done; }; f`, ""},
		{`f() { printf '[%s]' "x$@y"; }; f`, "[xy]"},
		{`t=$(echo $$); [ "$$" = "$t" ] && [ "$$" -gt 1 ] && echo same`, "same\n"},
		{`echo "${#1}" "${#@}" "${#*}"`, "3 3 3\n"},
		{`v='a b'; export X=$v; printf '[%s]' "$X"`, "[a b]"},
		{`v=~:~/bin; export a=~/x; [ "$v:$a" = "$HOME:$HOME/bin:$HOME/x" ] && echo ok`, "ok\n"},
		{`v='~/bin'; printf '%s' "$v"`, "~/bin"},
	}

	for c in cases {
		out := checked_cli(t, cli, "-c", c[0], "zero", "x y", "", "z")
		testing.expect_value(t, out, c[1])
	}

	out, err, rc := cli_streams(t, cli, "-c", `echo "${1#x}" || echo handled`, "zero", "xyz")
	testing.expect_value(t, rc, 0)
	testing.expect_value(t, out, "handled\n")
	testing.expect(t, strings.contains(err, "unsupported parameter expansion"))
}

@(test)
native_invocation_flags :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	config := fmt.tprintf("%s/.config/wayu", cli.home)
	os.make_directory_all(config)
	write_fixture(t, fmt.tprintf("%s/login.wy", config), "startup=login\n")
	write_fixture(t, fmt.tprintf("%s/config.wayu", config), "startup=obsolete\n")
	cmd := `echo "$startup:$0:$1"`
	for c in ([][2]string {
			{"-ilc", "login"},
			{"-ic", ""},
			{"-lc", "login"},
			{"-cl", "login"},
			{"-c", ""},
		}) {
		out, err, code := cli_streams(t, cli, c[0], cmd, "first", "-c")
		testing.expect_value(t, code, 0)
		testing.expect_value(t, out, fmt.tprintf("%s:first:-c\n", c[1]))
		testing.expect_value(
			t,
			strings.contains(err, "-i is deprecated"),
			strings.contains(c[0], "i"),
		)
	}

	out, err, code := cli_streams(t, cli, "-i", "-c", cmd, "zero", "a")
	testing.expect_value(t, code, 0)
	testing.expect_value(t, out, ":zero:a\n")
	testing.expect(t, strings.contains(err, "-i is deprecated"))
	sc := cli
	sc.binary = "/bin/sh"
	out, err, code = cli_streams(
		t,
		sc,
		"-c",
		`printf 'echo "$startup:$0:$1:$2"\n' | "$1" -is one two`,
		"sh",
		cli.binary,
	)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, out, ":wayu:one:two\n")
	testing.expect(t, strings.contains(err, "-i is deprecated"))
	expect_exit(t, cli, 64, "-ic")
	expect_exit(t, cli, 64, "-sc", "echo invalid")
}

@(test)
native_stdin_blocks :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	input := fmt.tprintf("%s/long.wy", cli.home)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "if true\nthen\n# skip\n\n")
	for i in 0 ..< 8000 {
		strings.write_string(&b, "true\n")
	}

	strings.write_string(
		&b,
		`echo passed
fi
f()
{
   for x in a b
   do
     if false; then echo bad; else
        echo "$x" &&
          echo 'fi'
     fi
   done
}
f
echo "quoted
fi
end"
read line
not a command
echo "$line"
`,
	)
	write_fixture(t, input, strings.to_string(b))
	shell := cli
	shell.binary = "/bin/sh"
	out := checked_cli(t, shell, "-c", `exec "$1" < "$2"`, "sh", cli.binary, input)
	testing.expect_value(t, out, "passed\na\nfi\nb\nfi\nquoted\nfi\nend\nnot a command\n")
}
