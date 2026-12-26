package wayu

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

// Utility builtins: echo, printf, true, false, pwd, test and [. Running them
// in the shell instead of starting /bin/echo or /usr/bin/test saves a fork
// and exec (3-4 ms on macOS) per call, which dominated loops in scripts and
// each command at the prompt. They follow bash: echo takes -n, -e and -E;
// test and [ take the POSIX operators plus ==, < and >. A printf format with
// a conversion they don't implement (floating point, %q) and a test
// operator they don't know run the external utility instead, as before.
// A managed function with one of these names takes precedence.
NATIVE_UTILITY_BUILTINS :: [?]string{"echo", "printf", "true", "false", "pwd", "test", "["}

native_is_utility_builtin :: proc(name: string) -> bool {
	for builtin in NATIVE_UTILITY_BUILTINS {
		if name == builtin {
			return true
		}
	}
	return false
}

native_utility_builtin :: proc(args: []string) -> int {
	switch args[0] {
	case "true":
		return 0
	case "false":
		return 1
	case "echo":
		return native_echo(args)
	case "printf":
		return native_printf(args)
	case "pwd":
		return native_pwd(args)
	case "test", "[":
		return native_test(args)
	}
	return 127
}

// True in a process forked to run one pipeline stage or a command
// substitution: there a builtin dies of SIGPIPE like the program it stands for.
native_pipeline_child_process: bool

// Write all of data to standard output. In the shell process itself a
// closed reader is a write error (status 1), not SIGPIPE: the signal would end
// the session before `||`, `if` or `defer` could handle the failure. Ctrl-C
// ends a write that a full pipe holds up, with status 130.
native_write_stdout :: proc(name: string, data: string) -> int {
	ignore := !native_pipeline_child_process
	previous: proc "c" (_: posix.Signal)
	if ignore {
		previous = posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN)
	}
	defer if ignore {
		posix.signal(.SIGPIPE, previous)
	}

	rest := transmute([]u8)data
	for len(rest) > 0 {
		n := posix.write(posix.STDOUT_FILENO, raw_data(rest), uint(len(rest)))
		if n < 0 {
			if posix.errno() == .EINTR {
				if intrinsics.volatile_load(&native_interrupted) {
					return 130
				}
				continue
			}
			fmt.eprintfln("%s: write error: %s", name, posix.strerror(posix.errno()))
			return 1
		}
		rest = rest[n:]
	}
	return 0
}

// Run the external utility: the path for what the builtin doesn't implement.
native_run_external :: proc(args: []string) -> int {
	argv := make([dynamic]cstring, 0, len(args) + 1, context.temp_allocator)
	for arg in args {append(&argv, strings.clone_to_cstring(arg, context.temp_allocator))}
	append(&argv, nil)
	native_spawned = true
	native_external_sigpipe = false
	pid := posix.fork()
	if pid == 0 {
		posix.signal(.SIGINT, auto_cast posix.SIG_DFL)
		posix.signal(.SIGQUIT, auto_cast posix.SIG_DFL)
		posix.signal(.SIGPIPE, auto_cast posix.SIG_DFL)
		posix.execvp(argv[0], raw_data(argv[:]))
		err := posix.errno()
		fmt.eprintfln("wayu: cannot run %s: %s", args[0], posix.strerror(err))
		posix._exit(127 if err == .ENOENT else 126)
	}
	if pid < 0 {
		fmt.eprintfln("%s: %s", args[0], posix.strerror(posix.errno()))
		return 1
	}
	status: c.int
	for posix.waitpid(pid, &status, {}) < 0 {
		if posix.errno() != .EINTR {
			return 1
		}
	}
	if posix.WIFEXITED(status) {
		return int(posix.WEXITSTATUS(status))
	}
	if posix.WIFSIGNALED(status) {
		// A pipeline stage passes the signal on (native_pipeline), so a
		// reader that closed early doesn't fail the pipeline.
		native_external_sigpipe = posix.WTERMSIG(status) == .SIGPIPE
		return 128 + int(posix.WTERMSIG(status))
	}
	return 1
}

// Set when the last program native_run_external ran died of SIGPIPE.
native_external_sigpipe: bool

// ── echo ─────────────────────────────────────────────────────────────────

