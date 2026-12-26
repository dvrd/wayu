package wayu

import "core:c"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

Native_Edit :: struct {
	line:   string,
	cursor: int,
}
Native_Edit_Change :: struct {
	previous, next:                  ^Native_Edit_Change,
	at, before_cursor, after_cursor: int,
	removed, inserted:               string,
}

Native_Editor :: struct {
	using edit:                 Native_Edit,
	buffer:                     [dynamic]u8,
	first, last, applied:       ^Native_Edit_Change,
	retained_bytes, undo_limit: int,
	matches:                    [dynamic]string,
	match:                      int,
	has_matches:                bool,
	sources:                    Native_Suggest_Sources,
	hint_style:                 string,
	all_matches:                bool,
	vi:                         bool,
	pending_byte:               int,
	// Set by the Ctrl-R picker: the next key is Enter, past every binding.
	submit:                     bool,
	highlight:                  Native_Highlight,
	operator:                   string,
	row:                        int,
	// Written with the next redraw, in the same write: each separate
	// write to the terminal is a system call on the way to the prompt.
	out_prefix, out_suffix:     string,
}

native_edit_drop :: proc(e: ^Native_Editor, change: ^Native_Edit_Change) {
	if change.previous == nil {
		e.first = change.next
	} else {
		change.previous.next = change.next
	}

	if change.next == nil {
		e.last = change.previous
	} else {
		change.next.previous = change.previous
	}

	if e.applied == change {
		e.applied = change.previous
	}

	e.retained_bytes -= size_of(Native_Edit_Change) + len(change.removed) + len(change.inserted)
	delete(change.removed)
	delete(change.inserted)
	free(change)
}

native_edit_destroy :: proc(e: ^Native_Editor) {
	for e.last != nil {native_edit_drop(e, e.last)}

	delete(e.buffer)
	native_suggest_query_destroy(&e.sources.atuin)
	native_suggest_query_destroy(&e.sources.commands)
}

native_edit_apply :: proc(e: ^Native_Editor, start, end: int, text: string, cursor: int) {
	old_len := len(e.buffer)
	n := old_len - (end - start) + len(text)
	if n > old_len {
		resize(&e.buffer, n)
	}

	copy(e.buffer[start + len(text):n], e.buffer[end:old_len])
	copy(e.buffer[start:start + len(text)], transmute([]u8)text)
	resize(&e.buffer, n)
	e.line = string(e.buffer[:])
	e.cursor = cursor
	e.has_matches = false
}

// The longest line the editor holds: the largest record history recalls, so
// any recalled command fits. An edit past it rings the bell and changes
// nothing (repeated pastes used to grow the line without a limit).
NATIVE_EDIT_LINE_BYTES_MAX :: NATIVE_HISTORY_RECORD_BYTES_MAX

native_edit_replace :: proc(e: ^Native_Editor, start, end: int, text: string) {
	if len(e.line) - (end - start) + len(text) > NATIVE_EDIT_LINE_BYTES_MAX {
		write_all_fd(2, "\a")
		return
	}

	for e.last != e.applied {native_edit_drop(e, e.last)}

	bytes := size_of(Native_Edit_Change) + end - start + len(text)
	for e.first != nil && e.undo_limit > 0 && bytes > e.undo_limit - e.retained_bytes {
		native_edit_drop(e, e.first)
	}

	if e.undo_limit > 0 && bytes > e.undo_limit {
		// This edit cannot have an undo record. Forget earlier edits whose offsets assumed it.
		native_edit_apply(e, start, end, text, start + len(text))
		return
	}

	change := new(Native_Edit_Change)
	change^ = {
		previous      = e.last,
		at            = start,
		removed       = strings.clone(e.line[start:end]),
		inserted      = strings.clone(text),
		before_cursor = e.cursor,
		after_cursor  = start + len(text),
	}

	if e.last != nil {
		e.last.next = change
	} else {
		e.first = change
	}

	e.last, e.applied = change, change
	e.retained_bytes += bytes
	native_edit_apply(e, start, end, change.inserted, change.after_cursor)
}

native_edit_undo :: proc(e: ^Native_Editor) {
	change := e.applied
	if change == nil {
		return
	}

	change.after_cursor = e.cursor
	native_edit_apply(
		e,
		change.at,
		change.at + len(change.inserted),
		change.removed,
		change.before_cursor,
	)
	e.applied = change.previous
}

