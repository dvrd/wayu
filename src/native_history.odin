package wayu

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"

NATIVE_HISTORY_LOCK_WAIT_MS :: 1000

// The largest single history record Up/Down recalls (a pasted file, say).
NATIVE_HISTORY_RECORD_BYTES_MAX :: 16 * 1024 * 1024

// Set once a command could not be written to history.jsonl, so the warning
// is printed once per session.
native_history_write_warned: bool

Native_History :: struct {
	path:                              string,
	// The retained commands are ring[head:]; evicted slots before head
	// are already freed and are reclaimed by native_history_compact.
	ring:                              [dynamic]string,
	head:                              int,
	shell_commands:                    []string,
	offset:                            i64,
	inode:                             u64,
	byte_limit, entry_limit, retained: int,
	// A finished command waits here until the next prompt is drawn, so
	// writing history.jsonl isn't between Enter and the prompt.
	pending:                           Maybe(string),
	pending_meta:                      Native_History_Meta,
	// Scratch memory for decoding records, kept between syncs: mapping a
	// fresh arena on every sync cost two system calls per command.
	scratch:                           virtual.Arena,
	scratch_ready:                     bool,
}

// Queue a finished command for history; native_history_flush writes it.
native_history_defer :: proc(h: ^Native_History, record: string, meta: Native_History_Meta) {
	native_history_flush(h)
	if old, still := h.pending.?; still {
		if !native_history_write_warned {
			fmt.eprintfln("wayu: cannot write %s; commands are not being recorded", h.path)
			native_history_write_warned = true
		}
		h.pending = nil
		delete(old)
	}
	if len(record) == 0 || record[0] == ' ' {
		return
	}
	h.pending = strings.clone(record)
	h.pending_meta = meta
}

// Write a queued command, if any. Returns false when there was none, so a
// caller can sync on its own.
native_history_flush :: proc(h: ^Native_History) -> bool {
	record, queued := h.pending.?
	if !queued {
		return false
	}
	// A failed write keeps the record for the next prompt (the file may be
	// locked or briefly unwritable); native_history_defer reports one that
	// still can't be written when the next command finishes.
	if native_history_sync(h, record, h.pending_meta) {
		h.pending = nil
		delete(record)
	}
	return true
}

// What the native shell knows about a command once it has run. A record
// without it (time 0) is written as a bare JSON string, the form every
// release reads; with it, as an object.
Native_History_Meta :: struct {
	time:        i64, // Unix seconds when the command started.
	duration_ms: i64,
	exit:        int,
}

Native_History_Entry :: struct {
	cmd:         string `json:"cmd"`,
	time:        i64 `json:"time"`,
	duration_ms: i64 `json:"duration_ms"`,
	exit:        int `json:"exit"`,
}

// Room an object record needs beyond its encoded command.
NATIVE_HISTORY_META_BYTES :: 128

// One physical record: a JSON string (no metadata) or a Native_History_Entry object.
native_history_decode :: proc(
	data: []u8,
	allocator := context.allocator,
) -> (
	entry: Native_History_Entry,
	ok: bool,
) {
	if len(data) > 0 && data[0] == '{' {
		ok = json.unmarshal(data, &entry, allocator = allocator) == nil
	} else {
		ok = json.unmarshal(data, &entry.cmd, allocator = allocator) == nil
	}

	return entry, ok && entry.cmd != ""
}

native_history_retain :: proc(h: ^Native_History, cmd: string) {
	if cmd == "" || (h.byte_limit > 0 && len(cmd) > h.byte_limit) {
		return
	}

	for len(native_history_window(h)) > 0 &&
	    ((h.entry_limit > 0 && len(native_history_window(h)) >= h.entry_limit) ||
			    (h.byte_limit > 0 && h.retained > h.byte_limit - len(cmd))) {
		h.retained -= len(h.ring[h.head])
		delete(h.ring[h.head])
		h.head += 1
	}

	if h.head > 1024 && h.head * 2 > len(h.ring) {
		native_history_compact(h)
	}

	append(&h.ring, strings.clone(cmd))
	h.retained += len(cmd)
}

