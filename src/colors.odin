package wayu
import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
// ANSI color codes similar to gum
RESET_CODE :: "\x1b[0m"
BOLD_CODE :: "\x1b[1m"
DIM_CODE :: "\x1b[2m"

// Runtime variables (modified by init_colors())
RESET: string = RESET_CODE
BOLD: string = BOLD_CODE
DIM: string = DIM_CODE

// Color Profile for terminal capability detection
ColorProfile :: enum {
	ASCII, // No colors (NO_COLOR env)
	ANSI, // 16 colors (basic terminals)
	ANSI256, // 256 colors (most terminals)
	TRUECOLOR, // 24-bit RGB (modern terminals)
}

// Palette tokens are runtime vars, not constants: set_plain_output blanks
// every one of them under the ASCII profile (NO_COLOR, --no-color, output
// not a terminal), so no call site can leak an escape code (OKAMI-238).

// Foreground colors
BLACK: string = "\x1b[30m"
RED: string = "\x1b[31m"
GREEN: string = "\x1b[32m"
BLUE: string = "\x1b[34m"
WHITE: string = "\x1b[37m"

// Bright colors
BRIGHT_BLACK: string = "\x1b[90m"
BRIGHT_RED: string = "\x1b[91m"
BRIGHT_GREEN: string = "\x1b[92m"
BRIGHT_YELLOW: string = "\x1b[93m"
BRIGHT_MAGENTA: string = "\x1b[95m"
BRIGHT_CYAN: string = "\x1b[96m"


// Common gum-style colors (LEGACY - for backward compatibility)
SUCCESS: string = "\x1b[92m" // BRIGHT_GREEN
WARNING: string = "\x1b[93m" // BRIGHT_YELLOW
ERROR: string = "\x1b[91m" // BRIGHT_RED
MUTED: string = "\x1b[90m" // BRIGHT_BLACK

// ============================================================================
// VIBRANT COLOR PALETTE (Phase 1 - PRP-09)
// TrueColor (24-bit RGB) - Zellij "dvrd" theme inspired
// ============================================================================

// Primary Colors (From Zellij dvrd theme)
VIBRANT_PRIMARY: string = "\x1b[38;2;228;0;80m" // Hot pink #E40050 (emphasis_2)
VIBRANT_SECONDARY: string = "\x1b[38;2;14;116;144m" // Teal-cyan #0E7490 (emphasis_1)

// Semantic Colors (Zellij-inspired)
VIBRANT_SUCCESS: string = "\x1b[38;2;14;116;144m" // Teal (reusing emphasis_1)
VIBRANT_ERROR: string = "\x1b[38;2;153;27;27m" // Dark red #991B1B
VIBRANT_WARNING: string = "\x1b[38;2;217;119;6m" // Orange #D97706
VIBRANT_INFO: string = "\x1b[38;2;14;116;144m" // Teal-cyan #0E7490

// UI Elements
VIBRANT_MUTED: string = "\x1b[38;2;208;208;208m" // Light gray (base text)



// ANSI 256 fallback colors (closest matches to Zellij theme)
ANSI256_PRIMARY :: "\x1b[38;5;197m" // Hot pink
ANSI256_SECONDARY :: "\x1b[38;5;31m" // Teal
ANSI256_SUCCESS :: "\x1b[38;5;31m" // Teal
ANSI256_ERROR :: "\x1b[38;5;124m" // Dark red
ANSI256_WARNING :: "\x1b[38;5;172m" // Orange
ANSI256_INFO :: "\x1b[38;5;31m" // Teal

// ============================================================================
// TERMINAL CAPABILITY DETECTION
// ============================================================================

// Global color profile (initialized once by init_colors). Defaults to ANSI
// so it agrees with the palette tokens' initial (colored) values.
CURRENT_COLOR_PROFILE: ColorProfile = .ANSI

// True when env var `name` is set to something other than "" or "0".
@(private = "file")
env_flag_set :: proc(name: string) -> bool {
	v := os.get_env(name, context.temp_allocator)
	return len(v) > 0 && v != "0"
}