native_echo :: proc(args: []string) -> int {
	newline, escapes := true, false
	i := 1
	options: for ; i < len(args); i += 1 {
		arg := args[i]
		if len(arg) < 2 || arg[0] != '-' {
			break
		}
		for ch in arg[1:] {
			if ch != 'n' && ch != 'e' && ch != 'E' {
				break options
			}
		}
		for ch in arg[1:] {
			switch ch {
			case 'n':
				newline = false
			case 'e':
				escapes = true
			case 'E':
				escapes = false
			}
		}
	}

	b := strings.builder_make(context.temp_allocator)
	for arg, k in args[i:] {
		if k > 0 {
			strings.write_byte(&b, ' ')
		}
		if !escapes {
			strings.write_string(&b, arg)
		} else if native_write_escapes(&b, arg, false) {
			return native_write_stdout("echo", strings.to_string(b))
		}
	}
	if newline {
		strings.write_byte(&b, '\n')
	}
	return native_write_stdout("echo", strings.to_string(b))
}

// Expand backslash escapes as echo -e and printf %b do (format == false),
// or as a printf format does (format == true: \NNN without the leading 0,
// and no \c). Returns true at \c: the caller prints nothing more.
native_write_escapes :: proc(b: ^strings.Builder, s: string, format: bool) -> (stop: bool) {
	digits :: proc(s: string, i: int, max_len: int, base: int) -> (value: int, n: int) {
		for n < max_len && i + n < len(s) {
			d, ok := native_digit(s[i + n], base)
			if !ok {
				break
			}
			value = value * base + d
			n += 1
		}
		return
	}

	for i := 0; i < len(s); i += 1 {
		if s[i] != '\\' || i + 1 >= len(s) {
			strings.write_byte(b, s[i])
			continue
		}
		i += 1
		switch s[i] {
		case 'a':
			strings.write_byte(b, 0x07)
		case 'b':
			strings.write_byte(b, 0x08)
		case 'e', 'E':
			strings.write_byte(b, 0x1b)
		case 'f':
			strings.write_byte(b, 0x0c)
		case 'n':
			strings.write_byte(b, '\n')
		case 'r':
			strings.write_byte(b, '\r')
		case 't':
			strings.write_byte(b, '\t')
		case 'v':
			strings.write_byte(b, 0x0b)
		case '\\':
			strings.write_byte(b, '\\')
		case 'c':
			if format {
				strings.write_string(b, "\\c")
			} else {
				return true
			}
		case 'x':
			value, n := digits(s, i + 1, 2, 16)
			if n == 0 {
				strings.write_string(b, "\\x")
			} else {
				strings.write_byte(b, u8(value))
				i += n
			}
		case '0':
			value, n := digits(s, i + 1, 3, 8)
			strings.write_byte(b, u8(value))
			i += n
		case '1' ..= '7':
			if !format {
				strings.write_byte(b, '\\')
				strings.write_byte(b, s[i])
				continue
			}
			value, n := digits(s, i, 3, 8)
			strings.write_byte(b, u8(value))
			i += n - 1
		case '"', '\'':
			if format {
				strings.write_byte(b, s[i])
			} else {
				strings.write_byte(b, '\\')
				strings.write_byte(b, s[i])
			}
		case:
			strings.write_byte(b, '\\')
			strings.write_byte(b, s[i])
		}
	}
	return false
}

native_digit :: proc(ch: u8, base: int) -> (int, bool) {
	d := -1
	switch ch {
	case '0' ..= '9':
		d = int(ch - '0')
	case 'a' ..= 'f':
		d = int(ch - 'a') + 10
	case 'A' ..= 'F':
		d = int(ch - 'A') + 10
	}
	return d, d >= 0 && d < base
}

// ── printf ───────────────────────────────────────────────────────────────

Native_Printf_Spec :: struct {
	minus, plus, space, hash, zero: bool,
	width:                          int,
	precision:                      int, // -1: none
	conv:                           u8,
}