// The retained commands, oldest first.
native_history_window :: proc(h: ^Native_History) -> []string {
	return h.ring[h.head:]
}

// Moves the window to the start of ring, so ring[:] is the window.
native_history_compact :: proc(h: ^Native_History) {
	if h.head == 0 {
		return
	}

	copy(h.ring[:], h.ring[h.head:])
	resize(&h.ring, len(h.ring) - h.head)
	h.head = 0
}

native_history_encoded_limit :: proc(bytes: int) -> int {
	// JSON permits six ASCII bytes per escaped source byte, plus the two quotes.
	if bytes <= 0 || bytes > (max(int) - 2) / 6 {
		return max(int)
	}

	return 6 * bytes + 2
}

// A lock covers the entire offset check and the subsequent reads or append.
native_history_open :: proc(path: string) -> posix.FD {
	fd := posix.open(
		strings.clone_to_cstring(path, context.temp_allocator),
		{.RDWR, .CREAT, .NOFOLLOW, .CLOEXEC, .NONBLOCK},
		transmute(posix.mode_t)posix._mode_t(0o600),
	)
	if fd < 0 {
		return -1
	}

	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISREG(st.st_mode) || st.st_uid != posix.geteuid() {
		posix.close(fd)
		return -1
	}

	// Another session holds the lock only while it appends a record. One that
	// is stuck must not freeze every prompt: give up after
	// NATIVE_HISTORY_LOCK_WAIT_MS, and this sync is skipped.
	start := time.tick_now()
	for posix.lockf(fd, .TLOCK, 0) != .OK {
		#partial switch posix.errno() {
		case .EAGAIN, .EACCES, .EINTR:
		case:
			posix.close(fd)
			return -1
		}
		if time.tick_since(start) >= NATIVE_HISTORY_LOCK_WAIT_MS * time.Millisecond {
			posix.close(fd)
			return -1
		}
		time.sleep(2 * time.Millisecond)
	}

	return fd
}

// Keep each command, including embedded newlines, on one physical record.
// Writers and readers take the same whole-file lock before appending or
// consuming new records from concurrent sessions.
native_history_sync :: proc(
	h: ^Native_History,
	record: string = "",
	meta := Native_History_Meta{},
) -> bool {
	if h.path == "" {
		if make_wayu_dir(wayu.data) != nil {
			return false
		}
		h.path = fmt.aprintf("%s/history.jsonl", wayu.data)
	}
	fd := native_history_open(h.path)
	if fd < 0 {
		return false
	}
	defer posix.close(fd)

	return native_history_sync_fd(h, fd, record, meta)
}

