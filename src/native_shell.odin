package wayu

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"

native_interrupted: bool
native_interrupt_signal: posix.Signal

native_interrupt :: proc "c" (sig: posix.Signal) {
	intrinsics.volatile_store(&native_interrupt_signal, sig)
	intrinsics.volatile_store(&native_interrupted, true)
}

// Non-restarting handlers wake a script waiting on input, a child or a
// substitution. The evaluator runs cleanup outside the signal handler.
native_script_signals :: proc() {
	action, prev: posix.sigaction_t
	action.sa_handler = native_interrupt
	posix.sigemptyset(&action.sa_mask)
	for sig in CHILD_GUARD_SIGNALS {
		if posix.sigaction(sig, nil, &prev) == .OK && rawptr(prev.sa_handler) != posix.SIG_IGN {
			posix.sigaction(sig, &action, nil)
		}
	}
}

native_stop_list :: proc(s: ^Native_Session) -> bool {
	if intrinsics.volatile_load(&native_interrupted) {
		s.status = 128 + int(intrinsics.volatile_load(&native_interrupt_signal))
		if !s.terminal {
			s.exiting = true
		}

		return true
	}

	return s.unhandled || s.exiting || s.returning || s.loop_action != .None
}

Native_Session :: struct {
	sensitive:                                                 bool,
	tty:                                                       posix.FD,
	pid:                                                       posix.pid_t,
	eval_depth:                                                int,
	prompt_gap:                                                bool,
	editor_draw:                                               virtual.Arena,
	editor_draw_ready:                                         bool,
	undo_bytes, capture_bytes, history_bytes, history_entries: int,
	capture_group:                                             posix.pid_t,
	capture_notice:                                            posix.FD,
	unhandled:                                                 bool,
	tested_status:                                             bool,
	quiet_failure:                                             bool,
	expansion_failure:                                         int,
	deferred:                                                  [dynamic]Native_Deferred,
	locals:                                                    map[string]string,
	definitions:                                               map[string]Native_Definition,
	location:                                                  Native_Location,
	shell_name:                                                string,
	loop_depth:                                                int,
	loop_action:                                               enum {
		None,
		Break,
		Continue,
	},
	positional:                                                []string,
	returning:                                                 bool,
	function_depth:                                            int,
	sub_status:                                                int,
	jump_echo:                                                 bool,
	jump_cmd:                                                  string,
	jump_hook:                                                 string,
	functions:                                                 map[string]Native_Function,
	vi_register:                                               string,
	source_depth:                                              int,
	aliases:                                                   map[string][dynamic]ShellStatement,
	config:                                                    Native_Config_State,
	vi_mode:                                                   bool,
	prompt:                                                    PromptConfigFull,
	prompt_options:                                            InteractiveConfig,
	prompt_cache:                                              Native_Prompt_Cache,
	highlight:                                                 ^Native_Highlight_Styles,
	suggest:                                                   Native_Suggest_Config,
	atuin_cache:                                               Native_Atuin_Cache,
	minimal_prompt:                                            bool,
	status:                                                    int,
	exiting:                                                   bool,
	terminal:                                                  bool,
	modes:                                                     posix.termios,
	jobs:                                                      [dynamic]Native_Job,
	next_job:                                                  int,
	last_background_pid:                                       posix.pid_t,
	completed_jobs:                                            [dynamic]Native_Job_Result,
	failed_stage:                                              int,
	pipeline_child:                                            bool,
	failure_sigpipe:                                           bool,
}

// Set when the shell starts a process (a command, a pipeline stage, a
// command substitution); the check for config changes after a line runs only
// then.
native_spawned: bool

Native_Redirect :: struct {
	target: posix.FD,
	op:     string,
	path:   ShellWord,
}
Native_Command :: struct {
	line:      int,
	words:     [dynamic]ShellWord,
	redirects: [dynamic]Native_Redirect,
}
Native_Pipeline :: struct {
	commands:   [dynamic]Native_Command,
	condition:  string,
	background: bool,
	negate:     bool,
}

native_reserved_word :: proc(word: ShellWord) -> bool {
	switch word.text {
	case "!",
	     "[[",
	     "function",
	     "select",
	     "coproc",
	     "if",
	     "then",
	     "elif",
	     "else",
	     "fi",
	     "while",
	     "until",
	     "for",
	     "do",
	     "done",
	     "case",
	     "esac",
	     "{",
	     "}":
		for active in word.active {
			if !active {
				return false
			}
		}
		return true
	}
	return false
}

native_parse :: proc(stmts: []ShellStatement) -> ([]Native_Pipeline, string) {
	result := make([dynamic]Native_Pipeline, context.temp_allocator)
	for stmt in stmts {
		if stmt.error != "" {
			return nil, stmt.error
		}
		pipe := Native_Pipeline {
			commands = make([dynamic]Native_Command, context.temp_allocator),
		}
		cmd: Native_Command
		need_word := false
		for i := 0; i < len(stmt.tokens); i += 1 {
			t := stmt.tokens[i]
			if cmd.line == 0 {
				cmd.line = t.line
			}

			if t.kind == .Word {
				if len(cmd.words) == 0 && native_reserved_word(t.word) {
					switch t.word.text {
					case "!":
						return nil, "unexpected ! inside a pipeline"
					case "[[":
						return nil, "unsupported shell construct [[ (use [ or test)"
					case "function":
						return nil,
							"unsupported shell construct function (define a function as name() { ...; })"
					}

					return nil, fmt.tprintf("unsupported shell construct %s", t.word.text)
				}
				if cmd.words.allocator.procedure == nil {
					cmd.words = make([dynamic]ShellWord, context.temp_allocator)
				}
				append(&cmd.words, t.word)
				need_word = false
				continue
			}
			target, op, redirect := native_redirection(t.op)
			if redirect {
				if i + 1 >= len(stmt.tokens) || stmt.tokens[i + 1].kind != .Word {
					return nil, "expected a redirection target"
				}
				i += 1
				if cmd.redirects.allocator.procedure == nil {
					cmd.redirects = make([dynamic]Native_Redirect, context.temp_allocator)
				}
				append(&cmd.redirects, Native_Redirect{target, op, stmt.tokens[i].word})
				continue
			}
			switch t.op {
			case "|", ";", "&", "&&", "||":
				if len(cmd.words) == 0 {
					return nil, "expected a command before operator"
				}
				append(&pipe.commands, cmd)
				cmd = {}
				need_word = t.op != ";" && t.op != "&"
				if t.op != "|" {
					if t.op == "&" && (pipe.condition == "&&" || pipe.condition == "||") {
						return nil, "background conditional lists are unsupported"
					}
					pipe.background = t.op == "&"
					append(&result, pipe)
					pipe = {
						commands  = make([dynamic]Native_Command, context.temp_allocator),
						condition = t.op,
					}
				}
			case:
				return nil, fmt.tprintf("unsupported operator %s", t.op)
			}
		}
		if len(cmd.words) > 0 {
			append(&pipe.commands, cmd)
			append(&result, pipe)
		} else if need_word || len(cmd.redirects) > 0 {
			return nil, "expected a command"
		}
	}
	return result[:], ""
}