native_printf :: proc(args: []string) -> int {
	at := 1
	if len(args) > 1 && args[1] == "--" {
		at += 1
	} else if len(args) > 1 && len(args[1]) > 1 && args[1][0] == '-' {
		fmt.eprintln("printf: unknown option, put -- before the format")
		return 2
	}

	if at >= len(args) {
		fmt.eprintln("usage: printf [--] FORMAT [ARGUMENT...]")
		return 2
	}

	format := args[at]
	if !native_printf_supported(format) {
		if at == 2 && !strings.has_prefix(format, "-") {
			cmd := make([dynamic]string, context.temp_allocator)
			append(&cmd, "printf")
			append(&cmd, ..args[at:])
			return native_run_external(cmd[:])
		}

		return native_run_external(args)
	}

	operands := args[at + 1:]
	next := 0
	rc := 0
	take :: proc(operands: []string, next: ^int) -> (string, bool) {
		if next^ >= len(operands) {
			return "", false
		}
		next^ += 1
		return operands[next^ - 1], true
	}

	b := strings.builder_make(context.temp_allocator)
	for {
		start := next
		for i := 0; i < len(format); i += 1 {
			ch := format[i]
			if ch == '\\' {
				// One escape at a time: find its end, expand it alone.
				j := i + 1
				if j < len(format) {
					switch format[j] {
					case '0' ..= '7':
						j += 1
						for k := 0;
						    k < 2 && j < len(format) && format[j] >= '0' && format[j] <= '7';
						    k += 1 {
							j += 1
						}
					case 'x':
						j += 1
						for k := 0; k < 2 && j < len(format); k += 1 {
							if _, ok := native_digit(format[j], 16); !ok {
								break
							}
							j += 1
						}
					case:
						j += 1
					}
				}
				native_write_escapes(&b, format[i:j], true)
				i = j - 1
				continue
			}
			if ch != '%' {
				strings.write_byte(&b, ch)
				continue
			}

			spec := Native_Printf_Spec {
				precision = -1,
			}
			i += 1
			flags: for ; i < len(format); i += 1 {
				switch format[i] {
				case '-':
					spec.minus = true
				case '+':
					spec.plus = true
				case ' ':
					spec.space = true
				case '#':
					spec.hash = true
				case '0':
					spec.zero = true
				case:
					break flags
				}
			}
			width_overflow := false
			if i < len(format) && format[i] == '*' {
				arg, _ := take(operands, &next)
				w, ok := native_printf_int(arg)
				if !ok {
					fmt.eprintln("printf: invalid field width")
					return 1
				}

				width_overflow = w < -i64(max(i32)) || w > i64(max(i32))
				spec.width = 0 if width_overflow else int(w)
				if spec.width < 0 {
					spec.minus = true
					spec.width = -spec.width
				}
				i += 1
			} else {
				for i < len(format) && format[i] >= '0' && format[i] <= '9' {
					spec.width = spec.width * 10 + int(format[i] - '0')
					i += 1
				}
			}
			if i < len(format) && format[i] == '.' {
				i += 1
				spec.precision = 0
				if i < len(format) && format[i] == '*' {
					arg, _ := take(operands, &next)
					p, ok := native_printf_int(arg)
					if !ok || p > i64(max(i32)) {
						fmt.eprintln("printf: invalid precision")
						return 1
					}

					spec.precision = int(p) if p >= 0 else -1
					i += 1
				} else {
					for i < len(format) && format[i] >= '0' && format[i] <= '9' {
						spec.precision = spec.precision * 10 + int(format[i] - '0')
						i += 1
					}
				}
			}
			for i < len(format) && strings.index_byte("hlLjzt", format[i]) >= 0 {
				i += 1
			}
			if i >= len(format) || strings.index_byte("%sbcdiouxX", format[i]) < 0 {
				fmt.eprintln("printf: invalid or incomplete conversion")
				_ = native_write_stdout("printf", strings.to_string(b))
				return 1
			}

			spec.conv = format[i]
			if width_overflow {
				fmt.eprintln("printf: field width out of range")
				if spec.conv != '%' {
					_, _ = take(operands, &next)
				}

				continue
			}

			// A width or precision taken from an argument (*) can be huge: write
			// what is formatted so far and let the printf program do this field.
			if spec.width > NATIVE_PRINTF_MAX_FIELD || spec.precision > NATIVE_PRINTF_MAX_FIELD {
				if out := native_write_stdout("printf", strings.to_string(b)); out != 0 {
					return out
				}
				strings.builder_reset(&b)
				arg, _ := take(operands, &next)
				field := native_printf_spec_format(spec)
				if out := native_run_external({"printf", field, arg}); out != 0 {
					rc = max(rc, out)
				}
				continue
			}

			switch spec.conv {
			case '%':
				strings.write_byte(&b, '%')
			case 's':
				arg, _ := take(operands, &next)
				if spec.precision >= 0 && spec.precision < len(arg) {
					arg = arg[:spec.precision]
				}
				native_printf_pad(&b, spec, arg)
			case 'b':
				arg, _ := take(operands, &next)
				expanded := strings.builder_make(context.temp_allocator)
				stop := native_write_escapes(&expanded, arg, false)
				text := strings.to_string(expanded)
				if spec.precision >= 0 && spec.precision < len(text) {
					text = text[:spec.precision]
				}
				native_printf_pad(&b, spec, text)
				if stop {
					out := native_write_stdout("printf", strings.to_string(b))
					return max(rc, out)
				}
			case 'c':
				arg, _ := take(operands, &next)
				native_printf_pad(&b, spec, arg[:min(1, len(arg))])
			case 'd', 'i', 'o', 'u', 'x', 'X':
				arg, _ := take(operands, &next)
				signed := spec.conv == 'd' || spec.conv == 'i'
				overflow := false
				value, ok := native_printf_int(arg, !signed, &overflow)
				if overflow {
					fmt.eprintln("printf: number out of range")
				}

				if !ok {
					fmt.eprintfln("printf: %s: invalid number", arg)
					rc = 1
				}
				native_printf_pad(&b, spec, native_printf_integer(spec, value))
			}
		}
		// The format is reused while operands remain and it consumed some.
		if next >= len(operands) || next == start {
			break
		}
	}
	return max(rc, native_write_stdout("printf", strings.to_string(b)))
}

