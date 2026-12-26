package integration

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(test)
build_lock :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)
	expect_exit(t, cli, 0, "init", "--shell", "zsh")
	data := fmt.tprintf("%s/.local/share/wayu", cli.home)
	store := fmt.tprintf("%s/entries.json", data)
	write_fixture(
		t,
		store,
		`{"version":1,"paths":[],"env":[],"aliases":[{"name":"wayu_before","value":"true"}]}`,
	)
	file, err := os.open(fmt.tprintf("%s/.wayu.lock", data), {.Read, .Write, .Create})
	if err != nil {
		testing.fail_now(t, fmt.tprintf("open config lock: %v", err))
	}
	defer os.close(file)
	fd := posix.FD(os.fd(file))
	if posix.lockf(fd, .LOCK, 0) != .OK {
		testing.fail_now(t, "cannot hold config lock")
	}

	set_cli_env(&cli, "WAYU_PROMPT_HOOK", "1")
	args := []string{cli.binary, "--shell", "zsh", "build"}
	child, start_err := os.process_start({command = args, env = cli.env, stderr = os.stderr})
	if start_err != nil {
		testing.fail_now(t, fmt.tprintf("start build: %v", start_err))
	}
	time.sleep(500 * time.Millisecond)
	write_fixture(
		t,
		store,
		`{"version":1,"paths":[],"env":[],"aliases":[{"name":"wayu_before","value":"true"},{"name":"wayu_added","value":"true"}]}`,
	)
	if posix.lockf(fd, .ULOCK, 0) != .OK {
		testing.fail_now(t, "cannot release config lock")
	}
	state, wait_err := wait_command(child)
	testing.expectf(
		t,
		wait_err == nil && state.exit_code == 0,
		"build: %v, exit %d",
		wait_err,
		state.exit_code,
	)
	core, read_err := os.read_entire_file_from_path(
		fmt.tprintf("%s/core.zsh", data),
		context.temp_allocator,
	)
	testing.expect(t, read_err == nil && strings.contains(string(core), "wayu_added"))
}

@(test)
script_import_lock :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	checked_cli(t, cli, "init", "--shell", "bash")
	set_cli_env(&cli, "WAYU_LOCK_WAIT", "15")
	data := fmt.tprintf("%s/.local/share/wayu", cli.home)
	src := fmt.tprintf("%s/greet.sh", cli.home)
	write_fixture(t, src, "#!/bin/sh\necho second\n")
	lock, err := os.open(fmt.tprintf("%s/.wayu.scripts.lock", data), {.Read, .Write, .Create})
	if err != nil {
		testing.fail_now(t, fmt.tprintf("open scripts lock: %v", err))
	}
	defer os.close(lock)

	fd := posix.FD(os.fd(lock))
	if posix.lockf(fd, .LOCK, 0) != .OK {
		testing.fail_now(t, "cannot hold scripts lock")
	}

	log := fmt.tprintf("%s/import.log", cli.home)
	file, log_err := os.create(log)
	if log_err != nil {
		testing.fail_now(t, fmt.tprintf("create import log: %v", log_err))
	}
	defer os.close(file)

	child, start_err := os.process_start(
		{
			command = {cli.binary, "script", "import", src},
			env = cli.env,
			stdout = file,
			stderr = file,
		},
	)
	if start_err != nil {
		testing.fail_now(t, fmt.tprintf("start import: %v", start_err))
	}

	// Wait for the import to finish planning, then publish the command
	// another writer claimed under this lock, using a different extension.
	start := time.tick_now()
	for !strings.contains(read_fixture(t, log), "Waiting for another wayu command") {
		if time.tick_since(start) > 10 * time.Second {
			testing.expect(t, false, "import did not wait for the scripts lock")
			break
		}

		time.sleep(20 * time.Millisecond)
	}

	first := "#!/bin/bash\necho first\n"
	bin := fmt.tprintf("%s/bin/greet", data)
	write_fixture(t, fmt.tprintf("%s/scripts/greet.bash", data), first)
	testing.expect_value(t, os.symlink("../scripts/greet.bash", bin), nil)
	testing.expect_value(t, posix.lockf(fd, .ULOCK, 0), .OK)
	state, wait_err := wait_command(child)
	testing.expect_value(t, wait_err, nil)
	testing.expect_value(t, state.exit_code, 65)
	testing.expect(t, strings.contains(read_fixture(t, log), "already exists"))
	testing.expect(t, os.is_file(src) && !os.exists(fmt.tprintf("%s/scripts/greet.sh", data)))
	testing.expect_value(t, read_fixture(t, bin), first)
}