Native_Field_Cut :: struct {
	offset:     int,
	keep_empty: bool,
}

Native_Field_Splits :: struct {
	cuts:      [dynamic]Native_Field_Cut,
	keep_last: bool,
}

// Store field boundaries before globbing. An empty quoted positional
// parameter keeps its field, unlike consecutive unquoted whitespace.
native_split_expansion :: proc(
	b: ^strings.Builder,
	value: string,
	pattern: bool,
	splits: ^Native_Field_Splits,
) {
	from := 0
	for byte_value, j in transmute([]u8)value {
		if byte_value == ' ' || byte_value == '\t' || byte_value == '\n' {
			native_expand_literal(b, value[from:j], pattern)
			append(&splits.cuts, Native_Field_Cut{len(b.buf), splits.keep_last})
			splits.keep_last = false
			from = j + 1
		}
	}

	native_expand_literal(b, value[from:], pattern)
}

native_write_parameter :: proc(
	b: ^strings.Builder,
	s: ^Native_Session,
	name, value: string,
	pattern, quoted: bool,
	splits: ^Native_Field_Splits,
) {
	if splits == nil {
		native_expand_literal(b, value, pattern)
		return
	}

	if name == "@" && quoted {
		for arg, i in s.positional {
			if i > 0 {
				append(&splits.cuts, Native_Field_Cut{len(b.buf), true})
			}

			splits.keep_last = true
			native_expand_literal(b, arg, pattern)
		}

		return
	}

	if !quoted {
		native_split_expansion(b, value, pattern, splits)
		return
	}

	splits.keep_last = true
	native_expand_literal(b, value, pattern)
}

native_expand :: proc(
	w: ShellWord,
	last: int,
	pattern := false,
	s: ^Native_Session = nil,
	splits: ^Native_Field_Splits = nil,
	preview := false,
) -> (
	string,
	bool,
) {
	b := strings.builder_make(context.temp_allocator)
	saw_capture := false
	assignment := native_assignment(w)
	for i := 0; i < len(w.text); i += 1 {
		ch := w.text[i]
		if ch == '`' && w.active[i] {
			return "", false
		}
		if ch == '~' &&
		   w.active[i] &&
		   (i == 0 ||
				   assignment &&
					   w.active[i - 1] &&
					   (w.text[i - 1] == ':' || i == strings.index_byte(w.text, '=') + 1)) &&
		   (i + 1 == len(w.text) || w.text[i + 1] == '/' || assignment && w.text[i + 1] == ':') {
			native_expand_literal(&b, native_value(s, "HOME"), pattern)
		} else if ch == '$' && w.active[i] && i + 1 < len(w.text) {
			start := i + 1
			quoted := !w.active[start]
			if strings.index_byte("?!#@*$0123456789", w.text[start]) >= 0 {
				if s == nil && w.text[start] != '?' {
					return "", false
				}

				name := w.text[start:start + 1]
				value := native_braced_value(s, name, true, last)
				native_write_parameter(&b, s, name, value, pattern, quoted, splits)
				i += 1
				continue
			}

			if w.text[start] == '(' {
				if s == nil || preview {
					return "", false
				}
				end := shell_expansion_end(w.text, start)
				if end < 0 {
					return "", false
				}
				if strings.has_prefix(w.text[start:], "((") {
					if end - start < 4 || w.text[end - 2] != ')' {
						if native_should_explain(s) {
							fmt.eprintln("wayu: expected closing )) in arithmetic expansion")
						}

						return "", false
					}

					number, err := native_arithmetic(s, w.text[start + 2:end - 2])
					if err != "" {
						if native_should_explain(s) {
							fmt.eprintfln("wayu: arithmetic expansion: %s", err)
						}

						return "", false
					}

					strings.write_string(&b, fmt.tprintf("%d", number))
					i = end - 1
					continue
				}

				source := w.text[start + 1:end - 1]
				if NATIVE_METRICS {
					saw_capture = true
				}

				// Assignments and quoted words can collect straight into the expansion buffer.
				if !pattern && (splits == nil || !w.active[start]) {
					if !native_capture(s, source, &b) {
						return "", false
					}

					i = end - 1
					continue
				}

				capture := strings.builder_make(context.allocator)
				defer strings.builder_destroy(&capture)

				ok := native_capture(s, source, &capture)
				value := strings.to_string(capture)
				if !ok {
					return "", false
				}
				native_write_parameter(&b, s, "", value, pattern, quoted, splits)
				i = end - 1
				continue
			}
			braced := w.text[start] == '{'
			if braced {
				start += 1
			}
			length :=
				braced &&
				start + 1 < len(w.text) &&
				w.text[start] == '#' &&
				w.text[start + 1] != '}'
			if length {
				start += 1
			}

			end := start
			for end < len(w.text) && w.active[end] && is_env_var_char(w.text[end]) {end += 1}
			if braced &&
			   end == start &&
			   start + 1 < len(w.text) &&
			   w.active[start] &&
			   strings.index_byte("?!#@*$", w.text[start]) >= 0 {
				end = start + 1
			}
			name := w.text[start:end]
			positional := braced && native_is_parameter_name(name)
			if braced && !positional && !is_shell_var_name(name) {
				return "", false
			}
			if positional && s == nil {
				return "", false
			}
			if braced && !length && strings.has_prefix(w.text[end:], ":-") {
				close := shell_expansion_end(w.text, start - 1)
				if close < 0 {
					return "", false
				}
				value := native_braced_value(s, name, positional, last)
				if value == "" {
					fallback, ok := native_default_word(
						w.text[end + 2:close - 1],
						last,
						s,
						preview,
					)
					if !ok {
						return "", false
					}
					value = fallback
				}
				native_write_parameter(&b, s, "", value, pattern, quoted, splits)
				i = close - 1
				continue
			}
			if braced && (end >= len(w.text) || w.text[end] != '}') {
				if s != nil && !preview {
					fmt.eprintln("wayu: unsupported parameter expansion operator")
				}

				return "", false
			}
			if end == start {
				strings.write_byte(&b, ch)
				continue
			}
			value := native_braced_value(s, name, positional, last)
			if length {
				count :=
					len(s.positional) if \
						positional && (name == "@" || name == "*") else \
						utf8.rune_count_in_string(value)
				value = fmt.tprintf("%d", count)
				name = ""
			}

			native_write_parameter(&b, s, name, value, pattern, quoted, splits)
			i = end - 1
			if braced {
				i += 1
			}
		} else {
			if pattern && ((!w.active[i] && strings.index_byte("*?[]", ch) >= 0) || ch == '\\') {
				strings.write_byte(&b, '\\')
			}
			strings.write_byte(&b, ch)
		}
	}

	if NATIVE_METRICS {
		if saw_capture {
			fmt.eprintfln("wayu-expansion bytes=%d capacity=%d", len(b.buf), cap(b.buf))
		}
	}
	return strings.to_string(b), true
}