// One conversion as a printf format, for the printf program.
native_printf_spec_format :: proc(spec: Native_Printf_Spec) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '%')
	if spec.minus {
		strings.write_byte(&b, '-')
	}
	if spec.plus {
		strings.write_byte(&b, '+')
	}
	if spec.space {
		strings.write_byte(&b, ' ')
	}
	if spec.hash {
		strings.write_byte(&b, '#')
	}
	if spec.zero {
		strings.write_byte(&b, '0')
	}
	if spec.width > 0 {
		fmt.sbprintf(&b, "%d", spec.width)
	}
	if spec.precision >= 0 {
		fmt.sbprintf(&b, ".%d", spec.precision)
	}
	strings.write_byte(&b, spec.conv)
	return strings.to_string(b)
}

// Every conversion in the format is one the builtin implements.
native_printf_supported :: proc(format: string) -> bool {
	for i := 0; i < len(format); i += 1 {
		if format[i] == '\\' {
			i += 1
			continue
		}
		if format[i] != '%' {
			continue
		}
		i += 1
		number := 0
		for i < len(format) && strings.index_byte("-+ #0123456789.*hlLjzt", format[i]) >= 0 {
			number =
				number * 10 + int(format[i] - '0') if format[i] >= '0' && format[i] <= '9' else 0
			// A huge field would be built in memory before it is written.
			if number > NATIVE_PRINTF_MAX_FIELD {
				return false
			}
			i += 1
		}
		if i < len(format) && strings.index_byte("%sbcdiouxX", format[i]) < 0 {
			return false
		}
	}
	return true
}

// Widths and precisions up to this are formatted by the builtin; a larger
// one runs the printf program, which streams the field.
NATIVE_PRINTF_MAX_FIELD :: 65536

// A printf numeric operand: decimal, 0x hex, 0 octal, or 'c / "c for the
// character's code. An empty operand is 0. ok is false for trailing junk.
native_printf_int :: proc(
	arg: string,
	unsigned := false,
	overflow: ^bool = nil,
) -> (
	value: i64,
	ok: bool,
) {
	s := strings.trim_left_space(arg)
	if s == "" {
		return 0, arg == ""
	}
	if s[0] == '\'' || s[0] == '"' {
		if len(s) < 2 {
			return 0, true
		}
		r, _ := utf8.decode_rune_in_string(s[1:])
		return i64(r), true
	}
	neg := false
	if s[0] == '-' || s[0] == '+' {
		neg = s[0] == '-'
		s = s[1:]
	}
	base := 10
	if len(s) > 2 && s[0] == '0' && (s[1] == 'x' || s[1] == 'X') {
		base = 16
		s = s[2:]
	} else if len(s) > 1 && s[0] == '0' {
		base = 8
		s = s[1:]
	}
	limit := u64(max(i64)) + u64(neg)
	if unsigned {
		limit = max(u64)
	}

	magnitude: u64
	n := 0
	for n < len(s) {
		d, isdigit := native_digit(s[n], base)
		if !isdigit {
			break
		}
		if magnitude > (limit - u64(d)) / u64(base) {
			if overflow == nil {
				return 0, false
			}

			overflow^ = true
			magnitude = limit
		} else {
			magnitude = magnitude * u64(base) + u64(d)
		}

		n += 1
	}

	value = i64(0 - magnitude) if neg else i64(magnitude)
	return value, n > 0 && strings.trim_right_space(s[n:]) == ""
}

