package test_wayu

import wayu "../../src"
import "core:fmt"
import "core:os"
import "core:sys/posix"
import "core:testing"

@(test)
test_read_file_capped_limits :: proc(t: ^testing.T) {
	dir := test_tmp("read-capped")
	testing.expect_value(t, os.make_directory_all(dir), nil)
	file := fmt.tprintf("%s/config", dir)
	testing.expect_value(t, os.write_entire_file(file, transmute([]u8)string("hello")), nil)

	data, err := wayu.read_file_capped(file, 5)
	testing.expect_value(t, err, wayu.Read_Capped_Error.None)
	testing.expect_value(t, string(data), "hello")
	delete(data)

	_, err = wayu.read_file_capped(file, 4)
	testing.expect_value(t, err, wayu.Read_Capped_Error.Too_Large)

	_, err = wayu.read_file_capped(fmt.tprintf("%s/missing", dir), 5)
	testing.expect_value(t, err, wayu.Read_Capped_Error.Not_Found)

	// A directory, a FIFO (refused without waiting for a writer) and a
	// symlink to a device are not regular files.
	_, err = wayu.read_file_capped(dir, 5)
	testing.expect_value(t, err, wayu.Read_Capped_Error.Not_Regular)

	fifo := fmt.tprintf("%s/fifo", dir)
	testing.expect_value(
		t,
		posix.mkfifo(fmt.ctprintf("%s", fifo), {.IRUSR, .IWUSR}),
		posix.result.OK,
	)
	_, err = wayu.read_file_capped(fifo, 5)
	testing.expect_value(t, err, wayu.Read_Capped_Error.Not_Regular)

	zero := fmt.tprintf("%s/zero", dir)
	testing.expect_value(t, posix.symlink("/dev/zero", fmt.ctprintf("%s", zero)), posix.result.OK)
	_, err = wayu.read_file_capped(zero, 5)
	testing.expect_value(t, err, wayu.Read_Capped_Error.Not_Regular)
}

@(test)
test_regular_file_within_root :: proc(t: ^testing.T) {
	root := test_tmp("within/plugin")
	testing.expect_value(t, os.make_directory_all(root), nil)
	inside := fmt.tprintf("%s/real.zsh", root)
	outside := test_tmp("within/outside.zsh")
	testing.expect_value(t, os.write_entire_file(inside, transmute([]u8)string("x")), nil)
	testing.expect_value(t, os.write_entire_file(outside, transmute([]u8)string("x")), nil)

	link_in := fmt.tprintf("%s/link-in.zsh", root)
	link_out := fmt.tprintf("%s/link-out.zsh", root)
	link_dev := fmt.tprintf("%s/link-dev.zsh", root)
	testing.expect_value(
		t,
		posix.symlink("real.zsh", fmt.ctprintf("%s", link_in)),
		posix.result.OK,
	)
	testing.expect_value(
		t,
		posix.symlink(fmt.ctprintf("%s", outside), fmt.ctprintf("%s", link_out)),
		posix.result.OK,
	)
	testing.expect_value(
		t,
		posix.symlink("/dev/zero", fmt.ctprintf("%s", link_dev)),
		posix.result.OK,
	)

	testing.expect(t, wayu.regular_file_within(inside, root))
	testing.expect(t, wayu.regular_file_within(link_in, root))
	testing.expect(t, !wayu.regular_file_within(link_out, root))
	testing.expect(t, !wayu.regular_file_within(link_dev, root))
	testing.expect(t, !wayu.regular_file_within(fmt.tprintf("%s/missing.zsh", root), root))
}
