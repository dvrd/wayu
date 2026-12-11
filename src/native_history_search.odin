package wayu

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:unicode"
import "core:unicode/utf8"

// Result rows the Ctrl-R picker shows below the prompt, before the status and
// query lines. A shorter terminal or history shrinks it.
NATIVE_SEARCH_ROWS :: 12

// The newest Atuin records the picker loads, and how long it waits for them
// before opening with local history only.
NATIVE_SEARCH_ATUIN_LIMIT :: 10000
NATIVE_SEARCH_ATUIN_TIMEOUT_MS :: 2000
NATIVE_SEARCH_ATUIN_MAX_BYTES :: 16 * 1024 * 1024
// How long the picker reuses Atuin's records before asking Atuin again.
NATIVE_SEARCH_ATUIN_REUSE :: 30 * time.Second

// Atuin's records for the Ctrl-R picker, kept on the session heap between
// pickers. A failed or timed-out fetch is kept as empty for as long.
Native_Atuin_Cache :: struct {
	items:   []Native_Search_Item,
	fetched: time.Time,
	valid:   bool,
}

native_atuin_cached :: proc(c: ^Native_Atuin_Cache) -> []Native_Search_Item {
	if c.valid && time.since(c.fetched) < NATIVE_SEARCH_ATUIN_REUSE {
		return c.items
	}

	native_atuin_cache_destroy(c)
	c.items = native_atuin_history(runtime.heap_allocator())
	c.fetched = time.now()
	c.valid = true
	return c.items
}

native_atuin_cache_destroy :: proc(c: ^Native_Atuin_Cache) {
	for item in c.items {delete(item.cmd, runtime.heap_allocator())}

	delete(c.items, runtime.heap_allocator())
	c^ = {}
}

// A history command and what is known about its last run: `time` 0 and
// `duration_ms` -1 when unknown, `exit` -1 when Atuin has no status.
Native_Search_Item :: struct {
	cmd:               string,
	time, duration_ms: i64,
	exit:              int,
}

// The newest NATIVE_SEARCH_FILE_BYTES_MAX of history.jsonl: Ctrl+R searches
// past the in-memory window, but a file that grew for years is not read
// whole on every search.
NATIVE_SEARCH_FILE_BYTES_MAX :: 32 * 1024 * 1024

// The native records in file order (oldest first), from the newest
// NATIVE_SEARCH_FILE_BYTES_MAX of the file, whatever the in-memory history
// window retains.
native_history_records :: proc(
	h: ^Native_History,
	allocator: mem.Allocator,
) -> []Native_Search_Item {
	if !native_history_sync(h) {
		return nil
	}

	fd := native_history_open(h.path)
	if fd < 0 {
		return nil
	}
	defer posix.close(fd)

	start := max(0, h.offset - NATIVE_SEARCH_FILE_BYTES_MAX)
	data := make([]u8, h.offset - start, allocator)
	count := 0
	for count < len(data) {
		remaining := len(data) - count
		got := posix.pread(fd, &data[count], uint(remaining), posix.off_t(start + i64(count)))
		if got < 0 && posix.errno() == .EINTR {
			continue
		}

		if got <= 0 {
			break
		}

		count += int(got)
	}

	records := make([dynamic]Native_Search_Item, allocator)
	text := string(data[:count])
	// Starting mid-file, the first line is the end of an older record.
	if start > 0 {
		if newline := strings.index_byte(text, '\n'); newline >= 0 {
			text = text[newline + 1:]
		}
	}
	for line in strings.split_lines_iterator(&text) {
		if entry, ok := native_history_decode(transmute([]u8)line, allocator); ok {
			item := Native_Search_Item{entry.cmd, entry.time, entry.duration_ms, entry.exit}
			if entry.time == 0 {
				item.duration_ms = -1
			}

			append(&records, item)
		}
	}

	return records[:]
}

