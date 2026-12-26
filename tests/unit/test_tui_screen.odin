package test_wayu

import wayu "../../src"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_screen_create :: proc(t: ^testing.T) {
	// Test creating screen with correct dimensions
	screen := wayu.screen_create(80, 24)
	defer wayu.screen_destroy(&screen)

	testing.expect(t, screen.width == 80, "Screen width should be 80")
	testing.expect(t, screen.height == 24, "Screen height should be 24")
	testing.expect(t, len(screen.buffer) == 24, "Buffer should have 24 rows")
	testing.expect(t, len(screen.buffer[0]) == 80, "Buffer row should have 80 columns")
	testing.expect(t, len(screen.prev_buffer) == 24, "Prev buffer should have 24 rows")
	testing.expect(t, len(screen.prev_buffer[0]) == 80, "Prev buffer row should have 80 columns")

	// Verify all cells are initialized with spaces
	for y in 0 ..< screen.height {
		for x in 0 ..< screen.width {
			testing.expect(
				t,
				screen.buffer[y][x].char == ' ',
				"All buffer cells should be initialized with space",
			)
			testing.expect(
				t,
				screen.prev_buffer[y][x].char == ' ',
				"All prev_buffer cells should be initialized with space",
			)
		}
	}
}

@(test)
test_screen_set_cell :: proc(t: ^testing.T) {
	// Test cell updates at correct position
	screen := wayu.screen_create(80, 24)
	defer wayu.screen_destroy(&screen)

	// Set a cell at position (10, 5)
	test_cell := wayu.Cell {
		char = 'X',
		fg   = "\x1b[31m",
		bg   = "\x1b[42m",
		bold = true,
		dim  = false,
	}

	wayu.screen_set_cell(&screen, 10, 5, test_cell)

	// Verify cell was set correctly
	cell := screen.buffer[5][10]
	testing.expect(t, cell.char == 'X', "Cell char should be 'X'")
	testing.expect(t, cell.fg == "\x1b[31m", "Cell fg should be red ANSI code")
	testing.expect(t, cell.bg == "\x1b[42m", "Cell bg should be green ANSI code")
	testing.expect(t, cell.bold == true, "Cell should be bold")
	testing.expect(t, cell.dim == false, "Cell should not be dim")

	// Verify other cells are unchanged
	testing.expect(t, screen.buffer[0][0].char == ' ', "Other cells should remain as spaces")
}

@(test)
test_screen_set_cell_bounds :: proc(t: ^testing.T) {
	// Test that out-of-bounds coordinates are safely ignored
	screen := wayu.screen_create(80, 24)
	defer wayu.screen_destroy(&screen)

	test_cell := wayu.Cell {
		char = 'X',
	}

	// Test negative coordinates
	wayu.screen_set_cell(&screen, -1, 5, test_cell)
	wayu.screen_set_cell(&screen, 10, -1, test_cell)

	// Test coordinates beyond dimensions
	wayu.screen_set_cell(&screen, 100, 5, test_cell)
	wayu.screen_set_cell(&screen, 10, 50, test_cell)

	// Verify no cells were modified (all should still be spaces)
	for y in 0 ..< screen.height {
		for x in 0 ..< screen.width {
			testing.expect(
				t,
				screen.buffer[y][x].char == ' ',
				"Out-of-bounds set should not modify any cells",
			)
		}
	}
}

@(test)
test_screen_clear :: proc(t: ^testing.T) {
	// Test that clear fills all cells with spaces
	screen := wayu.screen_create(80, 24)
	defer wayu.screen_destroy(&screen)

	// Set some cells
	for i in 0 ..< 10 {
		wayu.screen_set_cell(&screen, i, 0, wayu.Cell{char = 'A'})
		wayu.screen_set_cell(&screen, i, 5, wayu.Cell{char = 'B', bold = true})
		wayu.screen_set_cell(&screen, i, 10, wayu.Cell{char = 'C', fg = "\x1b[31m"})
	}

	// Clear the screen
	wayu.screen_clear(&screen)

	// Verify all cells are spaces with no attributes
	for y in 0 ..< screen.height {
		for x in 0 ..< screen.width {
			cell := screen.buffer[y][x]
			testing.expect(t, cell.char == ' ', "All cells should be spaces after clear")
		}
	}
}

@(test)
test_screen_resize_larger :: proc(t: ^testing.T) {
	// Test resizing to larger dimensions preserves content
	screen := wayu.screen_create(40, 12)
	defer wayu.screen_destroy(&screen)

	// Set some content in original screen
	wayu.screen_set_cell(&screen, 5, 5, wayu.Cell{char = 'A'})
	wayu.screen_set_cell(&screen, 10, 10, wayu.Cell{char = 'B'})

	// Resize to larger
	wayu.screen_resize(&screen, 80, 24)

	// Verify dimensions changed
	testing.expect(t, screen.width == 80, "Width should be 80 after resize")
	testing.expect(t, screen.height == 24, "Height should be 24 after resize")

	// Verify content preserved
	testing.expect(t, screen.buffer[5][5].char == 'A', "Content should be preserved after resize")
	testing.expect(
		t,
		screen.buffer[10][10].char == 'B',
		"Content should be preserved after resize",
	)

	// Verify new cells are spaces
	testing.expect(t, screen.buffer[20][70].char == ' ', "New cells should be spaces")
}