native_printf_integer :: proc(spec: Native_Printf_Spec, value: i64) -> string {
	base := 10
	switch spec.conv {
	case 'o':
		base = 8
	case 'x', 'X':
		base = 16
	}
	signed := spec.conv == 'd' || spec.conv == 'i'
	neg := signed && value < 0
	mag := u64(value)
	if neg {
		mag = u64(-(value + 1)) + 1
	}

	buf: [64]u8
	digit_set := "0123456789ABCDEF" if spec.conv == 'X' else "0123456789abcdef"
	digits_str := strconv.write_bits(buf[:], mag, base, false, 64, digit_set, {})
	if spec.precision == 0 && mag == 0 {
		digits_str = ""
	}
	b := strings.builder_make(context.temp_allocator)
	if neg {
		strings.write_byte(&b, '-')
	} else if signed && spec.plus {
		strings.write_byte(&b, '+')
	} else if signed && spec.space {
		strings.write_byte(&b, ' ')
	}
	if spec.hash && (spec.conv == 'x' || spec.conv == 'X') && mag != 0 {
		strings.write_string(&b, "0x" if spec.conv == 'x' else "0X")
	}
	prefix := len(strings.to_string(b))
	pad := spec.precision - len(digits_str)
	if spec.hash &&
	   spec.conv == 'o' &&
	   (len(digits_str) == 0 || digits_str[0] != '0') &&
	   pad <= 0 {
		pad = 1
	}
	for _ in 0 ..< max(pad, 0) {
		strings.write_byte(&b, '0')
	}
	strings.write_string(&b, digits_str)
	// The 0 flag pads with zeros after the sign, unless a precision is given.
	out := strings.to_string(b)
	if spec.zero && !spec.minus && spec.precision < 0 && len(out) < spec.width {
		z := strings.builder_make(context.temp_allocator)
		strings.write_string(&z, out[:prefix])
		for _ in 0 ..< spec.width - len(out) {
			strings.write_byte(&z, '0')
		}
		strings.write_string(&z, out[prefix:])
		return strings.to_string(z)
	}
	return out
}

// Pad to the field width with spaces (an integer's zeros are already in text).
native_printf_pad :: proc(b: ^strings.Builder, spec: Native_Printf_Spec, text: string) {
	pad := spec.width - len(text)
	if !spec.minus {
		for _ in 0 ..< max(pad, 0) {
			strings.write_byte(b, ' ')
		}
	}
	strings.write_string(b, text)
	if spec.minus {
		for _ in 0 ..< max(pad, 0) {
			strings.write_byte(b, ' ')
		}
	}
}

// ── pwd ──────────────────────────────────────────────────────────────────

native_pwd :: proc(args: []string) -> int {
	physical := false
	for arg in args[1:] {
		switch arg {
		case "-L":
			physical = false
		case "-P":
			physical = true
		case:
			fmt.eprintln("usage: pwd [-L | -P]")
			return EXIT_USAGE
		}
	}
	cwd, err := os.get_working_directory(context.temp_allocator)
	if err != nil {
		fmt.eprintfln("pwd: %v", err)
		return 1
	}
	dir := cwd
	if !physical {
		// $PWD when it names this directory by an absolute path without . or ..
		logical := os.get_env("PWD", context.temp_allocator)
		if native_same_dir(logical, cwd) {
			dir = logical
		}
	}
	return native_write_stdout("pwd", strings.concatenate({dir, "\n"}, context.temp_allocator))
}

native_same_dir :: proc(path, cwd: string) -> bool {
	if !strings.has_prefix(path, "/") {
		return false
	}
	for part in strings.split(path, "/", context.temp_allocator) {
		if part == "." || part == ".." {
			return false
		}
	}
	a, b: posix.stat_t
	return(
		posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &a) == .OK &&
		posix.stat(strings.clone_to_cstring(cwd, context.temp_allocator), &b) == .OK &&
		a.st_dev == b.st_dev &&
		a.st_ino == b.st_ino \
	)
}