// `${1}`, `${10}`, `${0}`, `${#}` and `${@}`: all digits, or exactly `#` / `@`.
native_is_parameter_name :: proc(name: string) -> bool {
	if len(name) == 1 && strings.index_byte("?!#@*$", name[0]) >= 0 {
		return true
	}
	if name == "" {
		return false
	}
	for c in transmute([]u8)name {
		if c < '0' || c > '9' {
			return false
		}
	}

	return true
}

// Value of a braced parameter: a positional/special parameter (s is non-nil)
// or a variable name.
native_braced_value :: proc(
	s: ^Native_Session,
	name: string,
	positional: bool,
	last: int,
) -> string {
	if !positional {
		return native_value(s, name)
	}
	switch name {
	case "#":
		return fmt.tprintf("%d", len(s.positional))
	case "$":
		return fmt.tprintf("%d", s.pid)
	case "?":
		return fmt.tprintf("%d", last)
	case "!":
		if s.last_background_pid > 0 {
			return fmt.tprintf("%d", s.last_background_pid)
		}

		return ""
	case "@", "*":
		sep := " "
		if name == "*" {
			if ifs, set := s.locals["IFS"]; set {
				_, n := utf8.decode_rune_in_string(ifs)
				sep = ifs[:min(n, len(ifs))]
			}
		}

		return strings.join(s.positional, sep, context.temp_allocator)
	}
	n, ok := strconv.parse_int(name)
	if !ok {
		return ""
	}
	if n == 0 {
		return s.shell_name
	}
	if n <= len(s.positional) {
		return s.positional[n - 1]
	}

	return ""
}

native_expand_literal :: proc(b: ^strings.Builder, v: string, pattern: bool) {
	if !pattern {
		strings.write_string(b, v)
		return
	}
	for ch in transmute([]u8)v {
		if strings.index_byte("*?[]\\", ch) >= 0 {
			strings.write_byte(b, '\\')
		}
		strings.write_byte(b, ch)
	}
}

native_arguments :: proc(w: ShellWord, s: ^Native_Session, args: ^[dynamic]string) -> bool {
	if (w.text == "$@" || w.text == "${@}") && w.active[0] && !w.active[1] {
		append(args, ..s.positional)
		return true
	}
	glob := false
	for i := 0; i < len(w.text); i += 1 {
		if w.active[i] &&
		   w.text[i] == '$' &&
		   i + 1 < len(w.text) &&
		   (w.text[i + 1] == '{' || w.text[i + 1] == '(') {
			end := shell_expansion_end(w.text, i + 1)
			if end < 0 {
				return false
			}
			i = end - 1
		} else if w.active[i] &&
		   strings.index_byte("*?[", w.text[i]) >= 0 &&
		   !(i > 0 && w.text[i - 1] == '$' && w.active[i - 1]) {
			glob = true
		}
	}
	splits := Native_Field_Splits {
		cuts = make([dynamic]Native_Field_Cut, context.temp_allocator),
	}

	value, ok := native_expand(w, s.status, glob, s, &splits)
	if !ok || strings.contains(value, "\x00") {
		return false
	}

	begin := 0
	for cut in splits.cuts {
		if (cut.offset > begin || cut.keep_empty) &&
		   !native_glob_field(value[begin:cut.offset], glob, args) {
			return false
		}

		begin = cut.offset
	}

	if len(value) > begin ||
	   splits.keep_last ||
	   (value == "" && w.quoted && len(splits.cuts) == 0) {
		return native_glob_field(value[begin:], glob, args)
	}

	return true
}

native_glob_field :: proc(field: string, glob: bool, args: ^[dynamic]string) -> bool {
	value := field
	if glob {
		pattern := value
		matches: posix.glob_t
		result := posix.glob(
			strings.clone_to_cstring(pattern, context.temp_allocator),
			{},
			nil,
			&matches,
		)
		defer posix.globfree(&matches)
		if result == .SUCCESS {
			for m in matches.gl_pathv[:matches.gl_pathc] {append(args, strings.clone(string(m), context.temp_allocator))}
			return true
		}
		if result != .NOMATCH {
			return false
		}
		b := strings.builder_make(context.temp_allocator)
		for i := 0; i < len(value); i += 1 {
			if value[i] == '\\' && i + 1 < len(value) {
				i += 1
			}
			strings.write_byte(&b, value[i])
		}
		value = strings.to_string(b)
	}
	append(args, value)
	return true
}

NATIVE_BUILTINS :: [?]string {
	"defer",
	"cd",
	"export",
	"unset",
	"exit",
	"read",
	"umask",
	"wait",
	"jobs",
	"fg",
	"bg",
	"source",
	":",
	".",
	"reload",
	"type",
	"where",
	"command",
	"return",
	"break",
	"continue",
}

// A child process cannot apply these shell operations to the session.
// Keep actual functions and programs invoked by path available.
NATIVE_REFUSED_BUILTINS :: [?]string {
	"ulimit",
	"getopts",
	"hash",
	"unalias",
	"fc",
	"local",
	"declare",
	"typeset",
	"readonly",
	"shift",
	"set",
	"eval",
	"exec",
	"trap",
	"let",
	"shopt",
	"setopt",
	"unsetopt",
	"pushd",
	"popd",
	"dirs",
	"history",
	"disown",
	"builtin",
	"times",
	"suspend",
	"logout",
	"mapfile",
	"readarray",
}

native_refused_builtin :: proc(s: ^Native_Session, name: string) -> bool {
	for builtin in NATIVE_REFUSED_BUILTINS {
		if name == builtin {
			return name not_in s.definitions && name not_in s.functions
		}
	}

	return false
}

// `alias` runs `wayu alias`: it lists, adds and removes the managed aliases
// the session loads (a change applies from the next line). It runs as a
// child, like any program, so pipes, redirections and Ctrl-C work. A managed
// function or an alias named `alias` takes precedence.
native_is_wayu_alias :: proc(s: ^Native_Session, name: string) -> bool {
	return name == "alias" && name not_in s.functions && name not_in s.definitions
}

native_wayu_alias_args :: proc(args: []string) -> []string {
	exe, err := os.get_executable_path(context.temp_allocator)
	if err != nil || exe == "" {
		exe = "wayu"
	}

	launch := make([dynamic]string, 0, len(args) + 1, context.temp_allocator)
	append(&launch, exe, "alias")
	append(&launch, ..args[1:])
	return launch[:]
}