// FORCE_COLOR / CLICOLOR_FORCE keep colors on when output is not a terminal.
@(private = "file")
color_forced :: proc() -> bool {
	return env_flag_set("FORCE_COLOR") || env_flag_set("CLICOLOR_FORCE")
}

// Detect terminal color capabilities
detect_color_profile :: proc() -> ColorProfile {
	// Check NO_COLOR environment variable (standard)
	no_color := os.get_env("NO_COLOR", context.temp_allocator)
	if len(no_color) > 0 {
		return .ASCII
	}

	// Check WAYU_PLAIN for explicit plain output
	wayu_plain := os.get_env("WAYU_PLAIN", context.temp_allocator)
	if len(wayu_plain) > 0 {
		return .ASCII
	}

	// Piped/redirected stdout gets plain text unless colors are forced.
	if !color_forced() && !is_stdout_tty() {
		return .ASCII
	}

	// Check COLORTERM for TrueColor support
	colorterm := os.get_env("COLORTERM", context.temp_allocator)
	if colorterm == "truecolor" || colorterm == "24bit" {
		return .TRUECOLOR
	}

	// Check TERM for 256 color support
	term := os.get_env("TERM", context.temp_allocator)
	if strings.contains(term, "256color") {
		return .ANSI256
	}

	// Check if running in a known TrueColor terminal
	term_program := os.get_env("TERM_PROGRAM", context.temp_allocator)
	if term_program == "iTerm.app" ||
	   term_program == "Apple_Terminal" ||
	   term_program == "vscode" ||
	   strings.contains(term, "kitty") ||
	   strings.contains(term, "alacritty") ||
	   strings.contains(term, "wezterm") {
		return .TRUECOLOR
	}

	// Default to basic ANSI colors
	return .ANSI
}

// Whether stderr output (errors, warnings) may carry escape codes. Decided
// separately from stdout: `wayu path list 2>log` keeps a colored table but
// writes a plain log. eprintf_color/eprintfln_color honor it.
stderr_color: bool

// Initialize color profile (call once at startup)
init_colors :: proc() {
	CURRENT_COLOR_PROFILE = detect_color_profile()
	if CURRENT_COLOR_PROFILE == .ASCII {
		set_plain_output()
		return
	}
	stderr_color = color_forced() || is_tty(STDERR_FILENO)
}

// Switch to plain output for the rest of the run: ASCII profile and every
// palette token blanked (used by NO_COLOR, --no-color, non-TTY stdout).
set_plain_output :: proc() {
	CURRENT_COLOR_PROFILE = .ASCII
	stderr_color = false
	tokens := [?]^string {
		&RESET,
		&BOLD,
		&DIM,
		&BLACK,
		&RED,
		&GREEN,
		&BLUE,
		&WHITE,
		&BRIGHT_BLACK,
		&BRIGHT_RED,
		&BRIGHT_GREEN,
		&BRIGHT_YELLOW,
		&BRIGHT_MAGENTA,
		&BRIGHT_CYAN,
		&SUCCESS,
		&WARNING,
		&ERROR,
		&MUTED,
		&VIBRANT_PRIMARY,
		&VIBRANT_SECONDARY,
		&VIBRANT_SUCCESS,
		&VIBRANT_ERROR,
		&VIBRANT_WARNING,
		&VIBRANT_INFO,
		&VIBRANT_MUTED,
	}
	for t in tokens {t^ = ""}
}

// fmt.eprintf that strips escape codes unless stderr_color is set.
eprintf_color :: proc(format: string, args: ..any) {
	text := fmt.tprintf(format, ..args)
	if stderr_color {
		fmt.eprint(text)
		return
	}
	plain := strip_ansi_codes(text, allocator = context.temp_allocator)
	fmt.eprint(plain)
}

// fmt.eprintfln that strips escape codes unless stderr_color is set.
eprintfln_color :: proc(format: string, args: ..any) {
	eprintf_color(format, ..args)
	fmt.eprintln()
}

