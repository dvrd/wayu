package integration

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:testing"
import "core:time"

command_timeout :: proc() -> time.Duration {
	raw, found := os.lookup_env("WAYU_TEST_COMMAND_TIMEOUT", context.temp_allocator)
	if !found do return 120 * time.Second
	n, ok := strconv.parse_int(raw, 10)
	if !ok || n < 1 || n > 86400 do panic("WAYU_TEST_COMMAND_TIMEOUT must be 1..86400 seconds")
	return time.Duration(n) * time.Second
}

wait_command :: proc(
	child: os.Process,
	timeout: time.Duration = 0,
) -> (
	state: os.Process_State,
	err: os.Error,
) {
	state, err = os.process_wait(child, timeout if timeout > 0 else command_timeout())
	if err != nil {
		if os.process_kill(child) == nil {
			_, _ = os.process_wait(child)
		}
	}

	return
}

// Redirect output to unlinked files before starting the command. Waiting
// for a pipe EOF first would allow a hung command to bypass the deadline.
capture_command :: proc(
	desc: os.Process_Desc,
	allocator: runtime.Allocator,
	timeout: time.Duration = 0,
) -> (
	state: os.Process_State,
	stdout, stderr: []byte,
	err: os.Error,
) {
	cmd := desc
	cmd.stdout = os.create_temp_file("", "wayu-test-out-*") or_return
	defer os.close(cmd.stdout)

	os.remove(os.name(cmd.stdout)) or_return
	cmd.stderr = os.create_temp_file("", "wayu-test-err-*") or_return
	defer os.close(cmd.stderr)

	os.remove(os.name(cmd.stderr)) or_return
	child := os.process_start(cmd) or_return
	state, err = wait_command(child, timeout)
	if err != nil {
		if err == os.General_Error.Timeout do fmt.eprintfln("%s timed out after %v", cmd.command[0], timeout if timeout > 0 else command_timeout())
		return
	}

	_ = os.seek(cmd.stdout, 0, .Start) or_return
	_ = os.seek(cmd.stderr, 0, .Start) or_return
	stdout = os.read_entire_file(cmd.stdout, allocator) or_return
	stderr = os.read_entire_file(cmd.stderr, allocator) or_return
	return
}

@(test)
hung_command_times_out :: proc(t: ^testing.T) {
	start := time.tick_now()
	_, _, _, err := capture_command(
		{command = {"/bin/sleep", "30"}},
		context.temp_allocator,
		100 * time.Millisecond,
	)
	testing.expect_value(t, err, os.Error(os.General_Error.Timeout))
	testing.expect(t, time.tick_since(start) < 5 * time.Second)
}