native_is_builtin :: proc(s: ^Native_Session, name: string) -> bool {
	if name in s.definitions || name != "" && name == s.jump_cmd {
		return true
	}

	// `reload` and the utility builtins came after managed functions could use
	// the name: one keeps it.
	if (name == "reload" || native_is_utility_builtin(name)) && name in s.functions {
		return false
	}
	if native_is_utility_builtin(name) {
		return true
	}

	for builtin in NATIVE_BUILTINS {
		if name == builtin {
			return true
		}
	}
	return false
}

native_warp_query :: proc(args: []string) -> bool {
	if len(args) < 3 ||
	   args[0] != "wayu" ||
	   args[1] != "warp" ||
	   args[2] == "edit" ||
	   args[2] == "search" ||
	   args[2] == "help" {
		return false
	}
	for word in args[2:] {
		if strings.has_prefix(word, "-") {
			return false
		}
	}
	return true
}

native_builtin :: proc(s: ^Native_Session, args: []string) -> int {
	if native_warp_query(args) {
		return warp_jump(args[2:], s)
	}
	if s.jump_cmd != "" && args[0] == s.jump_cmd {
		return native_jump(s, args)
	}

	if definition, ok := s.definitions[args[0]]; ok {
		if s.function_depth >= 64 {
			fmt.eprintln("wayu: function nesting too deep")
			return 1
		}
		previous := s.positional
		s.positional = args[1:]
		s.function_depth += 1
		location := definition.location
		location.path = strings.clone(location.path, context.temp_allocator)
		mark := len(s.deferred)
		native_eval_at(s, strings.clone(definition.body, context.temp_allocator), location)
		native_run_deferred(s, mark)
		s.function_depth -= 1
		s.positional = previous
		s.returning = false
		return s.status
	}
	if native_refused_builtin(s, args[0]) {
		fmt.eprintfln(
			"wayu: %s is a builtin of other shells that the native shell does not have",
			args[0],
		)
		return EXIT_EXEC_NOT_FOUND
	}

	if native_is_utility_builtin(args[0]) {
		return native_utility_builtin(args)
	}
	switch args[0] {
	case "defer":
		fmt.eprintln("defer requires a standalone foreground command")
		return EXIT_USAGE
	case "where", "type", "command":
		return native_lookup(s, args)
	case "break", "continue":
		if s.loop_depth == 0 || len(args) != 1 {
			fmt.eprintfln("%s: requires an enclosing loop", args[0])
			return EXIT_USAGE
		}
		s.loop_action = .Break if args[0] == "break" else .Continue
		return 0
	case "return":
		if s.function_depth == 0 {
			fmt.eprintln("return can only end a function. Use exit to end a script.")
			return EXIT_USAGE
		}

		if len(args) > 2 {
			fmt.eprintln("return accepts at most one numeric exit status")
			return EXIT_USAGE
		}
		code := s.status
		if len(args) == 2 {
			v, ok := native_test_int(args[1])
			if !ok {
				fmt.eprintln("return expects a numeric exit status")
				return EXIT_USAGE
			}

			code = int(v & 255)
		}
		s.returning = true
		return code
	case ":":
		return 0
	case "source", ".":
		if len(args) != 2 {
			fmt.eprintfln("usage: %s FILE", args[0])
			return EXIT_USAGE
		}
		return native_source(s, args[1])
	case "reload":
		if len(args) != 1 {
			fmt.eprintln("usage: reload")
			return EXIT_USAGE
		}

		return 0 if native_reload(s) else EXIT_CONFIG
	case "read":
		return native_read(s, args)
	case "umask":
		return native_umask(args)
	case "jobs", "fg", "bg", "wait":
		return native_jobs_command(s, args)
	case "exit":
		code := s.status
		if len(args) > 2 {
			fmt.eprintln("exit accepts at most one numeric exit status")
			return EXIT_USAGE
		}
		if len(args) == 2 {
			v, ok := native_test_int(args[1])
			if !ok {
				fmt.eprintln("exit: expected an integer")
				return EXIT_USAGE
			}
			code = int(v & 255)
		}
		s.exiting = true
		return code
	case "cd":
		if len(args) > 2 {
			fmt.eprintln("cd: expected at most one directory")
			return EXIT_USAGE
		}
		dest := os.get_env("HOME", context.temp_allocator) if len(args) == 1 else args[1]
		rc := native_cd(s, dest)
		if rc == 0 && dest == "-" {
			fmt.println(os.get_env("PWD", context.temp_allocator))
		}

		return rc
	case "export", "unset":
		for arg in args[1:] {
			name, eq, value := strings.partition(arg, "=")
			if !is_shell_var_name(name) || (args[0] == "unset" && eq != "") {
				fmt.eprintfln("%s: invalid variable name", args[0])
				return EXIT_USAGE
			}
			if args[0] == "unset" {
				native_forget(&s.locals, name)
				if !os.unset_env(name) {
					return 1
				}
			} else {
				if eq == "" {
					value = native_value(s, name)
				}
				if os.set_env(name, value) != nil {
					return 1
				}
				native_forget(&s.locals, name)
			}
		}
	case:
		return -1
	}
	return 0
}

native_cd :: proc(s: ^Native_Session, directory: string) -> int {
	dest := directory
	old, _ := os.get_working_directory(context.temp_allocator)
	if dest == "-" {
		dest = os.get_env("OLDPWD", context.temp_allocator)
	}
	// Save the old directory by descriptor. Even if its name changes
	// during cd, a failed getcwd can still roll back.
	before := posix.open(".", {.DIRECTORY, .CLOEXEC})
	defer if before >= 0 do posix.close(before)

	if dest == "" || posix.chdir(strings.clone_to_cstring(dest, context.temp_allocator)) != .OK {
		fmt.eprintfln("cd: cannot enter %s", dest)
		return 1
	}
	new_dir, err := os.get_working_directory(context.temp_allocator)
	if err != nil {
		fmt.eprintfln("cd: cannot determine the path of %s: %v", dest, err)
		if before < 0 || posix.fchdir(before) != .OK {
			_ = os.unset_env("PWD")
			fmt.eprintln("cd: could not return to the previous directory")
		}

		return 1
	}

	native_forget(&s.locals, "PWD")
	native_forget(&s.locals, "OLDPWD")
	_ = os.set_env("OLDPWD", old)
	_ = os.set_env("PWD", new_dir)
	if s.terminal && s.jump_hook == "pwd" && new_dir != old {
		native_jump_record(new_dir)
	}

	return 0
}

native_redirection :: proc(operator: string) -> (posix.FD, string, bool) {
	i := 0
	for i < len(operator) && operator[i] >= '0' && operator[i] <= '9' {i += 1}
	op := operator[i:]
	if op != ">" && op != "<" && op != ">>" && op != ">&" && op != "<&" {
		return 0, "", false
	}
	fd := 0 if op[0] == '<' else 1
	if i != 0 {
		if i != 1 || operator[0] > '2' {
			return 0, "", false
		}
		fd = int(operator[0] - '0')
	}
	return posix.FD(fd), op, true
}