native_history_sync_fd :: proc(
	h: ^Native_History,
	fd: posix.FD,
	record: string,
	meta := Native_History_Meta{},
) -> bool {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		return false
	}
	if h.inode != u64(st.st_ino) || h.offset > i64(st.st_size) {
		for cmd in native_history_window(h) {delete(cmd)}
		clear(&h.ring)
		h.head = 0
		h.retained = 0
		h.offset = 0
		h.inode = u64(st.st_ino)
	}
	if posix.lseek(fd, auto_cast h.offset, .SET) < 0 {
		return false
	}
	partial := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&partial)

	if !h.scratch_ready {
		if virtual.arena_init_growing(&h.scratch) != nil {
			return false
		}
		h.scratch_ready = true
	}
	scratch := &h.scratch
	defer virtual.arena_free_all(scratch)

	arena_stop: Fail_Stop
	context.temp_allocator = fail_stop_arena(&arena_stop, scratch)

	raw_length: i64
	encoded_limit := native_history_encoded_limit(h.byte_limit)
	if encoded_limit < max(int) - NATIVE_HISTORY_META_BYTES {
		encoded_limit += NATIVE_HISTORY_META_BYTES
	}

	block: [8192]u8
	for {
		n := posix.read(fd, &block[0], len(block))
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		if n < 0 {
			return false
		}
		if n == 0 {
			break
		}
		for ch in block[:n] {
			if ch != '\n' {
				raw_length += 1
				if raw_length <= i64(encoded_limit) {
					strings.write_byte(&partial, ch)
				}

				continue
			}
			data := strings.to_string(partial)
			if raw_length <= i64(encoded_limit) {
				if entry, ok := native_history_decode(
					transmute([]u8)data,
					virtual.arena_allocator(scratch),
				); ok {
					native_history_retain(h, entry.cmd)
				}
			}
			h.offset += raw_length + 1
			raw_length = 0
			virtual.arena_free_all(scratch)
			strings.builder_reset(&partial)
		}
	}
	if len(record) == 0 || record[0] == ' ' {
		return true
	}
	encoded: []u8
	err: json.Marshal_Error
	if meta.time > 0 {
		entry := Native_History_Entry{record, meta.time, meta.duration_ms, meta.exit}
		encoded, err = json.marshal(entry, allocator = context.temp_allocator)
	} else {
		encoded, err = json.marshal(record, allocator = context.temp_allocator)
	}
	if err != nil {
		return false
	}
	// Replace an incomplete trailing record left by an interrupted writer.
	// Without one the read stopped at the end of the file, where the record
	// goes.
	if raw_length > 0 &&
	   (posix.lseek(fd, auto_cast h.offset, .SET) < 0 ||
			   posix.ftruncate(fd, auto_cast h.offset) != .OK) {
		return false
	}
	line := fmt.tprintf("%s\n", string(encoded))
	for remaining := transmute([]u8)line; len(remaining) > 0; {
		n := posix.write(fd, raw_data(remaining), c.size_t(len(remaining)))
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		if n <= 0 {
			return false
		}
		remaining = remaining[n:]
	}
	h.offset += i64(len(line))
	native_history_retain(h, record)
	return true
}

// Offsets identify physical JSONL records. Walking an old page reads one block at a time
// and materializes only the candidate currently being decoded. The current editable line
// has a distinct lifetime from the history window.
native_history_page :: proc(
	h: ^Native_History,
	from: i64,
	backwards: bool,
	query := "",
) -> (
	cmd: string,
	start, end: i64,
	found: bool,
) {
	fd := native_history_open(h.path)
	if fd < 0 {
		return
	}
	defer posix.close(fd)

	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		return
	}

	pos := from
	if h.inode != u64(st.st_ino) || h.offset != i64(st.st_size) {
		restart :=
			h.inode != u64(st.st_ino) ||
			h.offset > i64(st.st_size) ||
			from == h.offset && backwards
		if !native_history_sync_fd(h, fd, "") {
			return
		}

		if restart {
			pos = h.offset if backwards else 0
		}
	}

	pos = clamp(pos, i64(0), h.offset)
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {
		return
	}
	defer virtual.arena_destroy(&scratch)

	result_allocator := context.temp_allocator
	arena_stop: Fail_Stop
	context.temp_allocator = fail_stop_arena(&arena_stop, &scratch)
	block: [8192]u8
	for (backwards && pos > 0) || (!backwards && pos < h.offset) {
		start, end = pos, pos
		if backwards {
			end = pos
			seek := pos - 1
			scan: for seek > 0 {
				base := max(i64(0), seek - len(block))
				n := int(seek - base)
				if posix.pread(fd, &block[0], auto_cast n, auto_cast base) != n {
					return
				}

				#reverse for ch, j in block[:n] {
					if ch == '\n' {
						start = base + i64(j) + 1
						break scan
					}
				}

				seek = base
				start = seek
			}

			if pos == 1 {
				start = 0
			}

			pos = start
		} else {
			seek := pos
			forward_scan: for seek < h.offset {
				n := int(min(i64(len(block)), h.offset - seek))
				if posix.pread(fd, &block[0], auto_cast n, auto_cast seek) != n {
					return
				}

				for ch, j in block[:n] {
					if ch == '\n' {
						end = seek + i64(j) + 1
						break forward_scan
					}
				}

				seek += i64(n)
			}

			if end <= start {
				return
			}

			pos = end
		}

		n := int(end - start - 1)
		if n <= 0 {
			continue
		}
		// Recall reaches records too large for the in-memory window, but not
		// one so large that reading it whole would be the problem.
		if n > NATIVE_HISTORY_RECORD_BYTES_MAX {
			continue
		}

		virtual.arena_free_all(&scratch)
		alloc := virtual.arena_allocator(&scratch)
		data := make([]u8, n, alloc)
		count := 0
		for count < n {
			got := posix.pread(
				fd,
				&data[count],
				auto_cast (n - count),
				auto_cast (start + i64(count)),
			)
			if got < 0 && posix.errno() == .EINTR {
				continue
			}

			if got <= 0 {
				return
			}

			count += int(got)
		}

		if entry, ok := native_history_decode(data, alloc);
		   ok && strings.contains(entry.cmd, query) {
			return strings.clone(entry.cmd, result_allocator), start, end, true
		}
	}

	return
}