native_edit_redo :: proc(e: ^Native_Editor) {
	change := e.first if e.applied == nil else e.applied.next
	if change == nil {
		return
	}

	change.before_cursor = e.cursor
	native_edit_apply(
		e,
		change.at,
		change.at + len(change.removed),
		change.inserted,
		change.after_cursor,
	)
	e.applied = change
}

native_back :: proc(e: Native_Edit) -> int {
	if e.cursor == 0 {
		return 0
	}
	_, width := utf8.decode_last_rune(transmute([]u8)e.line[:e.cursor])
	return e.cursor - max(width, 1)
}
native_forward :: proc(e: Native_Edit) -> int {
	if e.cursor >= len(e.line) {
		return len(e.line)
	}
	_, width := utf8.decode_rune_in_string(e.line[e.cursor:])
	return e.cursor + max(width, 1)
}

native_editor_redraw :: proc(
	draw: ^virtual.Arena,
	e: ^Native_Editor,
	s: ^Native_Session,
	prompt, hint, right: string,
) {
	virtual.arena_free_all(draw)
	arena_stop: Fail_Stop
	context.temp_allocator = fail_stop_arena(&arena_stop, draw)
	e.highlight = native_highlight_init(s)
	native_highlight_line(&e.highlight, s, e.line)
	native_display(e, prompt, hint, right)
	e.highlight = {}
}

native_display :: proc(e: ^Native_Editor, prompt, hint: string, right := "") {
	width := 80
	if cols, _, ok := terminal_size(2); ok && cols >= 2 {
		width = cols
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, e.out_prefix)
	strings.write_string(&b, "\r")
	if e.row > 0 {
		fmt.sbprintf(&b, "\x1b[%dA", e.row)
	}
	strings.write_string(&b, "\x1b[J")
	row, col, at_row, at_col := 0, 0, 0, 0
	prompt_row := 0
	ink := ""
	mate := -1
	if e.highlight.styles != nil && e.highlight.match_style != "" {
		if idx, ok := e.highlight.pairs[e.cursor]; ok {
			mate = idx
		}
	}
	for part, i in ([4]string{prompt, e.line[:e.cursor], e.line[e.cursor:], hint}) {
		if i == 1 {
			prompt_row = row
		}
		if i == 2 {
			at_row, at_col = row, col
		}
		if i == 3 {
			if ink != "" {
				strings.write_string(&b, "\x1b[0m")
			}
			if hint != "" {
				strings.write_string(&b, e.hint_style)
			}
		}
		for pos := 0; pos < len(part); {
			if i == 0 && strings.has_prefix(part[pos:], "\x1b[") {
				end := pos + 2
				for end < len(part) &&
				    ((part[end] >= '0' && part[end] <= '9') || part[end] == ';') {end += 1}
				if end < len(part) && part[end] == 'm' {
					strings.write_string(&b, part[pos:end + 1])
					pos = end + 1
					continue
				}
			}
			if (i == 1 || i == 2) && e.highlight.styles != nil {
				offset := pos if i == 1 else pos + e.cursor
				next := e.highlight.styles[e.highlight.colors[offset]]
				if offset == mate {
					next = e.highlight.match_style
				}
				if next != ink {
					if ink != "" {
						strings.write_string(&b, "\x1b[0m")
					}
					strings.write_string(&b, next)
					ink = next
				}
			}
			r, n := utf8.decode_rune_in_string(part[pos:])
			pos += max(1, n)
			if r == '\n' {
				strings.write_string(&b, "\r\n")
				row += 1
				col = 0
				continue
			}
			visible := r
			if r < ' ' || (r >= 0x7f && r < 0xa0) {
				visible = '�'
			}
			w := get_rune_width(visible)
			if col + w > width {
				strings.write_string(&b, "\r\n")
				row += 1
				col = 0
			}
			strings.write_rune(&b, visible)
			col += w
			if col >= width {
				strings.write_string(&b, "\r\n")
				row += 1
				col = 0
			}
		}
	}
	if right != "" && row == prompt_row && !strings.contains(right, "\n") {
		right_col := width - visible_width(right)
		if right_col > col {
			fmt.sbprintf(&b, "\x1b[0m\x1b[%dG%s", right_col + 1, right)
		}
	}
	strings.write_string(&b, "\x1b[0m\r")
	if row > at_row {
		fmt.sbprintf(&b, "\x1b[%dA", row - at_row)
	}
	if at_col > 0 {
		fmt.sbprintf(&b, "\x1b[%dC", at_col)
	}
	strings.write_string(&b, e.out_suffix)
	e.out_prefix, e.out_suffix = "", ""
	fmt.eprint(strings.to_string(b))
	e.row = at_row
}