native_redirect :: proc(cmd: Native_Command, s: ^Native_Session) -> bool {
	for r in cmd.redirects {
		path, ok := native_expand(r.path, s.status, false, s)
		if !ok || strings.contains(path, "\x00") {
			return false
		}
		file := strings.clone_to_cstring(path, context.temp_allocator)
		fd: posix.FD
		target := r.target
		if r.op == "<&" || r.op == ">&" {
			if len(path) != 1 || path[0] < '0' || path[0] > '2' {
				if native_should_explain(s) {
					fmt.eprintln("wayu: expected descriptor 0, 1, or 2")
				}

				return false
			}
			if posix.dup2(posix.FD(path[0] - '0'), target) < 0 {
				return false
			}
			continue
		}
		if r.op == "<" {
			fd = posix.open(file, {})
		} else {
			flags := posix.O_Flags{.WRONLY, .CREAT}
			if r.op == ">" {
				flags += {.TRUNC}
			} else {
				flags += {.APPEND}
			}
			fd = posix.open(file, flags, transmute(posix.mode_t)posix._mode_t(0o666))
		}
		if fd < 0 {
			if native_should_explain(s) {
				fmt.eprintfln("wayu: cannot open %s: %s", path, posix.strerror(posix.errno()))
			}

			return false
		}
		if fd != target {
			ok = posix.dup2(fd, target) >= 0
			posix.close(fd)
			if !ok {
				return false
			}
		}
	}
	return true
}

// Put a standard descriptor back after a redirected builtin and close the
// saved copy. If it can't be restored, the session's own input or output
// stays on the redirect's file: stop the shell (status 71) instead of writing
// its later output there.
native_restore_fd :: proc(s: ^Native_Session, saved, target: posix.FD) {
	for posix.dup2(saved, target) < 0 {
		if posix.errno() == .EINTR {
			continue
		}
		message := "wayu: cannot restore a standard descriptor after a redirect; exiting\n"
		posix.write(
			saved if target == posix.STDERR_FILENO else posix.STDERR_FILENO,
			raw_data(message),
			len(message),
		)
		s.exiting = true
		s.status = EXIT_OSERR
		break
	}
	posix.close(saved)
}

// Shell-private copies must survive builtin redirection but never an exec.
// Keep them above all three standard descriptors even when one was closed.
native_saved_fd :: proc(fd: posix.FD) -> posix.FD {
	return posix.FD(posix.fcntl(fd, .DUPFD_CLOEXEC, c.int(3)))
}