@(test)
test_screen_resize_smaller :: proc(t: ^testing.T) {
	// Test resizing to smaller dimensions
	screen := wayu.screen_create(80, 24)
	defer wayu.screen_destroy(&screen)

	// Set content both inside and outside new bounds
	wayu.screen_set_cell(&screen, 5, 5, wayu.Cell{char = 'A'})
	wayu.screen_set_cell(&screen, 50, 15, wayu.Cell{char = 'B'}) // Will be outside new bounds

	// Resize to smaller
	wayu.screen_resize(&screen, 40, 12)

	// Verify dimensions changed
	testing.expect(t, screen.width == 40, "Width should be 40 after resize")
	testing.expect(t, screen.height == 12, "Height should be 12 after resize")

	// Verify content within bounds is preserved
	testing.expect(t, screen.buffer[5][5].char == 'A', "Content within bounds should be preserved")

	// Verify we can't access old content (it's been freed)
	// This is implicit - attempting to access would crash
}

@(test)
test_screen_flush_differential :: proc(t: ^testing.T) {
	// Test that screen_flush only outputs changed cells
	screen := wayu.screen_create(10, 5)
	defer wayu.screen_destroy(&screen)

	// Set initial content
	wayu.screen_set_cell(&screen, 0, 0, wayu.Cell{char = 'A'})
	wayu.screen_set_cell(&screen, 1, 0, wayu.Cell{char = 'B'})

	// First flush - should output both cells
	// We can't easily capture stdout in tests, but we verify the buffers sync
	wayu.screen_flush(&screen)

	// Verify prev_buffer now matches buffer (synced after flush)
	for y in 0 ..< screen.height {
		for x in 0 ..< screen.width {
			testing.expect(
				t,
				screen.buffer[y][x] == screen.prev_buffer[y][x],
				"Buffers should match after flush",
			)
		}
	}

	// Change only one cell
	wayu.screen_set_cell(&screen, 0, 0, wayu.Cell{char = 'X'})

	// Verify only one cell is different (would only output one cell)
	different_count := 0
	for y in 0 ..< screen.height {
		for x in 0 ..< screen.width {
			if screen.buffer[y][x] != screen.prev_buffer[y][x] {
				different_count += 1
			}
		}
	}
	testing.expect(
		t,
		different_count == 1,
		"Only one cell should be different before second flush",
	)
}

@(test)
test_render_text :: proc(t: ^testing.T) {
	// Test rendering text at position
	screen := wayu.screen_create(80, 24)
	defer wayu.screen_destroy(&screen)

	// Render text
	test_text := "Hello, TUI!"
	wayu.render_text(&screen, 5, 10, test_text)

	// Verify text was rendered at correct positions
	expected := [?]rune{'H', 'e', 'l', 'l', 'o', ',', ' ', 'T', 'U', 'I', '!'}
	for ch, i in expected {
		cell := screen.buffer[10][5 + i]
		testing.expect(
			t,
			cell.char == ch,
			fmt.tprintf("Character at position %d should be '%c', got '%c'", i, ch, cell.char),
		)
	}

	// Verify cell before text is unchanged
	testing.expect(t, screen.buffer[10][4].char == ' ', "Cell before text should be space")

	// Verify cell after text is unchanged
	testing.expect(
		t,
		screen.buffer[10][5 + len(expected)].char == ' ',
		"Cell after text should be space",
	)
}

@(test)
test_render_text_truncation :: proc(t: ^testing.T) {
	// Test that text is truncated at screen edge
	screen := wayu.screen_create(10, 5)
	defer wayu.screen_destroy(&screen)

	// Render text that would exceed screen width
	long_text := "This is a very long text"
	wayu.render_text(&screen, 5, 2, long_text)

	// Verify only characters within screen bounds were rendered
	// Position 5-9 (5 characters): "This " should be filled
	testing.expect(t, screen.buffer[2][5].char == 'T', "First char should be 'T'")
	testing.expect(t, screen.buffer[2][6].char == 'h', "Second char should be 'h'")
	testing.expect(t, screen.buffer[2][7].char == 'i', "Third char should be 'i'")
	testing.expect(t, screen.buffer[2][8].char == 's', "Fourth char should be 's'")
	testing.expect(t, screen.buffer[2][9].char == ' ', "Last char should be ' ' (space)")

	// No crash occurs - this implicitly tests the bounds checking
}

@(test)
test_cell_equality :: proc(t: ^testing.T) {
	// Test that Cell struct equality works correctly for differential rendering
	cell1 := wayu.Cell {
		char = 'A',
		fg   = "\x1b[31m",
		bg   = "\x1b[42m",
		bold = true,
		dim  = false,
	}
	cell2 := wayu.Cell {
		char = 'A',
		fg   = "\x1b[31m",
		bg   = "\x1b[42m",
		bold = true,
		dim  = false,
	}
	cell3 := wayu.Cell {
		char = 'B',
		fg   = "\x1b[31m",
		bg   = "\x1b[42m",
		bold = true,
		dim  = false,
	}

	testing.expect(t, cell1 == cell2, "Identical cells should be equal")
	testing.expect(t, cell1 != cell3, "Different cells should not be equal")
}