// ── test and [ ───────────────────────────────────────────────────────────

Native_Test :: struct {
	args:    []string,
	pos:     int,
	err:     string,
	unknown: bool,
}

// The unary operators, by their letter: -b -c -d -e -f -g -h -k -L -n -O -G
// -p -r -s -S -t -u -w -x -z.
NATIVE_TEST_UNARY :: "bcdefghkLnOGprsStuwxz"

native_test_is_unary :: proc(op: string) -> bool {
	return len(op) == 2 && op[0] == '-' && strings.index_byte(NATIVE_TEST_UNARY, op[1]) >= 0
}

native_test_is_binary :: proc(op: string) -> bool {
	switch op {
	case "=", "==", "!=", "<", ">", "-eq", "-ne", "-lt", "-le", "-gt", "-ge", "-nt", "-ot", "-ef":
		return true
	}
	return false
}

native_test :: proc(args: []string) -> int {
	operands := args[1:]
	if args[0] == "[" {
		if len(operands) == 0 || operands[len(operands) - 1] != "]" {
			fmt.eprintln("[: missing ']'")
			return 2
		}
		operands = operands[:len(operands) - 1]
	}

	t := Native_Test {
		args = operands,
	}
	result := native_test_args(&t, operands)
	if t.unknown {
		return native_run_external(args)
	}
	if t.err != "" {
		fmt.eprintfln("%s: %s", args[0], t.err)
		return 2
	}
	return 0 if result else 1
}

// POSIX decides by the operand count up to four; longer expressions parse
// with ! > -a > -o precedence and parentheses.
native_test_args :: proc(t: ^Native_Test, a: []string) -> bool {
	switch len(a) {
	case 0:
		return false
	case 1:
		return a[0] != ""
	case 2:
		if a[0] == "!" {
			return a[1] == ""
		}
		if native_test_is_unary(a[0]) {
			return native_test_unary(t, a[0], a[1])
		}
		if strings.has_prefix(a[0], "-") && len(a[0]) == 2 {
			t.unknown = true
			return false
		}
		t.err = fmt.tprintf("%s: unary operator expected", a[0])
		return false
	case 3:
		if native_test_is_binary(a[1]) {
			return native_test_binary(t, a[0], a[1], a[2])
		}
		if a[0] == "!" {
			return !native_test_args(t, a[1:])
		}
		if a[0] == "(" && a[2] == ")" {
			return a[1] != ""
		}
		if a[1] == "-a" || a[1] == "-o" {
			break
		}
		if strings.has_prefix(a[1], "-") {
			t.unknown = true
			return false
		}
		t.err = fmt.tprintf("%s: binary operator expected", a[1])
		return false
	case 4:
		if a[0] == "!" {
			return !native_test_args(t, a[1:])
		}
		if a[0] == "(" && a[3] == ")" {
			return native_test_args(t, a[1:3])
		}
	}
	t.args = a
	t.pos = 0
	result := native_test_or(t)
	if t.err == "" && !t.unknown && t.pos < len(t.args) {
		t.err = fmt.tprintf("%s: unexpected argument", t.args[t.pos])
	}
	return result
}

native_test_or :: proc(t: ^Native_Test) -> bool {
	result := native_test_and(t)
	for t.pos < len(t.args) && t.args[t.pos] == "-o" {
		t.pos += 1
		rhs := native_test_and(t)
		result = result || rhs
	}
	return result
}

native_test_and :: proc(t: ^Native_Test) -> bool {
	result := native_test_not(t)
	for t.pos < len(t.args) && t.args[t.pos] == "-a" {
		t.pos += 1
		rhs := native_test_not(t)
		result = result && rhs
	}
	return result
}

native_test_not :: proc(t: ^Native_Test) -> bool {
	if t.pos < len(t.args) && t.args[t.pos] == "!" {
		t.pos += 1
		return !native_test_not(t)
	}
	return native_test_primary(t)
}

native_test_primary :: proc(t: ^Native_Test) -> bool {
	a := t.args
	if t.pos >= len(a) {
		t.err = "argument expected"
		return false
	}
	if a[t.pos] == "(" {
		t.pos += 1
		result := native_test_or(t)
		if t.pos >= len(a) || a[t.pos] != ")" {
			t.err = "missing ')'"
			return false
		}
		t.pos += 1
		return result
	}
	if t.pos + 2 < len(a) && native_test_is_binary(a[t.pos + 1]) {
		lhs, op, rhs := a[t.pos], a[t.pos + 1], a[t.pos + 2]
		t.pos += 3
		return native_test_binary(t, lhs, op, rhs)
	}
	if native_test_is_unary(a[t.pos]) && t.pos + 1 < len(a) {
		op, operand := a[t.pos], a[t.pos + 1]
		t.pos += 2
		return native_test_unary(t, op, operand)
	}
	t.pos += 1
	return a[t.pos - 1] != ""
}

