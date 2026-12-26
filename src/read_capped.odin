package wayu

import "core:io"
import "core:os"
import "core:strings"
import "core:sys/posix"

// Reading files wayu didn't write with a size limit. os.read_entire_file
// reads until end of file: a FIFO blocks it forever, and a character device
// such as /dev/zero (or a symlink to one) grows the buffer until memory runs
// out. These helpers accept only a regular file no larger than a limit.

Read_Capped_Error :: enum {
	None,
	Not_Found,
	Not_Regular, // a directory, FIFO, socket or device
	Too_Large,
	Denied, // the open failed with EACCES or EPERM
	Io,
}

// The whole of a regular file, if it is at most max_bytes long. The file is
// opened without blocking, so a FIFO is refused instead of waiting for a
// writer; its size is checked on the open descriptor and again while
// reading, so a file that grows past the limit is refused too.
read_file_capped :: proc(
	path: string,
	max_bytes: int,
	allocator := context.allocator,
) -> (
	data: []u8,
	err: Read_Capped_Error,
) {
	assert(max_bytes >= 0)
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.NONBLOCK, .CLOEXEC})
	if fd < 0 {
		#partial switch posix.errno() {
		case .ENOENT:
			return nil, .Not_Found
		case .EACCES, .EPERM:
			return nil, .Denied
		}

		return nil, .Io
	}
	defer posix.close(fd)

	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		return nil, .Io
	}
	if !posix.S_ISREG(st.st_mode) {
		return nil, .Not_Regular
	}
	if i64(st.st_size) > i64(max_bytes) {
		return nil, .Too_Large
	}

	// One byte past the stat size shows whether the file grew meanwhile.
	buffer := make([]u8, int(st.st_size) + 1, allocator)
	count: int = 0
	for count < len(buffer) {
		remaining := len(buffer) - count
		n := posix.read(fd, &buffer[count], uint(remaining))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			delete(buffer, allocator)
			return nil, .Io
		}
		if n == 0 {
			break
		}
		count += int(n)
	}
	if count > int(st.st_size) && count > max_bytes {
		delete(buffer, allocator)
		return nil, .Too_Large
	}
	return buffer[:min(count, int(st.st_size))], .None
}

// Whether path is a regular file once symlinks are resolved, and stays inside
// root. A plugin checkout is network input: a committed symlink to /dev/zero
// or to a file elsewhere must not be sourced or scanned.
regular_file_within :: proc(path, root: string) -> bool {
	st: posix.stat_t
	if posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK {
		return false
	}
	return posix.S_ISREG(st.st_mode) && path_resolves_within(path, root)
}

// Whether path, after resolving every symlink, names something inside dir
// (also resolved). False when either cannot be resolved.
path_resolves_within :: proc(path, dir: string) -> bool {
	resolved_path := posix.realpath(strings.clone_to_cstring(path, context.temp_allocator))
	if resolved_path == nil {
		return false
	}
	defer posix.free(resolved_path)

	resolved_dir := posix.realpath(strings.clone_to_cstring(dir, context.temp_allocator))
	if resolved_dir == nil {
		return false
	}
	defer posix.free(resolved_dir)

	target, root := string(resolved_path), string(resolved_dir)
	return(
		target == root ||
		strings.has_prefix(target, strings.concatenate({root, "/"}, context.temp_allocator)) \
	)
}

// The largest config or data file wayu reads: wayu.toml, entries.json,
// plugins.json, secrets.json, hooks.conf, rc files, backups. Real ones are a
// few KiB; 16 MiB is about a thousand times that.
CONFIG_FILE_BYTES_MAX :: 16 * 1024 * 1024

// The largest script wayu runs or hashes (`wayu file.wy`, script sources).
SCRIPT_FILE_BYTES_MAX :: 64 * 1024 * 1024

// os.read_entire_file for files wayu didn't write, with read_file_capped's
// checks: a FIFO, a device or a directory is "invalid file", and one larger
// than max_bytes is "File too large" (EFBIG), instead of a hang or memory
// exhaustion.
read_entire_file_capped :: proc(
	path: string,
	allocator := context.allocator,
	max_bytes := CONFIG_FILE_BYTES_MAX,
) -> (
	[]u8,
	os.Error,
) {
	data, err := read_file_capped(path, max_bytes, allocator)
	switch err {
	case .None:
		return data, nil
	case .Not_Found:
		return nil, os.General_Error.Not_Exist
	case .Not_Regular:
		return nil, os.General_Error.Invalid_File
	case .Too_Large:
		return nil, os.Platform_Error(posix.Errno.EFBIG)
	case .Denied:
		return nil, io.Error.Permission_Denied
	case .Io:
		return nil, os.Platform_Error(posix.Errno.EIO)
	}
	return nil, os.General_Error.Invalid_File
}

// A read error as a sentence for messages: what read_entire_file_capped
// refused, or the operating system's text.
read_error_text :: proc(err: os.Error) -> string {
	#partial switch e in err {
	case os.General_Error:
		#partial switch e {
		case .Invalid_File:
			return "not a regular file"
		case .Not_Exist:
			return "no such file"
		}
	case os.Platform_Error:
		if e == .EFBIG {
			return "larger than the 16 MiB wayu reads"
		}
	}
	return os.error_string(err)
}