native_pipeline :: proc(s: ^Native_Session, p: Native_Pipeline) -> int {
	s.failed_stage = 0
	s.failure_sigpipe = false
	s.expansion_failure = 0
	if p.background {
		// Finished jobs are collected only at the prompt and by jobs/wait:
		// a script that started jobs in a loop kept each one as a zombie
		// until fork failed. Collect them here, and cap the running ones.
		native_jobs_reap(s)
		if len(s.jobs) >= NATIVE_ACTIVE_JOB_LIMIT {
			fmt.eprintfln(
				"wayu: %d background jobs are running; wait for some before starting more",
				len(s.jobs),
			)
			return 1
		}
	}
	grouped := s.terminal || p.background
	job: Native_Job
	gate: [2]posix.FD
	if grouped {
		if posix.pipe(&gate) != .OK {
			return 1
		}

		// A later stage may evaluate a substitution while the gate is open.
		for fd in gate {
			if posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC)) < 0 {
				posix.close(gate[0])
				posix.close(gate[1])
				return 1
			}
		}
	}

	previous := posix.FD(-1)
	failed := false
	for cmd, idx in p.commands {
		s.failed_stage = idx
		args := make([dynamic]string, context.temp_allocator)
		argv := make([dynamic]cstring, context.temp_allocator)
		prefix := 0
		for prefix < len(cmd.words) && native_assignment(cmd.words[prefix]) {prefix += 1}
		s.sub_status = 0
		for w in cmd.words[prefix:] {
			if len(args) > 0 && args[0] == "export" && native_assignment(w) {
				value, ok := native_expand(w, s.status, false, s)
				if !ok || strings.contains(value, "\x00") {
					failed = true
					break
				}

				append(&args, value)
				continue
			}

			if !native_arguments(w, s, &args) {
				if s.expansion_failure == 0 && native_should_explain(s) {
					fmt.eprintln("wayu: invalid word expansion")
				}

				failed = true
				break
			}
		}

		if failed {
			break
		}
		if s.terminal && native_history_sensitive_args(args[:]) {
			s.sensitive = true
		}

		only := len(args) == 0
		name := ""
		if !only {
			name = args[0]
		}
		saved := make([dynamic]Native_Binding, context.temp_allocator)
		defer native_restore(s, saved[:])
		for w in cmd.words[:prefix] {
			value, ok := native_expand(w, s.status, false, s)
			if !ok || strings.contains(value, "\x00") {
				failed = true
				break
			}
			key, _, v := strings.partition(value, "=")
			if only && len(p.commands) == 1 && !p.background {
				native_assign(s, key, v)
			} else {
				append(&saved, native_bind(s, key, v))
			}
		}
		if failed {
			break
		}

		builtin :=
			only ||
			native_is_builtin(s, name) ||
			native_warp_query(args[:]) ||
			native_refused_builtin(s, name)
		if builtin && len(p.commands) == 1 && !p.background {
			if grouped {
				posix.close(gate[0])
				posix.close(gate[1])
			}
			if name == "defer" {
				return native_register_defer(s, args[1:], cmd.redirects[:])
			}

			if len(cmd.redirects) == 0 {
				return s.sub_status if only else native_builtin(s, args[:])
			}
			in_fd := native_saved_fd(posix.STDIN_FILENO)
			out_fd := native_saved_fd(posix.STDOUT_FILENO)
			defer if in_fd >= 0 {
				native_restore_fd(s, in_fd, posix.STDIN_FILENO)
			}

			defer if out_fd >= 0 {
				native_restore_fd(s, out_fd, posix.STDOUT_FILENO)
			}

			err_fd := native_saved_fd(posix.STDERR_FILENO)
			defer if err_fd >= 0 {
				native_restore_fd(s, err_fd, posix.STDERR_FILENO)
			}

			if in_fd < 0 || out_fd < 0 || err_fd < 0 || !native_redirect(cmd, s) {
				return max(s.expansion_failure, 1)
			}
			return s.sub_status if only else native_builtin(s, args[:])
		}
		launch := args[:]
		if fn, found := s.functions[name]; found && !builtin {
			launch = native_function_args(fn, args[:])
		} else if !builtin && native_is_wayu_alias(s, name) {
			launch = native_wayu_alias_args(args[:])
		}

		for arg in launch {append(&argv, strings.clone_to_cstring(arg, context.temp_allocator))}
		append(&argv, nil)
		fds: [2]posix.FD
		more := idx + 1 < len(p.commands)
		if more && posix.pipe(&fds) != .OK {
			failed = true
			break
		}
		native_spawned = true
		pid := posix.fork()
		if pid == 0 {
			for sig in CHILD_GUARD_SIGNALS {
				posix.signal(sig, auto_cast posix.SIG_DFL)
			}

			posix.signal(.SIGQUIT, auto_cast posix.SIG_DFL)
			posix.signal(.SIGPIPE, auto_cast posix.SIG_DFL)
			if grouped {
				posix.close(gate[1])
				for sig in ([3]posix.Signal {
						.SIGTSTP,
						.SIGTTIN,
						.SIGTTOU,
					}) {posix.signal(sig, auto_cast posix.SIG_DFL)}
				ch: u8
				for posix.read(gate[0], &ch, 1) < 0 && posix.errno() == .EINTR {}
				posix.close(gate[0])
			}
			if previous >= 0 {
				if posix.dup2(previous, posix.STDIN_FILENO) < 0 {
					posix._exit(1)
				}
				posix.close(previous)
			}
			if more {
				posix.close(fds[0])
				if posix.dup2(fds[1], posix.STDOUT_FILENO) < 0 {
					posix._exit(1)
				}
				posix.close(fds[1])
			}
			if !native_redirect(cmd, s) {
				posix._exit(c.int(max(s.expansion_failure, 1)))
			}
			if builtin {
				if only {
					posix._exit(c.int(s.sub_status))
				}
				if name == "fg" || name == "bg" {
					fmt.eprintfln("%s: job control requires the foreground shell", name)
					posix._exit(1)
				}
				s.jobs = nil
				s.completed_jobs = nil
				s.last_background_pid = 0
				s.terminal = false
				s.pipeline_child = true
				native_pipeline_child_process = true
				rc := native_builtin(s, args[:])
				fallback_sigpipe := native_external_sigpipe && native_is_utility_builtin(args[0])
				if (s.failure_sigpipe || fallback_sigpipe) &&
				   rc == 128 + int(posix.Signal.SIGPIPE) {
					// Preserve a producer's real signal through a native function stage.
					posix.kill(posix.getpid(), .SIGPIPE)
				}

				posix._exit(c.int(rc))
			}

			posix.execvp(argv[0], raw_data(argv[:]))
			err := posix.errno()
			if native_should_explain(s) {
				#partial switch err {
				case .ENOENT:
					if strings.contains(launch[0], "/") {
						fmt.eprintfln("wayu: cannot find %s or its interpreter", launch[0])
					} else {
						fmt.eprintfln(
							"wayu: cannot find the command %s or its interpreter. Check the spelling and PATH.",
							launch[0],
						)
					}

				case .EACCES:
					fmt.eprintfln("wayu: permission denied when running %s", launch[0])
					if strings.contains(launch[0], "/") &&
					   strings.has_suffix(launch[0], ".wy") &&
					   os.is_file(launch[0]) &&
					   posix.access(argv[0], {.R_OK}) == .OK &&
					   posix.access(argv[0], {.X_OK}) != .OK {
						fmt.eprintfln(
							"To run this Wayu script, use: wayu %s",
							shell_quote(launch[0], .ZSH),
						)
					}

				case:
					fmt.eprintfln("wayu: cannot run %s: %s", launch[0], posix.strerror(err))
				}
			}

			posix._exit(EXIT_EXEC_NOT_FOUND if err == .ENOENT else EXIT_EXEC_NOT_RUNNABLE)
		}
		if more {
			posix.close(fds[1])
		}
		if pid < 0 {
			if more {
				posix.close(fds[0])
			}
			failed = true
			break
		}
		if grouped {
			if job.group == 0 {
				job.shared_capture_group = s.capture_group != 0
				job.group = s.capture_group if job.shared_capture_group else pid
			}
			// Children wait on gate until the parent assigns the whole pipeline
			// to its group and hands over the terminal.
			if posix.setpgid(pid, job.group) != .OK {
				failed = true
			}
		}

		append(&job.members, Native_Process{pid = pid})
		if previous >= 0 {
			posix.close(previous)
		}
		previous = fds[0] if more else -1
	}
	if previous >= 0 {
		posix.close(previous)
	}
	if failed {
		for member in job.members {posix.kill(member.pid, .SIGKILL)}
	}
	if grouped {
		if !failed && !p.background && s.terminal && posix.tcsetpgrp(s.tty, job.group) != .OK {
			failed = true
			posix.killpg(job.group, .SIGKILL)
		}
		posix.close(gate[0])
		posix.close(gate[1])
		if !failed {
			job.name = strings.clone(p.commands[0].words[0].text)
			rc := 0
			if !p.background {
				rc = native_job_wait(s, &job, false, &s.failed_stage)
			}
			if p.background || !native_job_done(&job) {
				s.next_job += 1
				job.id = s.next_job
				append(&s.jobs, job)
				if p.background {
					s.last_background_pid = job.members[len(job.members) - 1].pid
					// A recycled PID refers to this job. Its predecessor is still waitable by job ID.
					for &result in s.completed_jobs {
						if result.pid == s.last_background_pid {
							result.pid = 0
						}
					}
				}

				if s.terminal {
					fmt.eprintfln("[%d] %d", job.id, job.members[len(job.members) - 1].pid)
				}
			} else {
				native_job_destroy(&job)
			}
			return rc
		}
	}

	defer delete(job.members)

	forwarded := false
	for &member in job.members {
		status: c.int
		waited: posix.pid_t
		for {
			// A signal addressed to the script alone must also reach its
			// foreground pipeline. Never signal the caller's process group.
			if !forwarded && intrinsics.volatile_load(&native_interrupted) {
				for child in job.members {
					if child.state == .Running {
						posix.kill(child.pid, intrinsics.volatile_load(&native_interrupt_signal))
					}
				}

				forwarded = true
			}

			waited = posix.waitpid(member.pid, &status, {})
			if waited >= 0 || posix.errno() != .EINTR {
				break
			}
		}

		if waited < 0 {
			member.status = 1
		} else {
			native_process_status(&member, status)
		}
	}

	if failed {
		return max(1, s.expansion_failure)
	}

	rc := native_job_status(&job, &s.failed_stage)
	s.failure_sigpipe = rc != 0 && job.members[s.failed_stage].signal == .SIGPIPE
	return rc
}

native_continues :: proc(tokens: []ShellToken) -> bool {
	if len(tokens) == 0 {
		return false
	}

	last := tokens[len(tokens) - 1]
	return last.kind == .Op && (last.op == "|" || last.op == "&&" || last.op == "||")
}

// Probe one complete list using the ordinary parser. Only open blocks ask
// for another logical line. The parser can discard each consumed token batch:
// the complete source is evaluated once, with the current aliases, as before.
// Keep input unbuffered so read and external commands see the next byte.
Native_Stdin :: struct {
	text:             strings.Builder,
	line:             ^int,
	eof, interactive: bool,
}

