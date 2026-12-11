package wayu

import "core:unicode/utf8"

// Terminal width utilities. BorderStyle is the Table border selector.

BorderStyle :: enum {
	None,
	Normal,
	Rounded,
	Thick,
	Double,
	Hidden,
}

// Get visible width of text (excluding ANSI codes).
// Alias of visual_width.
visible_width :: proc(text: string) -> int {
	return visual_width(text)
}

// ============================================================================
// UNICODE WIDTH UTILITIES (moved from layout.odin)
// ============================================================================

// visual_width returns the number of terminal columns a string occupies.
// It correctly handles ANSI escape sequences (zero width) and wide Unicode
// characters such as CJK ideographs and emoji (two columns each).
// Zero-allocation: iterates runes in-place via utf8.decode_rune.
visual_width :: proc(str: string) -> int {
	visible_chars := 0
	i := 0
	raw := transmute([]u8)str

	for i < len(raw) {
		b := raw[i]

		// Fast path: ANSI escape sequences
		if b == 0x1B && i + 1 < len(raw) {
			next := raw[i + 1]
			if next == '[' {
				// CSI sequence (ESC[...m/K/J/H)
				i += 2
				for i < len(raw) &&
				    raw[i] != 'm' &&
				    raw[i] != 'K' &&
				    raw[i] != 'J' &&
				    raw[i] != 'H' {
					i += 1
				}
				if i < len(raw) {
					i += 1 // Skip terminator
				}
			} else if next == ']' {
				// OSC sequence (ESC]...BEL or ESC]...ST)
				i += 2
				for i < len(raw) {
					if raw[i] == 0x07 {
						i += 1
						break
					}
					if raw[i] == 0x1B && i + 1 < len(raw) && raw[i + 1] == '\\' {
						i += 2
						break
					}
					i += 1
				}
			} else {
				i += 2
			}
		} else {
			// Decode one UTF-8 rune in-place (no allocation)
			r, size := utf8.decode_rune(raw[i:])
			if size == 0 {
				size = 1
			} // skip invalid byte
			visible_chars += get_rune_width(r)
			i += size
		}
	}

	return visible_chars
}


// get_rune_width returns the number of terminal columns a single rune takes,
// using the same Unicode data as terminals (wcwidth: EastAsianWidth +
// Emoji_Presentation, see src/rune_width_table.odin):
//   0 — C0/C1 controls, combining marks, variation selectors (VS16), ZWJ
//       and other format characters;
//   2 — East Asian Wide/Fullwidth and emoji with default emoji presentation
//       (🚀 ✨ ✅ — not text-default symbols like ➜ ✔ ★ ❤ ⚠, which are 1);
//   1 — everything else.
// Grapheme clusters are not merged: an emoji ZWJ sequence counts (and the
// TUI renders it) as its individual emoji, so every terminal agrees.
get_rune_width :: proc(r: rune) -> int {
	if r < 0x20 || (r >= 0x7F && r < 0xA0) do return 0
	if r < 0x300 do return 1 // fast path: ASCII, Latin-1, Latin Extended
	if rune_in_ranges(r, RUNE_WIDTH_ZERO[:]) do return 0
	if rune_in_ranges(r, RUNE_WIDTH_WIDE[:]) do return 2
	return 1
}

// True for zero-width runes that only change how the neighbouring glyphs are
// presented or joined (variation selectors, ZWJ/ZWNJ, bidi marks, word
// joiners, BOM, tag characters). The TUI drops these instead of attaching
// them to a cell: a VS16 or ZWJ sequence widens the glyph in some terminals
// and not in others, so emitting one would desync the cell grid.
is_presentation_selector :: proc(r: rune) -> bool {
	switch r {
	case 0x200B ..=
	     0x200F,
	     0x2028 ..=
	     0x202E,
	     0x2060 ..=
	     0x206F,
	     0xFE00 ..=
	     0xFE0F,
	     0xFEFF,
	     0xE0000 ..=
	     0xE007F,
	     0xE0100 ..=
	     0xE01EF:
		return true
	}
	return false
}

// Binary search over sorted, non-overlapping inclusive [lo, hi] ranges.
@(private = "file")
rune_in_ranges :: proc(r: rune, ranges: [][2]rune) -> bool {
	lo, hi := 0, len(ranges) - 1
	if hi < 0 || r < ranges[0][0] || r > ranges[hi][1] do return false
	for lo <= hi {
		mid := (lo + hi) / 2
		switch {
		case r < ranges[mid][0]:
			hi = mid - 1
		case r > ranges[mid][1]:
			lo = mid + 1
		case:
			return true
		}
	}
	return false
}