// Atuin's durations: number-and-unit pairs such as `2s`, `150ms` or `1m 3s`.
native_parse_atuin_duration :: proc(text: string) -> (ms: i64, ok: bool) {
	rest := strings.trim_space(text)
	if rest == "" {
		return -1, false
	}

	for rest != "" {
		digits := 0
		for digits < len(rest) && rest[digits] >= '0' && rest[digits] <= '9' {digits += 1}

		unit := digits
		for unit < len(rest) && rest[unit] != ' ' && (rest[unit] < '0' || rest[unit] > '9') {
			unit += 1
		}

		if digits == 0 {
			return -1, false
		}

		n, _ := strconv.parse_i64(rest[:digits])
		switch rest[digits:unit] {
		case "ns":
		case "us", "µs":
		case "ms":
			ms += n
		case "s":
			ms += n * 1000
		case "m":
			ms += n * 60_000
		case "h":
			ms += n * 3_600_000
		case "d":
			ms += n * 86_400_000
		case:
			return -1, false
		}

		rest = strings.trim_left_space(rest[unit:])
	}

	return ms, true
}

// `YYYY-MM-DD HH:MM:SS` in UTC as Unix seconds, or 0.
native_parse_utc_time :: proc(text: string) -> i64 {
	if len(text) != 19 ||
	   text[4] != '-' ||
	   text[7] != '-' ||
	   text[10] != ' ' ||
	   text[13] != ':' ||
	   text[16] != ':' {
		return 0
	}

	parts: [6]int
	starts := [6]int{0, 5, 8, 11, 14, 17}
	for &part, i in parts {
		at := starts[i]
		n := 4 if i == 0 else 2
		value, ok := strconv.parse_int(text[at:at + n], 10)
		if !ok {
			return 0
		}

		part = value
	}

	t, ok := time.components_to_time(parts[0], parts[1], parts[2], parts[3], parts[4], parts[5])
	return time.to_unix_seconds(t) if ok else 0
}

// Atuin's newest records, newest first, with their time, duration and exit
// status when this Atuin can print them in UTC.
native_atuin_history :: proc(allocator: mem.Allocator) -> []Native_Search_Item {
	if script_find_on_path("atuin") == "" {
		return nil
	}

	marker := fmt.tprintf("\x1ewayu-%x~", rand.uint64())
	limit := fmt.tprint(NATIVE_SEARCH_ATUIN_LIMIT)
	format := strings.concatenate(
		{marker, "{time}\x1f{duration}\x1f{exit}\x1f{command}", marker},
		context.temp_allocator,
	)
	search := [?]string {
		"atuin",
		"search",
		"--filter-mode",
		"global",
		"--limit",
		limit,
		"--timezone",
		"utc",
		"--format",
		format,
	}
	// A stalled Atuin must not hold the prompt: past the deadline the picker
	// opens with local history only.
	r := run_command_timeout(
		search[:],
		NATIVE_SEARCH_ATUIN_TIMEOUT_MS,
		max_capture = NATIVE_SEARCH_ATUIN_MAX_BYTES,
	)
	defer command_result_destroy(&r)

	if !r.ok && !r.timed_out {
		// Atuin before --timezone: commands only.
		command_result_destroy(&r)
		format = strings.concatenate(
			{marker, "\x1f\x1f\x1f{command}", marker},
			context.temp_allocator,
		)
		plain := [?]string {
			"atuin",
			"search",
			"--filter-mode",
			"global",
			"--limit",
			limit,
			"--format",
			format,
		}
		r = run_command_timeout(
			plain[:],
			NATIVE_SEARCH_ATUIN_TIMEOUT_MS,
			max_capture = NATIVE_SEARCH_ATUIN_MAX_BYTES,
		)
	}

	if !r.ok {
		return nil
	}

	return native_parse_atuin_records(r.stdout, marker, allocator)
}