// Bracketed pastes from xterm-style terminals end lines with CR. Turn CRLF and
// lone CR into LF so a pasted script runs line by line.
native_paste_normalize :: proc(text: string, allocator := context.temp_allocator) -> string {
	crlf, _ := strings.replace_all(text, "\r\n", "\n", allocator)
	lf, _ := strings.replace_all(crlf, "\r", "\n", allocator)

	return lf
}

native_key_byte :: proc() -> (u8, bool) {
	ch: u8
	for {
		n := posix.read(0, &ch, 1)
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		if n < 0 && posix.errno() == .EAGAIN {
			input := posix.pollfd {
				fd     = 0,
				events = {.IN},
			}

			if posix.poll(&input, 1, -1) >= 0 || posix.errno() == .EINTR {
				continue
			}
		}

		return ch, n == 1
	}
}

// Both the editor and Ctrl+R accept a bounded paste. Track the end
// marker separately so it can straddle the size limit without exposing
// overflow bytes to the key decoder as commands.
native_read_paste :: proc() -> (string, bool) {
	LIMIT :: 1 << 20
	end_marker := "\x1b[201~"
	b := strings.builder_make(context.temp_allocator)
	input := posix.pollfd {
		fd     = 0,
		events = {.IN},
	}

	matched := 0
	for {
		ready := posix.poll(&input, 1, 500)
		if ready < 0 && posix.errno() == .EINTR {
			continue
		}

		if ready <= 0 {
			break
		}

		ch, ok := native_key_byte()
		if !ok {
			return "", false
		}

		if ch != end_marker[matched] {
			strings.write_string(&b, end_marker[:min(matched, LIMIT - len(b.buf))])
			matched = 0
		}

		if ch == end_marker[matched] {
			matched += 1
			if matched == len(end_marker) {
				break
			}
		} else if len(b.buf) < LIMIT {
			strings.write_byte(&b, ch)
		}
	}

	return native_paste_normalize(strings.to_string(b)), true
}

native_key :: proc(e: ^Native_Editor) -> string {
	ch: u8
	ok := true
	if e.pending_byte >= 0 {
		ch = u8(e.pending_byte)
		e.pending_byte = -1
	} else {
		ch, ok = native_key_byte()
	}
	if !ok {
		return ""
	}
	bytes: [32]u8
	bytes[0] = ch
	n := 1
	if ch == 0x1b {
		fd := posix.pollfd {
			fd     = 0,
			events = {.IN},
		}
		if posix.poll(&fd, 1, 35) > 0 {
			bytes[n], ok = native_key_byte()
			if ok {
				n += 1
			}
			if n == 2 && bytes[1] != '[' && bytes[1] != 'O' {
				e.pending_byte = int(bytes[1])
				n = 1
			} else if n == 2 {
				// SS3 and CSI share arrow/Home/End final bytes. Consume
				// unfamiliar sequences as a unit even past the storage limit.
				bytes[1] = '['
				for posix.poll(&fd, 1, 35) > 0 {
					part, read := native_key_byte()
					if !read {
						break
					}

					if part < 0x20 || part > 0x7e {
						e.pending_byte = int(part)
						break
					}

					if n < len(bytes) {
						bytes[n] = part
						n += 1
					}

					if part >= 0x40 && !(n == 3 && part == '[') {
						break
					}
				}
			}
		}
	} else if ch >= 0xc2 && ch <= 0xf4 {
		count := 2 if ch < 0xe0 else (3 if ch < 0xf0 else 4)
		for n < count {
			bytes[n], ok = native_key_byte()
			if !ok {
				break
			}
			n += 1
		}
	}
	return strings.clone(string(bytes[:n]), context.temp_allocator)
}

@(private = "file")
native_saved_modes: posix.termios