// Get adaptive color based on terminal capabilities
adaptive_color :: proc(truecolor, ansi256, ansi: string) -> string {
	switch CURRENT_COLOR_PROFILE {
	case .TRUECOLOR:
		return truecolor
	case .ANSI256:
		return ansi256
	case .ANSI:
		return ansi
	case .ASCII:
		return ""
	}
	return ansi // fallback
}

// Smart color getters that adapt to terminal
get_primary :: proc() -> string {
	return adaptive_color(VIBRANT_PRIMARY, ANSI256_PRIMARY, BRIGHT_CYAN)
}

get_secondary :: proc() -> string {
	return adaptive_color(VIBRANT_SECONDARY, ANSI256_SECONDARY, BRIGHT_MAGENTA)
}

get_success :: proc() -> string {
	return adaptive_color(VIBRANT_SUCCESS, ANSI256_SUCCESS, BRIGHT_GREEN)
}

get_error :: proc() -> string {
	return adaptive_color(VIBRANT_ERROR, ANSI256_ERROR, BRIGHT_RED)
}

get_warning :: proc() -> string {
	return adaptive_color(VIBRANT_WARNING, ANSI256_WARNING, BRIGHT_YELLOW)
}

get_info :: proc() -> string {
	return adaptive_color(VIBRANT_INFO, ANSI256_INFO, BRIGHT_CYAN)
}

get_muted :: proc() -> string {
	return adaptive_color(VIBRANT_MUTED, BRIGHT_BLACK, BRIGHT_BLACK)
}

get_bold :: proc() -> string {
	return BOLD
}

// Canonical ANSI-strip routine. Removes CSI escape sequences (ESC '[' ... final)
// where the final byte is in the standard CSI range 0x40..0x7E. When
// newlines_to_space is set, '\n' and '\r' are collapsed to a single space so
// table rows stay intact. A lone ESC not starting a CSI sequence is preserved.
strip_ansi_codes :: proc(
	text: string,
	newlines_to_space := false,
	allocator := context.allocator,
) -> string {
	// Fast path: nothing to strip or rewrite.
	needs := false
	for i := 0; i < len(text); i += 1 {
		c := text[i]
		if c == '\x1b' || (newlines_to_space && (c == '\n' || c == '\r')) {
			needs = true
			break
		}
	}
	if !needs {
		return strings.clone(text, allocator)
	}

	buf := make([dynamic]byte, 0, len(text), allocator)
	defer delete(buf)
	i := 0
	for i < len(text) {
		c := text[i]
		if c == '\x1b' && i + 1 < len(text) && text[i + 1] == '[' {
			// Skip CSI: ESC '[' params/intermediates until final byte 0x40..0x7E.
			i += 2
			for i < len(text) && !(text[i] >= 0x40 && text[i] <= 0x7e) {
				i += 1
			}
			if i < len(text) {
				i += 1 // skip the terminating final byte
			}
		} else if newlines_to_space && (c == '\n' || c == '\r') {
			append(&buf, ' ')
			i += 1
		} else {
			append(&buf, c)
			i += 1
		}
	}
	return strings.clone(string(buf[:]), allocator)
}


// ============================================================================
// ENHANCED PRINT FUNCTIONS (PRP-09 Phase 1)
// Using adaptive vibrant colors
// ============================================================================

// Styled print functions. Success/info go to stdout; errors and warnings go
// to stderr so `wayu ... --json | jq` and captured output stay clean.
print_success :: proc(msg: string, args: ..any) {
	fmt.printf("%s✓ ", get_success())
	fmt.printf(msg, ..args)
	fmt.printf("%s\n", RESET)
}

print_error :: proc(msg: string, args: ..any) {
	eprintf_color("%s%sERROR:%s ", BOLD, get_error(), RESET)
	eprintf_color(msg, ..args)
	fmt.eprintln()
}

print_warning :: proc(msg: string, args: ..any) {
	eprintf_color("%s⚠ ", get_warning())
	eprintf_color(msg, ..args)
	eprintf_color("%s\n", RESET)
}

// Status lines nested under a parent line: the indent goes before the icon.
print_success_at :: proc(indent: string, msg: string, args: ..any) {
	fmt.print(indent)
	print_success(msg, ..args)
}