// Records of `atuin search --format MARKER<fields>MARKER`, newest first. Only
// a record with both markers counts: output cut at the capture limit ends in
// an incomplete record, which must never become a runnable command.
native_parse_atuin_records :: proc(
	output, marker: string,
	allocator: mem.Allocator,
) -> []Native_Search_Item {
	bodies := make([dynamic]string, context.temp_allocator)
	rest := output
	for strings.has_prefix(rest, marker) {
		end := strings.index(rest[len(marker):], marker)
		if end < 0 {
			break
		}

		append(&bodies, rest[len(marker):len(marker) + end])
		rest = strings.trim_prefix(rest[2 * len(marker) + end:], "\n")
	}

	results := make([dynamic]Native_Search_Item, allocator)
	// Atuin prints the selected records oldest first.
	#reverse for body in bodies {
		fields := strings.split_n(body, "\x1f", 4, context.temp_allocator)
		if len(fields) != 4 {
			continue
		}

		item := Native_Search_Item {
			cmd         = strings.clone(fields[3], allocator),
			time        = native_parse_utc_time(fields[0]),
			duration_ms = -1,
			exit        = -1,
		}
		if ms, ok := native_parse_atuin_duration(fields[1]); ok {
			item.duration_ms = ms
		}

		if code, ok := strconv.parse_int(fields[2]); ok {
			item.exit = code
		}

		append(&results, item)
	}

	return results[:]
}

// Distinct commands, newest first: Wayu's history, then the launching shell's,
// then Atuin's when it is configured. A command keeps its newest position.
native_search_candidates :: proc(
	h: ^Native_History,
	s: ^Native_Session,
	allocator: mem.Allocator,
) -> []Native_Search_Item {
	seen := make(map[string]bool, allocator)
	list := make([dynamic]Native_Search_Item, allocator)
	add :: proc(
		list: ^[dynamic]Native_Search_Item,
		seen: ^map[string]bool,
		item: Native_Search_Item,
	) {
		if item.cmd == "" || item.cmd[0] == ' ' || item.cmd in seen^ {
			return
		}

		seen^[item.cmd] = true
		append(list, item)
	}

	native := native_history_records(h, allocator)
	#reverse for item in native {add(&list, &seen, item)}

	shell := h.shell_commands
	if shell == nil {
		context.allocator = allocator
		shell = native_read_shell_history(s.history_bytes, s.history_entries)
	}

	#reverse for cmd in shell {add(&list, &seen, {cmd = cmd, duration_ms = -1, exit = -1})}

	if s.suggest.atuin {
		for item in native_atuin_cached(&s.atuin_cache) {add(&list, &seen, item)}
	}

	return list[:]
}

native_search_rune_eq :: proc(a, b: rune, fold: bool) -> bool {
	return a == b || (fold && unicode.to_lower(a) == unicode.to_lower(b))
}

// The end of `term` matched at byte `at` of `text`, or -1.
native_search_match_at :: proc(text: string, at: int, term: string, fold: bool) -> int {
	pos := at
	for want in term {
		if pos >= len(text) {
			return -1
		}

		got, n := utf8.decode_rune_in_string(text[pos:])
		if !native_search_rune_eq(got, want, fold) {
			return -1
		}

		pos += max(n, 1)
	}

	return pos
}

// Each space-separated term must match, as a substring or else as an
// in-order subsequence. A term with an uppercase letter is case-sensitive.
// Tier 0: every term is a substring. Tier 1: some term matched fuzzily.
// `marks`, when given, flags the bytes of `text` the terms matched.
native_search_match :: proc(
	text: string,
	terms: []string,
	marks: []bool = nil,
) -> (
	tier: int,
	ok: bool,
) {
	for term in terms {
		fold := true
		for r in term {
			if unicode.is_upper(r) {
				fold = false
				break
			}
		}

		found := false
		for at := 0; at < len(text); at += 1 {
			if end := native_search_match_at(text, at, term, fold); end >= 0 {
				for i in at ..< end {
					if marks != nil {
						marks[i] = true
					}
				}

				found = true
				break
			}
		}

		if found {
			continue
		}

		tier = 1
		pos := 0
		for want in term {
			hit := false
			for pos < len(text) {
				got, n := utf8.decode_rune_in_string(text[pos:])
				n = max(n, 1)
				if native_search_rune_eq(got, want, fold) {
					for i in pos ..< pos + n {
						if marks != nil {
							marks[i] = true
						}
					}

					hit = true
				}

				pos += n
				if hit {
					break
				}
			}

			if !hit {
				return 1, false
			}
		}
	}

	return tier, true
}