native_test_unary :: proc(t: ^Native_Test, op, operand: string) -> bool {
	switch op[1] {
	case 'n':
		return operand != ""
	case 'z':
		return operand == ""
	case 't':
		fd, ok := native_test_int(operand)
		if !ok || fd < i64(min(i32)) || fd > i64(max(i32)) {
			t.err = fmt.tprintf("%s: integer expression expected", operand)
			return false
		}
		return bool(posix.isatty(posix.FD(fd)))
	}

	path := strings.clone_to_cstring(operand, context.temp_allocator)
	st: posix.stat_t
	switch op[1] {
	case 'h', 'L':
		return posix.lstat(path, &st) == .OK && posix.S_ISLNK(st.st_mode)
	case 'r':
		return posix.access(path, {.R_OK}) == .OK
	case 'w':
		return posix.access(path, {.W_OK}) == .OK
	case 'x':
		return posix.access(path, {.X_OK}) == .OK
	}
	if posix.stat(path, &st) != .OK {
		return false
	}
	switch op[1] {
	case 'e':
		return true
	case 'f':
		return posix.S_ISREG(st.st_mode)
	case 'd':
		return posix.S_ISDIR(st.st_mode)
	case 'b':
		return posix.S_ISBLK(st.st_mode)
	case 'c':
		return posix.S_ISCHR(st.st_mode)
	case 'p':
		return posix.S_ISFIFO(st.st_mode)
	case 'S':
		return posix.S_ISSOCK(st.st_mode)
	case 's':
		return st.st_size > 0
	case 'u':
		return .ISUID in st.st_mode
	case 'g':
		return .ISGID in st.st_mode
	case 'k':
		return .ISVXT in st.st_mode
	case 'O':
		return st.st_uid == posix.geteuid()
	case 'G':
		return st.st_gid == posix.getegid()
	}
	t.unknown = true
	return false
}

native_test_binary :: proc(t: ^Native_Test, lhs, op, rhs: string) -> bool {
	switch op {
	case "=", "==":
		return lhs == rhs
	case "!=":
		return lhs != rhs
	case "<":
		return lhs < rhs
	case ">":
		return lhs > rhs
	case "-nt", "-ot", "-ef":
		a, b: posix.stat_t
		a_ok := posix.stat(strings.clone_to_cstring(lhs, context.temp_allocator), &a) == .OK
		b_ok := posix.stat(strings.clone_to_cstring(rhs, context.temp_allocator), &b) == .OK
		newer :: proc(x, y: posix.stat_t) -> bool {
			return(
				x.st_mtim.tv_sec > y.st_mtim.tv_sec ||
				(x.st_mtim.tv_sec == y.st_mtim.tv_sec && x.st_mtim.tv_nsec > y.st_mtim.tv_nsec) \
			)
		}
		switch op {
		case "-nt":
			return a_ok && (!b_ok || newer(a, b))
		case "-ot":
			return b_ok && (!a_ok || newer(b, a))
		case:
			return a_ok && b_ok && a.st_dev == b.st_dev && a.st_ino == b.st_ino
		}
	}

	x, x_ok := native_test_int(lhs)
	y, y_ok := native_test_int(rhs)
	if !x_ok || !y_ok {
		t.err = fmt.tprintf("%s: integer expression expected", lhs if !x_ok else rhs)
		return false
	}
	switch op {
	case "-eq":
		return x == y
	case "-ne":
		return x != y
	case "-lt":
		return x < y
	case "-le":
		return x <= y
	case "-gt":
		return x > y
	case "-ge":
		return x >= y
	}
	return false
}

// An integer operand: optional blanks and sign around decimal digits.
native_test_int :: proc(s: string) -> (i64, bool) {
	trimmed := strings.trim_space(s)
	if trimmed == "" || strings.contains(trimmed, "_") {
		return 0, false
	}

	return strconv.parse_i64_of_base(trimmed, 10)
}