native_stdin_next :: proc(p: ^Native_Parser, initial := false) -> bool {
	first := initial
	input := p.input
	if input == nil || input.eof {
		return false
	}

	context.allocator = context.temp_allocator
	b := &input.text
	start := len(b.buf)
	if !first {
		start += 1
	}

	for {
		if !first {
			strings.write_byte(b, '\n')
			if input.interactive {
				fmt.eprint("> ")
			}
		}

		for {
			if !input.interactive && intrinsics.volatile_load(&native_interrupted) {
				input.eof = true
				return false
			}

			ch: u8
			n := posix.read(posix.STDIN_FILENO, &ch, 1)
			if n < 0 && posix.errno() == .EINTR {
				continue
			}

			if n <= 0 {
				input.eof = true
				break
			}

			if ch == '\n' {
				input.line^ += 1
				break
			}

			strings.write_byte(b, ch)
		}

		source := strings.to_string(b^)
		line := source[start:]
		parts := shell_parse_statements(line, .POSIX, true)
		if len(parts) == 0 {
			if first || input.eof {
				return false
			}

			start = len(source) + 1
			continue
		}

		last := parts[len(parts) - 1]
		if !input.eof && native_unfinished_statement(last) {
			first = false
			continue
		}

		next := native_parser(nil, line, parts[:])
		p.tokens, p.i, p.source, p.err = next.tokens, 0, source, next.err
		for &token in p.tokens {
			token.start += start
			token.end += start
		}

		return p.err == "" && len(p.tokens) > 0
	}
}

native_unfinished_statement :: proc(last: ShellStatement) -> bool {
	return(
		strings.has_prefix(last.error, "unterminated") ||
		last.error == "trailing backslash" ||
		native_continues(last.tokens[:]) \
	)
}

native_incomplete :: proc(source: string) -> bool {
	parts := shell_parse_statements(source, .POSIX, true)
	defer shell_statements_destroy(&parts)

	if len(parts) == 0 {
		return false
	}

	last := parts[len(parts) - 1]
	parser := native_parser(nil, source, parts[:])
	_ = native_list(&parser)

	return native_unfinished_statement(last) || parser.incomplete
}

native_eval :: proc(s: ^Native_Session, source: string) {
	// A caller may test a function's status. Fail inside its body normally,
	// then deliver that status to the caller without aborting its own list.
	tested, quiet := s.tested_status, s.quiet_failure
	s.quiet_failure = quiet || tested
	s.tested_status = false
	defer {
		s.tested_status, s.quiet_failure = tested, quiet
		if tested {
			s.unhandled = false
		}
	}


	stmts := shell_parse_statements(source, .POSIX, true)
	defer shell_statements_destroy(&stmts)

	parser := native_parser(s, source, stmts[:])
	nodes := native_list(&parser)
	if parser.err != "" || parser.i != len(parser.tokens) {
		location := s.location
		if parser.error_line > 0 {
			location.line = parser.error_line
		} else if len(parser.tokens) > 0 {
			location.line = parser.tokens[min(parser.i, len(parser.tokens) - 1)].line
		}

		fmt.eprintfln(
			"%s: %s",
			native_location_label(location),
			parser.err if parser.err != "" else "unexpected block delimiter",
		)
		s.status = 2
		s.unhandled = true
		return
	}
	// Only the outermost evaluation releases memory per command: a nested
	// one (a function body, a sourced file) runs inside a command that does.
	s.eval_depth += 1
	defer s.eval_depth -= 1

	native_run_list(s, nodes, scratch = s.eval_depth == 1)
}

native_load_interactive :: proc(s: ^Native_Session) {
	startup := fmt.tprintf("%s/config.wayu", wayu.config)
	if os.exists(startup) {
		s.status = native_source(s, startup)
	}
}