// Fills `results` with the indexes of the candidates matching `query`,
// substring matches first, each tier in candidate order. `previous`, when
// given, holds the results of a query `query` extends: a longer query only
// narrows the matches, so only those candidates are tested again. It may
// alias `results`.
native_search_filter :: proc(
	results: ^[dynamic]int,
	candidates: []Native_Search_Item,
	query: string,
	previous: []int = nil,
) {
	terms := strings.fields(query, context.temp_allocator)
	fuzzy := make([dynamic]int, context.temp_allocator)
	if previous != nil {
		order := slice.clone(previous, context.temp_allocator)
		slice.sort(order)
		clear(results)
		for i in order {
			if tier, ok := native_search_match(candidates[i].cmd, terms); ok {
				append(results if tier == 0 else &fuzzy, i)
			}
		}
	} else {
		clear(results)
		for item, i in candidates {
			if tier, ok := native_search_match(item.cmd, terms); ok {
				append(results if tier == 0 else &fuzzy, i)
			}
		}
	}

	append(results, ..fuzzy[:])
}

// One display line of a command: newlines as ↵, other controls as �, cut with
// … at `width` columns. Matched bytes take `match_style` over `base`.
native_search_write_command :: proc(
	b: ^strings.Builder,
	cmd: string,
	marks: []bool,
	width: int,
	base, match_style: string,
) {
	col := 0
	ink := base
	strings.write_string(b, base)
	for pos := 0; pos < len(cmd); {
		r, n := utf8.decode_rune_in_string(cmd[pos:])
		n = max(n, 1)
		visible := r
		switch {
		case r == '\n':
			visible = '↵'
		case r == '\t':
			visible = ' '
		case r < ' ' || (r >= 0x7f && r < 0xa0) || r == utf8.RUNE_ERROR:
			visible = '�'
		}

		w := get_rune_width(visible)
		if col + w > width || (col + w == width && pos + n < len(cmd)) {
			if ink != base {
				strings.write_string(b, "\x1b[0m")
				strings.write_string(b, base)
				ink = base
			}

			strings.write_string(b, "…")
			break
		}

		next := match_style if marks[pos] && match_style != "" else base
		if next != ink {
			strings.write_string(b, "\x1b[0m")
			strings.write_string(b, base)
			if next != base {
				strings.write_string(b, next)
			}

			ink = next
		}

		strings.write_rune(b, visible)
		col += w
		pos += n
	}

	if ink != "" {
		strings.write_string(b, "\x1b[0m")
	}
}

native_format_duration :: proc(ms: i64) -> string {
	switch {
	case ms < 1000:
		return fmt.tprintf("%dms", ms)
	case ms < 60_000:
		return fmt.tprintf("%ds", ms / 1000)
	case ms < 3_600_000:
		return fmt.tprintf("%dm", ms / 60_000)
	case ms < 86_400_000:
		return fmt.tprintf("%dh", ms / 3_600_000)
	}

	return fmt.tprintf("%dd", ms / 86_400_000)
}

native_format_ago :: proc(seconds: i64) -> string {
	n := max(seconds, 0)
	switch {
	case n < 60:
		return fmt.tprintf("%ds ago", n)
	case n < 3600:
		return fmt.tprintf("%dm ago", n / 60)
	case n < 86_400:
		return fmt.tprintf("%dh ago", n / 3600)
	case n < 7 * 86_400:
		return fmt.tprintf("%dd ago", n / 86_400)
	case n < 365 * 86_400:
		return fmt.tprintf("%dw ago", n / (7 * 86_400))
	}

	return fmt.tprintf("%dy ago", n / (365 * 86_400))
}

// Columns before a command: its duration, red when it failed, and how long
// ago it ran. Blank where the record does not say.
NATIVE_SEARCH_COLUMNS :: 17