// Shell history is a read-only suggestion source. Recall and recording retain
// their native session semantics and never rewrite the launching shell's file.
native_read_shell_history :: proc(byte_limit, entry_limit: int) -> []string {
	path := os.get_env("HISTFILE", context.temp_allocator)
	switch wayu.shell_ext {
	case "zsh", "bash":
		if path == "" {
			path = fmt.tprintf("%s/.%s_history", wayu.home, wayu.shell_ext)
		}
	case "fish":
		root := os.get_env("XDG_DATA_HOME", context.temp_allocator)
		if root == "" {
			root = fmt.tprintf("%s/.local/share", wayu.home)
		}

		name := os.get_env("fish_history", context.temp_allocator)
		if name == "" {
			name = "fish"
		}

		path = fmt.tprintf("%s/fish/%s_history", root, name)
	case:
		return nil
	}

	if !os.is_file(path) {
		return nil
	}

	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.NONBLOCK, .CLOEXEC})
	if fd < 0 {
		return nil
	}
	defer posix.close(fd)

	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISREG(st.st_mode) {
		return nil
	}

	reader := Foreign_History_Reader {
		history = {byte_limit = byte_limit, entry_limit = entry_limit},
		record = strings.builder_make(context.allocator),
	}
	defer strings.builder_destroy(&reader.record)

	line := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&line)

	block: [8192]u8
	limit := native_history_encoded_limit(byte_limit)
	long := false
	for {
		n := posix.read(fd, &block[0], len(block))
		if n < 0 && posix.errno() == .EINTR {
			continue
		}

		if n <= 0 {
			break
		}

		for ch in block[:n] {
			if ch == '\n' {
				foreign_history_line(&reader, strings.to_string(line), long)
				strings.builder_reset(&line)
				long = false
			} else if len(line.buf) < limit {
				strings.write_byte(&line, ch)
			} else {
				long = true
				// Keep the last byte for zsh's physical-line continuation.
				line.buf[len(line.buf) - 1] = ch
			}
		}
	}
	if len(line.buf) > 0 || long {
		foreign_history_line(&reader, strings.to_string(line), long)
	}

	foreign_history_flush(&reader)
	// The caller frees the returned slice, so it must start the allocation.
	native_history_compact(&reader.history)
	return reader.history.ring[:]
}

Foreign_History_Reader :: struct {
	history:                                     Native_History,
	record:                                      strings.Builder,
	discarded, continued, timestamped, has_line: bool,
}

foreign_history_append :: proc(r: ^Foreign_History_Reader, value: string) {
	if r.history.byte_limit > 0 && len(value) > r.history.byte_limit - len(r.record.buf) {
		r.discarded = true
	}

	if !r.discarded {
		strings.write_string(&r.record, value)
	}
}

foreign_history_flush :: proc(r: ^Foreign_History_Reader) {
	cmd := strings.to_string(r.record)
	if !r.discarded && cmd != "" && cmd[0] != ' ' && !strings.contains(cmd, "\x00") {
		native_history_retain(&r.history, cmd)
	}

	strings.builder_reset(&r.record)
	r.discarded, r.has_line, r.continued = false, false, false
}

