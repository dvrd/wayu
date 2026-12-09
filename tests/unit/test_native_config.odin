package test_wayu

import wayu "../../src"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:testing"

@(test)
test_managed_function_preserves_arguments :: proc(t: ^testing.T) {
	argv := wayu.native_function_args({"bash", "/tmp/a b.bash"}, {"hello", "", "a b"})
	testing.expect(
		t,
		len(argv) >= 4 &&
		slice.equal(argv[len(argv) - 4:], []string{"/tmp/a b.bash", "hello", "", "a b"}),
	)
}

@(test)
test_native_system_path_follows_path_helper :: proc(t: ^testing.T) {
	etc := test_tmp("native_system_path")
	defer os.remove_all(etc)

	testing.expect_value(t, os.make_directory_all(fmt.tprintf("%s/paths.d", etc)), nil)
	testing.expect_value(
		t,
		os.write_entire_file(
			fmt.tprintf("%s/paths", etc),
			transmute([]u8)string("/usr/local/bin\n/usr/bin\n\n/bin\n"),
		),
		nil,
	)
	testing.expect_value(
		t,
		os.write_entire_file(
			fmt.tprintf("%s/paths.d/100-b", etc),
			transmute([]u8)string("/opt/b\n"),
		),
		nil,
	)
	testing.expect_value(
		t,
		os.write_entire_file(
			fmt.tprintf("%s/paths.d/10-a", etc),
			transmute([]u8)string("  /opt/a  \n/usr/bin\n"),
		),
		nil,
	)

	// System dirs first in path_helper's order, then the inherited PATH, each once.
	testing.expect_value(
		t,
		wayu.native_system_path(etc, "/usr/bin:/bin:/usr/sbin:/home/x/bin"),
		"/usr/local/bin:/usr/bin:/bin:/opt/a:/opt/b:/usr/sbin:/home/x/bin",
	)
	// No paths file: PATH is unchanged.
	testing.expect_value(
		t,
		wayu.native_system_path(fmt.tprintf("%s/none", etc), "/usr/bin:/bin"),
		"/usr/bin:/bin",
	)
}