native_search_write_columns :: proc(
	b: ^strings.Builder,
	item: Native_Search_Item,
	now: i64,
	color: bool,
) {
	duration := native_format_duration(item.duration_ms) if item.duration_ms >= 0 else ""
	ago := native_format_ago(now - item.time) if item.time > 0 else ""
	failed := item.duration_ms >= 0 && item.exit != 0 && item.exit != -1
	if color {
		strings.write_string(b, "\x1b[31m" if failed else "\x1b[2m")
	}

	fmt.sbprintf(b, "%6s", duration)
	if color {
		strings.write_string(b, "\x1b[0m\x1b[2m")
	}

	fmt.sbprintf(b, "  %7s  ", ago)
	if color {
		strings.write_string(b, "\x1b[0m")
	}
}

// Ctrl-R opens an inline picker below the prompt: the distinct history
// commands, newest nearest the query line, with each one's duration and age
// when known. Typing filters them (all terms, substring matches first, then
// fuzzy ones); Up/Down select. Enter returns true to run the selection, Tab
// puts it on the editable line. Esc, Ctrl-C and Ctrl-G restore the line as it
// was.
native_history_search :: proc(
	e: ^Native_Editor,
	h: ^Native_History,
	s: ^Native_Session,
) -> (
	run: bool,
) {
	data: virtual.Arena
	if virtual.arena_init_growing(&data) != nil {
		return
	}
	defer virtual.arena_destroy(&data)

	frame: virtual.Arena
	if virtual.arena_init_growing(&frame) != nil {
		return
	}
	defer virtual.arena_destroy(&frame)

	arena_stop: Fail_Stop
	context.temp_allocator = fail_stop_arena(&arena_stop, &frame)
	candidates := native_search_candidates(h, s, virtual.arena_allocator(&data))

	query_buf := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&query_buf)

	strings.write_string(&query_buf, e.line)
	results := make([dynamic]int)
	defer delete(results)

	// The query `results` was last filtered for.
	last_query := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&last_query)

	color := CURRENT_COLOR_PROFILE != .ASCII
	selected, scroll := 0, 0
	// Rows between the picker's first row and the cursor.
	cursor_row := e.row
	filtered := false
	defer {
		fmt.eprint("\r")
		if cursor_row > 0 {
			fmt.eprintf("\x1b[%dA", cursor_row)
		}

		fmt.eprint("\x1b[J")
		e.row = 0
	}

	for {
		virtual.arena_free_all(&frame)
		query := strings.to_string(query_buf)
		if !filtered {
			last := strings.to_string(last_query)
			// A query that extends the last one narrows its results.
			narrowing := last != "" && strings.has_prefix(query, last)
			native_search_filter(&results, candidates, query, results[:] if narrowing else nil)
			strings.builder_reset(&last_query)
			strings.write_string(&last_query, query)
			selected, scroll, filtered = 0, 0, true
		}

		width, height := 80, 24
		if cols, rows, ok := terminal_size(2); ok && cols >= 8 && rows >= 3 {
			width, height = cols, rows
		}

		// At least one result row, so Enter never runs a choice it did not show.
		rows := max(1, min(NATIVE_SEARCH_ROWS, len(candidates), height - 3))
		columns := width >= 40
		now := time.to_unix_seconds(time.now())
		selected = clamp(selected, 0, max(0, len(results) - 1))
		scroll = clamp(scroll, max(0, selected - rows + 1), selected)

		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "\x1b[?25l\r")
		if cursor_row > 0 {
			fmt.sbprintf(&b, "\x1b[%dA", cursor_row)
		}

		strings.write_string(&b, "\x1b[J")
		// The newest shown result sits on the last row, next to the query.
		for r in 0 ..< rows {
			i := scroll + rows - 1 - r
			if i < len(results) {
				item := candidates[results[i]]
				cmd := item.cmd
				marks := make([]bool, len(cmd), context.temp_allocator)
				terms := strings.fields(query, context.temp_allocator)
				native_search_match(cmd, terms, marks)
				current := i == selected
				if current {
					strings.write_string(&b, "\x1b[1;35m❯\x1b[0m " if color else "> ")
				} else {
					strings.write_string(&b, "  ")
				}

				if columns {
					native_search_write_columns(&b, item, now, color)
				}

				native_search_write_command(
					&b,
					cmd,
					marks,
					width - 3 - (NATIVE_SEARCH_COLUMNS if columns else 0),
					"\x1b[1m" if current && color else "",
					"\x1b[4;36m" if color else "",
				)
			} else if r == rows - 1 && len(results) == 0 {
				empty :: "No matching history"
				strings.write_string(&b, "  ")
				native_search_write_command(
					&b,
					empty,
					make([]bool, len(empty), context.temp_allocator),
					width - 3,
					"\x1b[2m" if color else "",
					"",
				)
			}

			strings.write_string(&b, "\r\n")
		}

		status := fmt.tprintf(
			"  %d/%d  %s select  Enter run  Tab edit  Esc cancel",
			len(results),
			len(candidates),
			"↑↓" if color else "Up/Down",
		)
		if visible_width(status) >= width {
			status = fmt.tprintf("  %d/%d", len(results), len(candidates))
		}

		native_search_write_command(
			&b,
			status,
			make([]bool, len(status), context.temp_allocator),
			width - 1,
			"\x1b[2m" if color else "",
			"",
		)
		strings.write_string(&b, "\r\n")
		strings.write_string(&b, "\x1b[1;35m❯\x1b[0m " if color else "> ")
		shown := strings.to_string(query_buf)
		// The query's tail that fits, found in one pass from its end.
		fits, cut := 0, len(shown)
		for cut > 0 {
			r, n := utf8.decode_last_rune_in_string(shown[:cut])
			w := get_rune_width(r)
			if fits + w > width - 3 {
				break
			}

			fits += w
			cut -= max(n, 1)
		}

		shown = shown[cut:]

		native_search_write_command(
			&b,
			shown,
			make([]bool, len(shown), context.temp_allocator),
			width - 3,
			"",
			"",
		)
		strings.write_string(&b, "\x1b[?25h")
		fmt.eprint(strings.to_string(b))
		cursor_row = rows + 1

		key := native_key(e)
		switch key {
		case "\r", "\n", "\t":
			if selected < len(results) {
				native_edit_replace(e, 0, len(e.line), candidates[results[selected]].cmd)
				return key != "\t"
			}

			return
		case "", "\x1b", "\x03", "\x07":
			return
		case "\x04":
			if len(query_buf.buf) == 0 {
				return
			}

		case "\x1b[A", "\x10", "\x12":
			selected = min(selected + 1, max(0, len(results) - 1))
		case "\x1b[B", "\x0e", "\x13":
			selected = max(selected - 1, 0)
		case "\x1b[5~":
			selected = min(selected + rows, max(0, len(results) - 1))
		case "\x1b[6~":
			selected = max(selected - rows, 0)
		case "\x7f", "\x08":
			resize(&query_buf.buf, native_back({query, len(query)}))
			filtered = false
		case "\x15":
			clear(&query_buf.buf)
			filtered = false
		case "\x17":
			end := len(query)
			for end > 0 && query[end - 1] == ' ' {end -= 1}

			for end > 0 && query[end - 1] != ' ' {end -= 1}

			resize(&query_buf.buf, end)
			filtered = false
		case "\x1b[200~":
			paste := strings.builder_make(context.temp_allocator)
			for !strings.has_suffix(strings.to_string(paste), "\x1b[201~") {
				ch, ok := native_key_byte()
				if !ok {
					return
				}

				strings.write_byte(&paste, ch)
			}

			text := strings.to_string(paste)
			for ch in transmute([]u8)text[:len(text) - 6] {
				strings.write_byte(&query_buf, ch if ch >= 0x20 && ch != 0x7f else ' ')
			}

			filtered = false
		case:
			if key[0] >= 0x20 && key[0] != 0x7f {
				strings.write_string(&query_buf, key)
				filtered = false
			}
		}
	}
}