@(test)
test_cursor_tracking :: proc(t: ^testing.T) {
	// Test that cursor position is tracked correctly
	screen := wayu.screen_create(80, 24)
	defer wayu.screen_destroy(&screen)

	// Initial cursor position should be (0, 0)
	testing.expect(t, screen.cursor_x == 0, "Initial cursor_x should be 0")
	testing.expect(t, screen.cursor_y == 0, "Initial cursor_y should be 0")

	// After flush, cursor should be updated
	// (We can't test the exact position without mocking, but we verify the field exists)
}

@(test)
test_memory_lifecycle :: proc(t: ^testing.T) {
	// Test creating and destroying multiple screens
	for i in 0 ..< 10 {
		screen := wayu.screen_create(80, 24)
		testing.expect_value(t, screen.buffer[10][10].char, ' ')
		wayu.screen_set_cell(&screen, 10, 10, wayu.Cell{char = 'X'})
		testing.expect_value(t, screen.buffer[10][10].char, 'X')
		testing.expect_value(t, screen.prev_buffer[10][10].char, ' ')
		wayu.screen_destroy(&screen)
	}
}

@(private = "file")
Sgr_Cell :: struct {
	ch:        rune,
	bold, dim: bool,
}

@(private = "file")
flush_to_string :: proc(t: ^testing.T, screen: ^wayu.Screen, full: bool, name: string) -> string {
	path := test_tmp(name)
	f, err := os.open(path, {.Write, .Create, .Trunc}, os.perm_number(0o600))
	if err != nil do testing.fail_now(t, "open screen capture")
	wayu.screen_flush(screen, full, f)
	os.close(f)
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil do testing.fail_now(t, "read screen capture")
	return string(data)
}

// Trace the state a terminal actually applies, independent of cursor moves.
@(private = "file")
sgr_trace :: proc(output: string) -> (cells: [dynamic]Sgr_Cell, bold, dim: bool) {
	cells = make([dynamic]Sgr_Cell, context.temp_allocator)
	start := -1
	for ch, i in output {
		if ch == 0x1b {
			start = i + 2
			continue
		}

		if start < 0 {
			append(&cells, Sgr_Cell{ch, bold, dim})
			continue
		}

		if i < start || ch < 0x40 || ch > 0x7e do continue
		if ch == 'm' {
			for param in strings.split(output[start:i], ";", context.temp_allocator) {
				switch param {
				case "0", "":
					bold, dim = false, false
				case "1":
					bold = true
				case "2":
					dim = true
				}
			}
		}

		start = -1
	}

	return
}

@(test)
test_screen_flush_attribute_ends_before_the_next_row :: proc(t: ^testing.T) {
	screen := wayu.screen_create(12, 3)
	defer wayu.screen_destroy(&screen)

	for &c in screen.buffer[0] {
		c = {
			char = '─',
			dim  = true,
		}
	}

	wayu.render_text(&screen, 2, 1, "ab")
	trace, bold, dim := sgr_trace(flush_to_string(t, &screen, true, "dim-row"))
	testing.expect(t, !bold && !dim && len(trace) == 36)
	for c in trace {
		testing.expect_value(t, c.dim, c.ch == '─')
		testing.expect(t, !c.bold)
	}
}

@(test)
test_screen_flush_attribute_ends_between_changed_rows :: proc(t: ^testing.T) {
	screen := wayu.screen_create(12, 3)
	defer wayu.screen_destroy(&screen)

	wayu.render_text(&screen, 0, 0, "new")
	wayu.render_text(&screen, 0, 1, "old")
	for x in 0 ..< 3 {screen.buffer[1][x].bold = true}

	_ = flush_to_string(t, &screen, true, "old-row")
	for x in 0 ..< 3 {
		screen.buffer[0][x].bold = true
		screen.buffer[1][x].bold = false
	}

	trace, bold, dim := sgr_trace(flush_to_string(t, &screen, false, "new-row"))
	testing.expect(t, !bold && !dim && len(trace) == 6)
	for c, i in trace {
		testing.expect_value(t, c.bold, i < 3)
	}
}

@(test)
test_screen_flush_keeps_attribute_across_a_gap :: proc(t: ^testing.T) {
	screen := wayu.screen_create(12, 1)
	defer wayu.screen_destroy(&screen)

	_ = flush_to_string(t, &screen, true, "gap-first")
	screen.buffer[0][0] = {
		char = 'a',
		bold = true,
	}

	screen.buffer[0][6] = {
		char = 'b',
		bold = true,
	}

	trace, bold, dim := sgr_trace(flush_to_string(t, &screen, false, "gap"))
	testing.expect(t, !bold && !dim && len(trace) == 2)
	for c in trace {testing.expect(t, c.bold)}
}