@(private = "file")
native_editor_signal :: proc "c" (sig: posix.Signal) {
	posix.tcsetattr(0, .TCSANOW, &native_saved_modes)
	write_all_fd(2, "\x1b[?2004l")
	// The outermost registered modes, when the editor's raw mode is nested.
	terminal_raw_restore()
	posix.signal(sig, auto_cast posix.SIG_DFL)
	posix.raise(sig)
}

native_edit_line :: proc(s: ^Native_Session, h: ^Native_History) -> (string, bool) {
	// A child shares the terminal's open file description. Reset a flag it
	// may have left behind before the editor's first read.
	flags := posix.fcntl(s.tty, .GETFL)
	if flags >= 0 && flags & c.int(posix.O_NONBLOCK) != 0 {
		_ = posix.fcntl(s.tty, .SETFL, flags &~ c.int(posix.O_NONBLOCK))
	}

	native_saved_modes = s.modes
	signals := [?]posix.Signal {
		.SIGTERM,
		.SIGHUP,
		.SIGABRT,
		.SIGSEGV,
		.SIGBUS,
		.SIGILL,
		.SIGTRAP,
		.SIGFPE,
	}
	previous: [len(signals)]proc "c" (_: posix.Signal)
	for sig, i in signals {previous[i] = posix.signal(sig, native_editor_signal)}
	defer {for sig, i in signals {posix.signal(sig, previous[i])}}
	raw := s.modes
	// Redraw and picker output already use CRLF. Terminal translation
	// would turn those into CRCRLF and leave cursor tracking ambiguous.
	raw.c_oflag -= {.ONLCR}

	raw.c_lflag -= {.ECHO, .ICANON, .ISIG, .IEXTEN}
	raw.c_iflag -= {.IXON, .ICRNL}
	raw.c_cc[.VMIN] = 1
	raw.c_cc[.VTIME] = 0
	if posix.tcsetattr(0, .TCSANOW, &raw) != .OK {
		return "", false
	}
	terminal_raw_enter(0, s.modes, 2, "\x1b[?2004l")
	// Bracketed paste is switched on with the first redraw, and off with the
	// last one when Enter submits the line.
	paste_off := false
	defer {
		if !paste_off {
			fmt.eprint("\x1b[?2004l")
		}
		posix.tcsetattr(0, .TCSANOW, &s.modes)
		terminal_raw_leave()
	}
	e := Native_Editor {
		pending_byte = -1,
		undo_limit   = s.undo_bytes,
		matches      = make([dynamic]string, context.temp_allocator),
		out_prefix   = "\r\n\x1b[?2004h" if s.prompt_gap else "\x1b[?2004h",
	}
	defer native_edit_destroy(&e)

	// The drawing arena lives for the session: reserving and releasing one
	// for every prompt cost two system calls per command.
	if !s.editor_draw_ready {
		if virtual.arena_init_growing(&s.editor_draw) != nil {
			return "", false
		}
		s.editor_draw_ready = true
	}
	draw := &s.editor_draw
	defer virtual.arena_free_all(draw)

	e.hint_style = s.suggest.style
	values := native_prompt_values(s)
	if native_prompt_cache_matches(&s.prompt_cache, values) {
		values.pending = s.prompt_cache.pending
		values.version = s.prompt_cache.version
	}
	worker: Native_Prompt_Worker
	start_worker := true
	defer native_prompt_worker_close(&worker, true)
	prompt, normal_prompt, right: string
	refresh_prompt := true
	history_pos, history_end := h.offset, h.offset
	draft := ""
	completion: Native_Completion
	for {
		if !e.vi && e.cursor == len(e.line) {
			native_suggestions(&e, h, s)
		}
		hint := ""
		if !e.vi && e.cursor == len(e.line) && len(e.matches) > 0 {
			hint = e.matches[e.match][len(e.line):]
		}
		if refresh_prompt {
			prompt = native_prompt_render(s, values, false)
			normal_prompt = native_prompt_render(s, values, true)
			right = native_right_prompt(s, values)
			refresh_prompt = false
		}
		shown := normal_prompt if e.vi else prompt
		native_editor_redraw(draw, &e, s, shown, hint, right)
		if start_worker {
			// The prompt is up: write the previous command's history now, and
			// start Up/Down from the end of the history it wrote (no key has
			// been read yet).
			if native_history_flush(h) {
				history_pos, history_end = h.offset, h.offset
			}
			native_path_cache_refresh()
			worker = native_prompt_worker_start(s, values)
			start_worker = false
		}
		if e.pending_byte < 0 &&
		   !e.submit &&
		   native_prompt_wait(&worker, &values, &s.prompt_cache) {
			refresh_prompt = true
			continue
		}
		key: string
		if e.submit {
			e.submit = false
			key = "\r"
		} else {
			key = native_key(&e)
			if hint != "" && key in s.suggest.accept_keys {
				native_edit_replace(&e, e.cursor, e.cursor, hint)
				continue
			}
		}

		switch key {
		case "\x1b[103;5u":
			key = "\x07"
		case "\x1b[112;5u":
			key = "\x10"
		case "\x1b[110;5u":
			key = "\x0e"
		}

		toggle := s.prompt_options.toggle_key
		if s.prompt.format != "" &&
		   s.prompt_options.toggle_enabled &&
		   (e.line == "" || (key != "\x10" && key != "\x0e")) &&
		   len(toggle) == 2 &&
		   toggle[0] == '^' &&
		   len(key) == 1 &&
		   key[0] == (toggle[1] & 31) {
			s.minimal_prompt = !s.minimal_prompt
			refresh_prompt = true
			continue
		}
		if key == "\x0c" || key == "\x1b[108;5u" {
			fmt.eprint("\x1b[2J\x1b[H")
			e.row = 0
			continue
		}

		if e.vi && e.operator != "" {
			operator := e.operator
			e.operator = ""
			start, end := e.cursor, e.cursor
			switch key {
			case operator:
				start, end = 0, len(e.line)
			case "w", "b", "e":
				end = native_word_motion(e.line, e.cursor, key)
				if key == "e" {
					end = native_forward({e.line, end})
				}
			case "$":
				end = len(e.line)
			case "0":
				end = 0
			case:
				continue
			}
			if end < start {
				start, end = end, start
			}
			delete(s.vi_register)
			s.vi_register = strings.clone(e.line[start:end])
			if operator != "y" {
				native_edit_replace(&e, start, end, "")
				e.vi = operator != "c"
			}
			continue
		}
		if key != "\t" {
			completion = {}
		}
		switch key {
		case "\t":
			native_complete(s, &e, &completion)
		case "\x1b[3~":
			if e.cursor < len(e.line) {
				native_edit_replace(&e, e.cursor, native_forward(e.edit), "")
			}
		case "", "\x04":
			if key == "" || len(e.line) == 0 {
				fmt.eprint("\r\n")
				return "", false
			}
			if e.cursor < len(e.line) {
				native_edit_replace(&e, e.cursor, native_forward(e.edit), "")
			}
		case "\x03":
			fmt.eprint("^C\r\n")
			s.status = 130
			return "", true
		case "\r", "\n":
			if native_incomplete(e.line) {
				native_edit_replace(&e, e.cursor, e.cursor, "\n")
				continue
			}
			e.cursor = len(e.line)
			e.out_suffix = "\r\n\x1b[?2004l"
			paste_off = true
			native_editor_redraw(draw, &e, s, shown, "", right)
			return strings.clone(e.line, context.temp_allocator), true
		case "\x0e", "\x10":
			had := e.has_matches && len(e.matches) > 0
			if e.vi || e.cursor != len(e.line) || !s.suggest.enabled {
				continue
			}
			native_suggestions(&e, h, s, true)
			if had {
				n := len(e.matches)
				e.match = (e.match + (1 if key == "\x0e" else n - 1)) % n
			}
		case "\x1b[A", "\x1b[B":
			e.has_matches = false
			if key == "\x1b[A" {
				if history_pos == h.offset {
					draft = strings.clone(e.line, context.temp_allocator)
				}

				if v, start, end, ok := native_history_page(h, history_pos, true); ok {
					history_pos, history_end = start, end
					native_edit_replace(&e, 0, len(e.line), v)
				}
			} else if history_pos < h.offset {
				if v, start, end, ok := native_history_page(h, history_end, false); ok {
					history_pos, history_end = start, end
					native_edit_replace(&e, 0, len(e.line), v)
				} else {
					history_pos, history_end = h.offset, h.offset
					native_edit_replace(&e, 0, len(e.line), draft)
				}
			}
		case "\x1b[D", "\x02":
			e.cursor = native_back(e.edit)
		case "\x1b[C", "\x06":
			if e.cursor == len(e.line) && hint != "" {
				native_edit_replace(&e, e.cursor, e.cursor, hint)
			} else {
				e.cursor = native_forward(e.edit)
			}
		case "\x01", "\x1b[H", "\x1b[1~", "\x1b[7~":
			e.cursor = 0
		case "\x05", "\x1b[F", "\x1b[4~", "\x1b[8~":
			e.cursor = len(e.line)
		case "\x7f", "\x08":
			if e.cursor > 0 {
				native_edit_replace(&e, native_back(e.edit), e.cursor, "")
			}
		case "\x15":
			native_edit_replace(&e, 0, e.cursor, "")
		case "\x0b":
			native_edit_replace(&e, e.cursor, len(e.line), "")
		case "\x1f":
			native_edit_undo(&e)
		case "\x12":
			if !e.vi {
				run := native_history_search(&e, h, s)
				e.has_matches = false
				// Submit the chosen line as if Enter were pressed on it.
				e.submit = run
			} else {
				native_edit_redo(&e)
			}
		case "\x1b[200~":
			paste, ok := native_read_paste()
			if !ok {
				return "", false
			}

			native_edit_replace(&e, e.cursor, e.cursor, paste)
		case "\x1b":
			if s.vi_mode {
				e.vi = true
				if e.cursor > 0 {
					e.cursor = native_back(e.edit)
				}
			}
		case:
			if e.vi {
				switch key {
				case "i":
					e.vi = false
				case "a":
					e.cursor = native_forward(e.edit)
					e.vi = false
				case "A":
					e.cursor = len(e.line)
					e.vi = false
				case "I":
					e.cursor = 0
					e.vi = false
				case "h":
					e.cursor = native_back(e.edit)
				case "l":
					e.cursor = native_forward(e.edit)
				case "w", "b", "e":
					e.cursor = native_word_motion(e.line, e.cursor, key)
				case "0":
					e.cursor = 0
				case "$":
					e.cursor = len(e.line)
				case "d", "c", "y":
					e.operator = key
				case "p", "P":
					if s.vi_register != "" {
						at := native_forward(e.edit) if key == "p" else e.cursor
						native_edit_replace(&e, at, at, s.vi_register)
						e.cursor = native_back(e.edit)
					}
				case "x":
					if e.cursor < len(e.line) {
						end := native_forward(e.edit)
						delete(s.vi_register)
						s.vi_register = strings.clone(e.line[e.cursor:end])
						native_edit_replace(&e, e.cursor, end, "")
					}
				case "u":
					native_edit_undo(&e)
				}
			} else if key[0] >= 0x20 && key[0] != 0x7f {
				native_edit_replace(&e, e.cursor, e.cursor, key)
			}
		}
	}
}

native_word_motion :: proc(line: string, cursor: int, key: string) -> int {
	at := cursor
	word_class :: proc(s: string, at: int) -> int {
		if at >= len(s) {
			return 0
		}
		b := s[at]
		if b == ' ' || b == '\n' || b == '\t' {
			return 0
		}
		return 1 if is_env_var_char(b) || b >= 128 else 2
	}
	if key == "b" {
		if at > 0 {
			at = native_back({line, at})
		}
		for at > 0 && word_class(line, at) == 0 {at = native_back({line, at})}
		group := word_class(line, at)
		for at > 0 {
			prev := native_back({line, at})
			if word_class(line, prev) != group {
				break
			}
			at = prev
		}
		return at
	}
	if key == "w" {
		group := word_class(line, at)
		for at < len(line) && group == word_class(line, at) {at = native_forward({line, at})}
		for at < len(line) && word_class(line, at) == 0 {at = native_forward({line, at})}
		return at
	}
	at = native_forward({line, at})
	for at < len(line) && word_class(line, at) == 0 {at = native_forward({line, at})}
	group := word_class(line, at)
	for at < len(line) {
		next := native_forward({line, at})
		if next == len(line) || word_class(line, next) != group {
			break
		}
		at = next
	}
	return at
}