print_info :: proc(msg: string, args: ..any) {
	fmt.printf("%sℹ ", get_info())
	fmt.printf(msg, ..args)
	fmt.printf("%s\n", RESET)
}

// A screen's title, drawn like a panel's top edge without the box:
// " ── Title ──────". print_section is the same rule for a part of a screen.
print_header :: proc(msg: string) {
	width := help_width()
	frame := get_help_frame()
	dashes := max(width - 5 - visual_width(msg), 2)
	fmt.printfln(
		" %s──%s %s%s%s %s%s%s",
		frame,
		RESET,
		get_bold(),
		msg,
		RESET,
		frame,
		strings.repeat("─", dashes, context.temp_allocator),
		RESET,
	)
}

print_section :: proc(msg: string) {
	print_header(msg)
}

// term_safe returns `s` made safe to print on a terminal: user data (alias
// commands, constant values, PATH dirs, plugin fields, names quoted from
// files) must not be able to emit escape sequences that rewrite the screen,
// set the title or write the clipboard (OSC 52). One rule everywhere:
// tab -> \t, newline -> \n, other C0 controls and DEL -> \xHH, C1 controls
// (U+0080-U+009F) -> \u00HH, a byte that is not valid UTF-8 -> \xHH. A
// backslash stays as is. Returns `s` itself when nothing needs escaping,
// otherwise a temp-allocated copy. Not for --json (json_escape) or values
// printed raw for scripts (`const get`).
term_safe :: proc(s: string) -> string {
	if !term_needs_escape(s) {
		return s
	}
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(s); {
		c := s[i]
		if c < 0x80 {
			switch {
			case c == '\t':
				strings.write_string(&b, "\\t")
			case c == '\n':
				strings.write_string(&b, "\\n")
			case c < 0x20 || c == 0x7f:
				fmt.sbprintf(&b, "\\x%02X", c)
			case:
				strings.write_byte(&b, c)
			}
			i += 1
			continue
		}
		r, size := utf8.decode_rune_in_string(s[i:])
		switch {
		case r == utf8.RUNE_ERROR && size <= 1:
			fmt.sbprintf(&b, "\\x%02X", c)
			i += 1
			continue
		case r >= 0x80 && r <= 0x9f:
			fmt.sbprintf(&b, "\\u%04X", r)
		case:
			strings.write_string(&b, s[i:i + size])
		}
		i += size
	}
	return strings.to_string(b)
}

// Whether term_safe would change `s`.
@(private = "file")
term_needs_escape :: proc(s: string) -> bool {
	for i := 0; i < len(s); {
		c := s[i]
		if c < 0x80 {
			if c < 0x20 || c == 0x7f {
				return true
			}
			i += 1
			continue
		}
		r, size := utf8.decode_rune_in_string(s[i:])
		if (r == utf8.RUNE_ERROR && size <= 1) || (r >= 0x80 && r <= 0x9f) {
			return true
		}
		i += size
	}
	return false
}

// json_escape_string_builder escapes JSON-special characters into a strings.Builder.
@(private = "file")
json_escape_string_builder :: proc(builder: ^strings.Builder, str: string) {
	for r in str {
		switch r {
		case '"':
			strings.write_string(builder, `\"`)
		case '\\':
			strings.write_string(builder, `\\`)
		case '\n':
			strings.write_string(builder, `\n`)
		case '\t':
			strings.write_string(builder, `\t`)
		case:
			if r < 0x20 {
				fmt.sbprintf(builder, "\\u%04x", r)
			} else {
				strings.write_rune(builder, r)
			}
		}
	}
}

// json_escape returns `str` with JSON-mandatory characters escaped.
// Caller owns the returned string and must `delete` it.
json_escape :: proc(str: string) -> string {
	builder := strings.builder_make()
	defer strings.builder_destroy(&builder)
	json_escape_string_builder(&builder, str)
	return strings.clone(strings.to_string(builder))
}

// AliasEntry represents a single alias (used by init_generator)
AliasEntry :: struct {
	name:    string,
	command: string,
}
