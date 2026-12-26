package test_wayu

import wayu "../../src"
import "core:fmt"
import "core:io"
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

@(test)
test_safe_read_file_does_not_wait_for_a_fifo :: proc(t: ^testing.T) {
	dir := test_tmp("safe-read-fifo")
	testing.expect_value(t, os.make_directory_all(dir), nil)
	fifo := fmt.tprintf("%s/wayu.toml", dir)
	testing.expect_value(
		t,
		posix.mkfifo(fmt.ctprintf("%s", fifo), {.IRUSR, .IWUSR}),
		posix.result.OK,
	)

	_, ok := wayu.safe_read_file(fifo)
	testing.expect(t, !ok)
}

@(test)
test_read_file_capped_reports_denied :: proc(t: ^testing.T) {
	// Mode 000 does not stop root.
	if posix.geteuid() == 0 {
		return
	}

	dir := test_tmp("read-capped-denied")
	testing.expect_value(t, os.make_directory_all(dir), nil)
	file := fmt.tprintf("%s/config", dir)
	testing.expect_value(t, os.write_entire_file(file, transmute([]u8)string("x")), nil)
	testing.expect_value(t, posix.chmod(fmt.ctprintf("%s", file), {}), posix.result.OK)
	defer posix.chmod(fmt.ctprintf("%s", file), {.IRUSR, .IWUSR})

	_, err := wayu.read_file_capped(file, 5)
	testing.expect_value(t, err, wayu.Read_Capped_Error.Denied)
	_, os_err := wayu.read_entire_file_capped(file, context.temp_allocator)
	testing.expect_value(t, os_err, os.Error(io.Error.Permission_Denied))
}

@(test)
test_read_entire_file_capped_errors :: proc(t: ^testing.T) {
	dir := test_tmp("read-capped-errors")
	testing.expect_value(t, os.make_directory_all(dir), nil)
	file := fmt.tprintf("%s/big", dir)
	testing.expect_value(t, os.write_entire_file(file, transmute([]u8)string("123456")), nil)

	_, err := wayu.read_entire_file_capped(file, context.temp_allocator, 5)
	testing.expect_value(t, wayu.read_error_text(err), "larger than the 16 MiB wayu reads")
	_, err = wayu.read_entire_file_capped(dir, context.temp_allocator)
	testing.expect_value(t, wayu.read_error_text(err), "not a regular file")
	data, ok_err := wayu.read_entire_file_capped(file, context.temp_allocator)
	testing.expect_value(t, ok_err, nil)
	testing.expect_value(t, string(data), "123456")
}