run_native_shell :: proc(
	command: Maybe(string) = nil,
	login := false,
	parameters: []string = nil,
	source_name := "-c",
	load_interactive := false,
	stdin_parameters: []string = nil,
) {
	interactive := command == nil && bool(posix.isatty(posix.STDIN_FILENO))
	if !interactive {
		native_script_signals()
	}

	s: Native_Session
	s.pid = posix.getpid()
	s.shell_name = "wayu"
	s.positional = stdin_parameters
	if len(parameters) > 0 {
		s.shell_name = parameters[0]
		s.positional = parameters[1:]
	}
	s.locals = make(map[string]string)
	s.definitions = make(map[string]Native_Definition)
	s.aliases = make(map[string][dynamic]ShellStatement)
	if login {
		native_login_path()
	}

	// A launcher may have chdir'd without updating its environment.
	// Preserve a valid logical name (including a symlink) when possible.
	if cwd, err := os.get_working_directory(context.temp_allocator); err == nil {
		if !native_same_dir(os.get_env("PWD", context.temp_allocator), cwd) {
			_ = os.set_env("PWD", cwd)
		}
	} else {
		_ = os.unset_env("PWD")
	}

	native_configure(&s)
	native_jump_configure(&s)
	native_functions_load(&s)
	if login {
		path := fmt.tprintf("%s/login.wayu", wayu.config)
		if os.exists(path) {
			s.status = native_source(&s, path)
			if s.exiting {
				native_run_deferred(&s, 0)
				wayu_exit(s.status)
			}
		}
	}
	if line, supplied := command.(string); supplied {
		if load_interactive && !s.unhandled {
			native_load_interactive(&s)
		}

		if !s.unhandled && !s.exiting {
			native_eval_at(&s, line, {source_name, 1})
		}

		native_stop_list(&s)
		native_run_deferred(&s, 0)
		wayu_exit(s.status)
	}
	prompt_arena: virtual.Arena
	if interactive {
		if posix.tcgetpgrp(0) == posix.getpgrp() && posix.tcgetattr(0, &s.modes) == .OK {
			s.tty = native_saved_fd(posix.STDIN_FILENO)
			if s.tty < 0 {
				fmt.eprintln("wayu: cannot save the controlling terminal")
				wayu_exit(EXIT_OSERR)
			}

			s.terminal = true
		}

		if s.terminal {
			s.suggest = native_suggest_defaults()
			if content, ok := get_cached_toml_content(); ok {
				// The editor resets the command arena after each submission.
				// Keep all parsed prompt strings alive for the interactive session.
				if virtual.arena_init_growing(&prompt_arena) == nil {
					// Static: the prompt tables parsed here keep this allocator for
					// the session, after the block ends.
					@(static) prompt_stop: Fail_Stop
					context.temp_allocator = fail_stop_arena(&prompt_stop, &prompt_arena)
					context.allocator = context.temp_allocator
					native_suggest_configure(&s.suggest, content)
					s.highlight = native_highlight_styles()
					s.prompt_options = parse_interactive_config(content)
					s.vi_mode = s.prompt_options.vi_mode
					if prompt_is_enabled(content) {
						s.prompt = parse_full_prompt_config(content)
					}
				}
			}
			for sig in ([3]posix.Signal {
					.SIGTSTP,
					.SIGTTIN,
					.SIGTTOU,
				}) {posix.signal(sig, auto_cast posix.SIG_IGN)}
		}
		interrupt_action: posix.sigaction_t
		interrupt_action.sa_handler = native_interrupt
		posix.sigemptyset(&interrupt_action.sa_mask)
		posix.sigaction(.SIGINT, &interrupt_action, nil)
		posix.signal(.SIGQUIT, auto_cast posix.SIG_IGN)
	}
	if interactive || load_interactive {
		native_load_interactive(&s)
	}

	history := Native_History {
		byte_limit  = s.history_bytes,
		entry_limit = s.history_entries,
	}

	if s.terminal && s.suggest.enabled {
		history.shell_commands = native_read_shell_history(s.history_bytes, s.history_entries)
	}
	stdin_line := 1
	for first_prompt := true; !s.exiting && (interactive || !s.unhandled); first_prompt = false {
		s.unhandled = false
		// Only a process the line started can have changed the config files:
		// after a line of builtins the check before the next line suffices.
		if first_prompt || native_spawned || !s.terminal {
			native_reload_if_changed(&s)
		}
		native_spawned = false
		native_jobs_reap(&s)
		// The editor writes the blank line with the prompt, in one write.
		if interactive && !first_prompt && !s.terminal {
			fmt.eprintln()
		}
		s.prompt_gap = !first_prompt

		if s.terminal {
			if s.jump_hook == "prompt" {
				if dir, err := os.get_working_directory(context.temp_allocator); err == nil {
					native_jump_record(dir)
				}
			}

			// A queued command is written, with whatever other sessions
			// appended, once the prompt is up; otherwise read their records now.
			if history.pending == nil {
				_ = native_history_sync(&history)
			}
			line, ok := native_edit_line(&s, &history)
			if !ok {
				break
			}
			if len(line) > 0 {
				intrinsics.volatile_store(&native_interrupted, false)
				// A change made while the prompt waited applies to this line.
				native_reload_if_changed(&s)
				s.sensitive = false
				started := time.now()
				native_eval_at(&s, line, {"", 1})
				// Recorded once it has run, so the record carries its outcome,
				// and written after the next prompt is drawn.
				native_history_defer(
					&history,
					"" if s.sensitive || native_history_is_sensitive(line) else line,
					{
						time = time.to_unix_seconds(started),
						duration_ms = i64(time.duration_milliseconds(time.since(started))),
						exit = s.status,
					},
				)
			}
			free_all(context.temp_allocator)
			continue
		}
		if interactive {
			fmt.eprint("wayu> ")
		}
		start_line := stdin_line
		input := Native_Stdin {
			text        = strings.builder_make(context.temp_allocator),
			line        = &stdin_line,
			interactive = interactive,
		}
		probe := Native_Parser {
			input = &input,
		}
		if native_stdin_next(&probe, true) {
			_ = native_list(&probe)
		}

		if !interactive && native_stop_list(&s) {
			break
		}

		native_reload_if_changed(&s)
		native_eval_at(
			&s,
			strings.to_string(input.text),
			{"" if interactive else "stdin", start_line},
		)
		free_all(context.temp_allocator)
		if input.eof {
			break
		}
	}
	native_history_flush(&history)
	native_atuin_cache_destroy(&s.atuin_cache)
	if !interactive {
		native_stop_list(&s)
	}

	native_run_deferred(&s, 0)
	wayu_exit(s.status)
}

// The most input `read` consumes for one line (NUL bytes, which are dropped,
// included): `read x </dev/zero` stops instead of spinning forever.
NATIVE_READ_LINE_BYTES_MAX :: 16 * 1024 * 1024

native_read :: proc(s: ^Native_Session, args: []string) -> int {
	raw := len(args) == 3 && args[1] == "-r"
	if (!raw && len(args) != 2) || !is_shell_var_name(args[len(args) - 1]) {
		fmt.eprintln("usage: read [-r] NAME")
		return EXIT_USAGE
	}

	line := strings.builder_make(context.temp_allocator)
	escaped := false
	// A seekable input (a regular file) is read a block at a time and the
	// offset moved back to just after the line, as bash does: one system
	// call per byte made a read loop over a file 3 times slower than bash's.
	// A pipe or terminal is read a byte at a time, so nothing past the line
	// is taken from the next reader.
	seekable := posix.lseek(0, 0, .CUR) >= 0
	buf: [4096]u8
	consumed := 0
	for {
		if intrinsics.volatile_load(&native_interrupted) {
			return 130
		}

		if consumed >= NATIVE_READ_LINE_BYTES_MAX {
			fmt.eprintfln(
				"read: line longer than %d MiB",
				NATIVE_READ_LINE_BYTES_MAX / (1024 * 1024),
			)
			return 1
		}

		n := posix.read(0, &buf[0], len(buf) if seekable else 1)
		if n < 0 {
			if posix.errno() == .EINTR {
				if intrinsics.volatile_load(&native_interrupted) {
					return 130
				}

				continue
			}

			fmt.eprintfln("read: %v", posix.errno())
			return 1
		}

		if n == 0 {
			native_assign(s, args[len(args) - 1], strings.to_string(line))
			return 1
		}

		consumed += n
		for ch, i in buf[:n] {
			if ch == '\n' && !escaped {
				if i + 1 < n {
					posix.lseek(0, posix.off_t(i + 1 - n), .CUR)
				}
				native_assign(s, args[len(args) - 1], strings.to_string(line))
				return 0
			}

			if !raw && !escaped && ch == '\\' {
				escaped = true
				continue
			}

			if ch != '\n' && ch != 0 {
				strings.write_byte(&line, ch)
			}

			escaped = false
		}
	}
}

native_umask :: proc(args: []string) -> int {
	if len(args) == 1 {
		mask := posix.umask(transmute(posix.mode_t)posix._mode_t(0o777))
		posix.umask(mask)
		fmt.printfln("%04o", transmute(posix._mode_t)mask)
		return 0
	}

	if len(args) == 2 && len(args[1]) > 0 && len(args[1]) <= 4 {
		value: posix._mode_t
		for digit in transmute([]u8)args[1] {
			if digit < '0' || digit > '7' {
				fmt.eprintln("umask: expected an octal mask from 0000 to 0777")
				return EXIT_USAGE
			}

			value = value * 8 + posix._mode_t(digit - '0')
		}

		if value <= 0o777 {
			posix.umask(transmute(posix.mode_t)value)
			return 0
		}
	}

	fmt.eprintln("usage: umask [0000-0777]")
	return EXIT_USAGE
}