foreign_history_line :: proc(r: ^Foreign_History_Reader, line: string, long: bool) {
	cmd := line
	switch wayu.shell_ext {
	case "bash":
		if len(cmd) > 1 && cmd[0] == '#' && all_digits(cmd[1:]) && !long {
			foreign_history_flush(r)
			r.timestamped = true
			return
		}

		if r.has_line {
			foreign_history_append(r, "\n")
		}

		r.discarded = r.discarded || long
		foreign_history_append(r, cmd)
		r.has_line = true
		if !r.timestamped {
			foreign_history_flush(r)
		}
	case "fish":
		if !strings.has_prefix(cmd, "- cmd: ") {
			return
		}

		r.discarded = long
		for j := 7; j < len(cmd); j += 1 {
			if cmd[j] == '\\' && j + 1 < len(cmd) && (cmd[j + 1] == 'n' || cmd[j + 1] == '\\') {
				j += 1
				foreign_history_append(r, "\n" if cmd[j] == 'n' else "\\")
			} else {
				foreign_history_append(r, cmd[j:j + 1])
			}
		}

		foreign_history_flush(r)
	case "zsh":
		if !r.continued && strings.has_prefix(cmd, ": ") {
			meta, sep, body := strings.partition(cmd[2:], ";")
			start, colon, duration := strings.partition(meta, ":")
			if sep != "" && colon != "" && all_digits(start) && all_digits(duration) {
				cmd = body
			}
		}

		r.discarded = r.discarded || long
		r.continued = strings.has_suffix(cmd, "\\")
		if r.continued {
			cmd = cmd[:len(cmd) - 1]
		}

		if !utf8.valid_string(cmd) && strings.index_byte(cmd, 0x83) >= 0 {
			for j := 0; j < len(cmd); j += 1 {
				ch := cmd[j]
				if ch == 0x83 && j + 1 < len(cmd) {
					j += 1; ch = cmd[j] ~ 0x20
				}

				foreign_history_append(r, string([]u8{ch}))
			}
		} else {
			foreign_history_append(r, cmd)
		}

		if r.continued {
			foreign_history_append(r, "\n")
		} else {
			foreign_history_flush(r)
		}
	}
}

// A line that passes a secret value on the command line: any statement whose
// first word is `wayu` (or a path ending in `/wayu`) and that contains the
// words `const` and `--secret` or `--run-only`. Unparseable lines that
// contain one of those flags are treated as sensitive too.
native_history_is_sensitive :: proc(line: string) -> bool {
	if !strings.contains(line, "--secret") && !strings.contains(line, "--run-only") {
		return false
	}

	parts := shell_parse_statements(line, .POSIX)
	defer shell_statements_destroy(&parts)

	for part in parts {
		if part.error != "" {
			return true
		}

		// Operators (`;`, `&&`, `|`, ...) end a command inside one statement.
		start := 0
		tokens := part.tokens[:]
		for i := 0; i <= len(tokens); i += 1 {
			if i < len(tokens) && tokens[i].kind != .Op {
				continue
			}
			if native_history_command_is_sensitive(tokens[start:i]) {
				return true
			}
			start = i + 1
		}
	}

	return false
}

@(private = "file")
native_history_command_is_sensitive :: proc(tokens: []ShellToken) -> bool {
	if len(tokens) == 0 {
		return false
	}

	first := tokens[0].word.text
	if first != "wayu" && !strings.has_suffix(first, "/wayu") {
		return false
	}

	has_const, has_flag := false, false
	for token in tokens[1:] {
		text := token.word.text
		if text == "--secret" || text == "--run-only" {
			has_flag = true
		} else if native_history_is_constants_name(text) {
			has_const = true
		}
	}

	return has_const && has_flag
}

// Every name of the constants command in WAYU_COMMAND_SPECS (const, constants, env).
@(private = "file")
native_history_is_constants_name :: proc(word: string) -> bool {
	for spec in WAYU_COMMAND_SPECS {
		if spec.command != .CONSTANTS {
			continue
		}
		for name in spec.names {
			if name == word {
				return true
			}
		}
	}

	return false
}
