// optimize.odin - `wayu optimize`: absorb rc-file lines into wayu
//
// Installers append lines to the shell's startup files after the line that
// loads wayu: `source <(tool completion zsh)` (forks the tool at every
// start), `fpath=(dir $fpath)` + a second `compinit` (a full completion
// rebuild), `export PATH=dir:$PATH`, aliases and exports. `wayu optimize`
// moves the lines it can prove equivalent into wayu and removes them from
// the rc file (backup first, `wayu backup restore` undoes it):
//
//   source <(cmd args) / . <(cmd args) / eval "$(cmd args)"  (zsh, bash)
//   cmd args | source                                        (fish)
//       -> entries.json `generators`: core runs `_wayu_evalcache cmd args`
//          (output cached, re-run when the binary changes). Only from the
//          interactive rc file (.zshrc / .bashrc; fish: every config file),
//          only when the args name an init/completion/hook/shellenv/activate
//          subcommand, and emitted in interactive shells only (zsh/bash).
//   fpath=(dir $fpath) / FPATH=dir:$FPATH                       (zsh)
//       -> entries.json `fpath` (put on fpath before wayu's compinit)
//   compinit / autoload -Uz compinit [&& compinit -C ...]       (zsh)
//       -> removed: wayu already runs compinit (it was a second rebuild)
//   export PATH=dir:$PATH / path=(dir $path)
//   set -gx PATH dir $PATH / fish_add_path dir                  (fish)
//       -> PATH entries (in front of the wayu list, in the order the shell
//          would end up with)
//   alias name=value / alias name value                         (fish)
//       -> aliases (value must have no expansion)
//   export NAME=value / set -gx NAME value                      (fish)
//       -> constants; a secret-looking name/value is stored encrypted
//          (`const add --secret` semantics)
//
// Only lines AFTER the line that loads wayu are considered (files in load
// order), only when that line is a plain `source` (rc_loader_plain), only in
// files whose every reader has loaded wayu (optimize_file_covered), and only
// top-level statements: anything inside if/for/while/case/function bodies,
// multi-line or compound statements, values with command substitution /
// globs / variables wayu can't resolve stays untouched. So does a line that
// appends a directory to PATH or fpath: wayu puts its own in front.
//
// The classifier (rc_classify_line / rc_scan_content) is pure; the command
// handler, the prompt-hook notice (`--notify`), `[settings] auto_optimize`
// and the doctor check are below it.

package wayu

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

// ============================================================================
// Classifier (pure)
// ============================================================================

RcKind :: enum {
	KEEP,
	GENERATOR,
	FPATH,
	COMPINIT,
	PATH,
	ALIAS,
	ENV,
}

// One classified statement. Strings are temp-allocated. Values (dirs, env
// values) are in wayu's stored form: `$NAME` expands, a leading `~` is
// written as `$HOME`.
RcClass :: struct {
	kind:     RcKind,
	cmd:      string, // GENERATOR: the command (a bare name on PATH)
	args:     string, // GENERATOR: its args, [tools] args syntax
	prepend:  []string, // PATH / FPATH: dirs put in front (left to right)
	appends:  []string, // PATH / FPATH: dirs put at the end (the statement stays)
	name:     string, // ALIAS / ENV
	value:    string, // ALIAS / ENV
	secret:   bool, // ENV: looks secret -> stored encrypted
	run_only: bool, // ENV: retain the narrower scope when updating a secret
	reason:   string, // KEEP: why it stays (static or temp)
}

// What the classifier may assume about where a statement is.
RcContext :: struct {
	shell:       ShellType,
	// The interactive rc file (.zshrc / .bashrc; every fish config file):
	// generator lines are only moved from there.
	interactive: bool,
	// Variables a moved value may reference: always HOME/USER/LOGNAME, plus
	// constants wayu already exports and ones moved earlier in the scan.
	known_vars:  []string,
	eval_only:   bool, // The loader emits only constants, PATH and aliases.
}

// Subcommand words that mark a generator whose output is static shell code
// (safe to cache): `zoxide init zsh`, `kubectl completion zsh`,
// `conda shell.zsh hook`, `brew shellenv`, `mise activate zsh`.
RC_GENERATOR_WORDS :: []string {
	"init",
	"completion",
	"completions",
	"hook",
	"shellenv",
	"activate",
	"virtualenv-init",
}

// Env names never moved: wayu's own location/state, the shell's own
// variables, and the list-valued ones handled as PATH/FPATH.
RC_ENV_DENY :: []string {
	"PATH",
	"FPATH",
	"MANPATH",
	"HOME",
	"SHELL",
	"ZDOTDIR",
	"PWD",
	"OLDPWD",
	"SHLVL",
	"IFS",
	"PS1",
	"PS2",
	"PS3",
	"PS4",
	"PROMPT",
	"RPROMPT",
	"RPS1",
	"PROMPT_COMMAND",
	"XDG_DATA_HOME",
	"XDG_CONFIG_HOME",
	"XDG_CACHE_HOME",
	"XDG_STATE_HOME",
	"XDG_RUNTIME_DIR",
	"HISTFILE",
	"fish_user_paths",
	"fish_complete_path",
	"fish_function_path",
}

RC_BASE_VARS :: []string{"HOME", "USER", "LOGNAME"}

@(private = "file")
rc_keep :: proc(reason: string) -> RcClass {
	return RcClass{kind = .KEEP, reason = reason}
}

// Classify one line (or a `\`-continued statement) on its own. For tests and
// callers holding a single statement; rc files go through rc_scan_content.
@(require) // used only by the unit tests
rc_classify_line :: proc(line: string, ctx: RcContext) -> RcClass {
	context.allocator = context.temp_allocator
	stmts := shell_parse_statements(line, .FISH if ctx.shell == .FISH else .POSIX)
	if len(stmts) == 0 {
		return rc_keep("blank or comment")
	}
	if len(stmts) > 1 {
		return rc_keep("several statements")
	}
	if len(stmts[0].error) > 0 {
		return rc_keep(stmts[0].error)
	}
	return rc_classify_statement(stmts[0].tokens[:], line, ctx)
}

// Classify the tokens of one top-level statement. `raw` is its source text.
// A statement that appends a directory stays: wayu puts its directories in
// front of the shell's. So does one whose entry the store would refuse,
// instead of failing the save later.
rc_classify_statement :: proc(toks: []ShellToken, raw: string, ctx: RcContext) -> RcClass {
	c := rc_classify_statement_any(toks, raw, ctx)
	if len(c.appends) > 0 {
		return rc_keep(
			fmt.tprintf(
				"appends to %s: wayu puts its directories in front",
				"fpath" if c.kind == .FPATH else "PATH",
			),
		)
	}

	if reason := rc_store_refusal(c, ctx.shell); len(reason) > 0 {
		return rc_keep(reason)
	}

	return c
}

// Why entries.json could not hold what `c` adds ("" when it can): the
// strict reader's own answer for a store with only those entries.
@(private = "file")
rc_store_refusal :: proc(c: RcClass, shell: ShellType) -> string {
	context.allocator = context.temp_allocator
	store := EntryStore {
		version = ENTRIES_FORMAT_VERSION,
	}

	switch c.kind {
	case .KEEP, .COMPINIT:
		return ""
	case .ALIAS:
		append(&store.aliases, StoreAlias{name = c.name, value = c.value})
	case .ENV:
		append(
			&store.env,
			StoreEnv{name = c.name, value = "" if c.secret else c.value, secret = c.secret},
		)
	case .GENERATOR:
		append(&store.generators, StoreGenerator{shell_config_name(shell), c.cmd, c.args})
	case .PATH:
		for d in c.prepend {
			// The real key is derived when the entry is added.
			append(&store.paths, StorePath{fmt.tprintf("p%d", len(store.paths)), d})
		}
	case .FPATH:
		for d in c.prepend {
			// The merge adds a repeated dir once.
			if !slice.contains(store.fpath[:], d) {
				append(&store.fpath, d)
			}
		}
	}

	_, err, ok := entries_parse(entries_serialize(&store))
	return "" if ok else err
}

@(private = "file")
rc_classify_statement_any :: proc(toks: []ShellToken, raw: string, ctx: RcContext) -> RcClass {
	context.allocator = context.temp_allocator
	if len(toks) == 0 || toks[0].kind != .Word {
		return rc_keep("not a simple command")
	}
	first := toks[0].word.text
	if rc_loads_wayu(raw) {
		return rc_keep("loads wayu")
	}

	if ctx.shell == .FISH {
		switch first {
		case "alias":
			return rc_classify_alias(toks, ctx)
		case "set":
			return rc_classify_fish_set(toks, ctx)
		case "fish_add_path":
			return rc_classify_fish_add_path(toks, ctx)
		}
		return rc_classify_fish_generator(toks, ctx)
	}

	switch first {
	case "source", ".", "eval":
		return rc_classify_generator(toks, raw, ctx)
	case "alias":
		return rc_classify_alias(toks, ctx)
	case "export":
		if len(toks) == 2 && toks[1].kind == .Word {
			w := toks[1].word
			eq := strings.index_byte(w.text, '=')
			if eq <= 0 {
				return rc_keep("export without a value")
			}
			name := w.text[:eq]
			if name == "PATH" || (name == "FPATH" && ctx.shell == .ZSH) {
				return rc_classify_colon_list(name, w.text[eq + 1:], w.active[eq + 1:], ctx)
			}
			return rc_classify_env(name, w.text[eq + 1:], w.active[eq + 1:], ctx)
		}
		return rc_keep("export of several names or with options")
	case "autoload", "compinit":
		if ctx.shell == .ZSH {
			return rc_classify_compinit(toks)
		}
		return rc_keep("not a zsh rc file")
	}

	// Assignments: PATH=..., path=(...), fpath+=(...).
	eq := strings.index_byte(first, '=')
	if eq > 0 {
		lhs := first[:eq]
		appending := strings.has_suffix(lhs, "+")
		if appending {
			lhs = lhs[:len(lhs) - 1]
		}
		switch {
		case (lhs == "PATH" || (lhs == "FPATH" && ctx.shell == .ZSH)) && !appending:
			if len(toks) != 1 {
				return rc_keep("not a single assignment")
			}
			return rc_classify_colon_list(lhs, first[eq + 1:], toks[0].word.active[eq + 1:], ctx)
		case (lhs == "path" || lhs == "fpath") && ctx.shell == .ZSH:
			return rc_classify_zsh_array(lhs, appending, first[eq + 1:], toks, ctx)
		}
	}
	return rc_keep("not a recognised pattern")
}

// Is the word fully literal (no expansion of any kind would happen)?
@(private = "file")
rc_word_literal :: proc(w: ShellWord) -> bool {
	for c, i in transmute([]byte)w.text {
		if !w.active[i] {
			continue
		}
		switch c {
		case '$', '`', '*', '?', '[', ']', '~', '{', '}', '\\', '!':
			return false
		}
	}
	return true
}

// Can the generator word be written bare in [tools] args?
@(private = "file")
rc_bare_arg :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for c in transmute([]byte)s {
		switch {
		case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z', c >= '0' && c <= '9':
		case c == '-' ||
		     c == '_' ||
		     c == '.' ||
		     c == '/' ||
		     c == ',' ||
		     c == ':' ||
		     c == '+' ||
		     c == '@' ||
		     c == '%' ||
		     c == '=':
		case:
			return false
		}
	}
	return true
}

// cmd + args from the words of a generator command (`ng completion script`),
// or ok=false with a reason. A trailing `2>/dev/null` is dropped (the
// evalcache discards stderr too).
@(private = "file")
rc_generator_from_tokens :: proc(
	inner: []ShellToken,
	ctx: RcContext,
) -> (
	cmd, args: string,
	reason: string,
	ok: bool,
) {
	toks := inner
	n := len(toks)
	if n >= 3 &&
	   toks[n - 3].kind == .Word &&
	   toks[n - 3].word.text == "2" &&
	   toks[n - 2].kind == .Op &&
	   toks[n - 2].op == ">" &&
	   toks[n - 1].kind == .Word &&
	   toks[n - 1].word.text == "/dev/null" {
		toks = toks[:n - 3]
	}
	if len(toks) == 0 {
		reason = "empty command"; return
	}
	words := make([dynamic]string, context.temp_allocator)
	for t in toks {
		if t.kind != .Word {
			reason = "the command uses shell operators"; return
		}
		if !rc_word_literal(t.word) {
			reason = "the command has expansions"; return
		}
		append(&words, t.word.text)
	}
	if !is_safe_alias_name(words[0]) ||
	   strings.contains_rune(words[0], '/') ||
	   words[0] == "wayu" {
		reason = "the command is not a plain name on PATH"
		return
	}
	if len(words) < 2 {
		reason = "no init/completion subcommand"; return
	}
	marked := false
	for w in words[1:] {
		for g in RC_GENERATOR_WORDS {
			if w == g || strings.has_suffix(w, fmt.tprintf("-%s", g)) {
				marked = true
			}
		}
	}
	if !marked {
		reason = "output may change between runs (no init/completion/hook subcommand)"; return
	}
	b := strings.builder_make(context.temp_allocator)
	for w, i in words[1:] {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		if rc_bare_arg(w) {
			strings.write_string(&b, w)
		} else {
			strings.write_string(&b, shell_single_quote(w, context.temp_allocator))
		}
	}
	if _, r, valid := tool_args_to_shell(strings.to_string(b), context.temp_allocator); !valid {
		reason = r
		return
	}
	return words[0], strings.to_string(b), "", true
}

// source <(cmd args) / . <(cmd args) / eval "$(cmd args)"
@(private = "file")
rc_classify_generator :: proc(toks: []ShellToken, raw: string, ctx: RcContext) -> RcClass {
	inner: []ShellToken
	first := toks[0].word.text
	if first == "eval" {
		if len(toks) != 2 || toks[1].kind != .Word {
			return rc_keep("eval of several words")
		}
		w := toks[1].word.text
		if !strings.has_prefix(w, "$(") ||
		   !strings.has_suffix(w, ")") ||
		   strings.has_prefix(w, "$((") {
			return rc_keep("eval of something other than \"$(...)\"")
		}
		// Unquoted $(...) is word-split and globbed before eval: not the same
		// as sourcing the output.
		if !strings.contains(raw, `"$(`) {
			return rc_keep("eval of an unquoted $(...)")
		}
		stmts := shell_parse_statements(w[2:len(w) - 1], .POSIX)
		if len(stmts) != 1 || len(stmts[0].error) > 0 {
			return rc_keep("eval of a compound command")
		}
		inner = stmts[0].tokens[:]
	} else {
		// source <( ... )
		if len(toks) < 5 ||
		   toks[1].kind != .Op ||
		   toks[1].op != "<" ||
		   toks[2].kind != .Op ||
		   toks[2].op != "(" ||
		   toks[len(toks) - 1].kind != .Op ||
		   toks[len(toks) - 1].op != ")" {
			return rc_keep("sources a file")
		}
		inner = toks[3:len(toks) - 1]
	}
	if !ctx.interactive {
		return rc_keep("generator outside the interactive rc file")
	}
	cmd, args, reason, ok := rc_generator_from_tokens(inner, ctx)
	if !ok {
		return rc_keep(reason)
	}
	return RcClass{kind = .GENERATOR, cmd = cmd, args = args}
}

// fish: `cmd args | source`
@(private = "file")
rc_classify_fish_generator :: proc(toks: []ShellToken, ctx: RcContext) -> RcClass {
	n := len(toks)
	if n < 3 ||
	   toks[n - 2].kind != .Op ||
	   toks[n - 2].op != "|" ||
	   toks[n - 1].kind != .Word ||
	   (toks[n - 1].word.text != "source" && toks[n - 1].word.text != ".") {
		return rc_keep("not a recognised pattern")
	}
	if !ctx.interactive {
		return rc_keep("generator outside the interactive rc file")
	}
	cmd, args, reason, ok := rc_generator_from_tokens(toks[:n - 2], ctx)
	if !ok {
		return rc_keep(reason)
	}
	return RcClass{kind = .GENERATOR, cmd = cmd, args = args}
}

// `autoload [-Uz] compinit`, `compinit [-C -i -u -d FILE]`, joined by ; / &&.
@(private = "file")
rc_classify_compinit :: proc(toks: []ShellToken) -> RcClass {
	i := 0
	seen := false
	for i < len(toks) {
		// One simple command up to the next ; or &&.
		j := i
		for j < len(toks) && toks[j].kind == .Word {j += 1}
		cmd := toks[i:j]
		if len(cmd) == 0 {
			return rc_keep("not a compinit call")
		}
		for t, k in cmd {
			// The dump file after -d may be `~/...` / "$ZDOTDIR/...".
			if k > 0 && cmd[k - 1].word.text == "-d" {
				continue
			}
			if !rc_word_literal(t.word) {
				return rc_keep("compinit with expansions")
			}
		}
		switch cmd[0].word.text {
		case "autoload":
			names := 0
			for t in cmd[1:] {
				w := t.word.text
				if strings.has_prefix(w, "-") || strings.has_prefix(w, "+") {
					continue
				}
				if w != "compinit" {
					return rc_keep("autoloads other functions")
				}
				names += 1
			}
			if names != 1 {
				return rc_keep("not a compinit call")
			}
		case "compinit":
			for k := 1; k < len(cmd); k += 1 {
				w := cmd[k].word.text
				if w == "-d" && k + 1 < len(cmd) {
					k += 1; continue
				}
				if !strings.has_prefix(w, "-") {
					return rc_keep("compinit with arguments")
				}
			}
			seen = true
		case:
			return rc_keep("not a compinit call")
		}
		if j < len(toks) {
			op := toks[j].op
			if op != ";" && op != "&&" {
				return rc_keep("compinit combined with other commands")
			}
			j += 1
		}
		i = j
	}
	_ = seen
	return RcClass{kind = .COMPINIT}
}

// `alias name=value` (zsh/bash/fish) or `alias name value` (fish).
@(private = "file")
rc_classify_alias :: proc(toks: []ShellToken, ctx: RcContext) -> RcClass {
	for t in toks {
		if t.kind != .Word {
			return rc_keep("alias combined with other commands")
		}
	}
	name, value: string
	vw: ShellWord
	switch {
	case len(toks) == 2:
		w := toks[1].word
		eq := strings.index_byte(w.text, '=')
		if eq <= 0 {
			return rc_keep("alias lookup, not a definition")
		}
		name = w.text[:eq]
		value = w.text[eq + 1:]
		vw = ShellWord {
			text   = value,
			active = w.active[eq + 1:],
		}
		if !rc_word_literal(ShellWord{text = name, active = w.active[:eq]}) {
			return rc_keep("alias name with expansions")
		}
	case len(toks) == 3 && ctx.shell == .FISH:
		name = toks[1].word.text
		vw = toks[2].word
		value = vw.text
		if !rc_word_literal(toks[1].word) {
			return rc_keep("alias name with expansions")
		}
	case:
		return rc_keep("alias with options or several definitions")
	}
	if !is_safe_alias_name(name) || strings.has_prefix(name, "-") {
		return rc_keep("alias name wayu can't manage")
	}
	if len(value) == 0 {
		return rc_keep("empty alias")
	}
	if !rc_word_literal(vw) {
		return rc_keep("alias value is expanded when defined")
	}
	if strings.contains_any(value, "\n\r") {
		return rc_keep("multi-line alias")
	}
	return RcClass{kind = .ALIAS, name = name, value = value}
}

// A shell word as a wayu value (see RcClass). Expansions allowed: `$NAME` /
// `${NAME}` of known variables and a leading `~`.
rc_word_value :: proc(
	text: string,
	active: []bool,
	ctx: RcContext,
) -> (
	value: string,
	reason: string,
	ok: bool,
) {
	b := strings.builder_make(context.temp_allocator)
	i := 0
	for i < len(text) {
		c := text[i]
		if !active[i] {
			// A quoted `$NAME` stays literal in the shell but would expand
			// in wayu; a quoted leading `~` likewise.
			if c == '$' &&
			   i + 1 < len(text) &&
			   (text[i + 1] == '{' || var_name_prefix_len(text[i + 1:]) > 0) {
				return "", "quoted '$'", false
			}
			if c == '~' && i == 0 {
				return "", "quoted '~'", false
			}
			strings.write_byte(&b, c)
			i += 1
			continue
		}
		switch c {
		case '$':
			rest := text[i + 1:]
			name: string
			if len(rest) > 0 && rest[0] == '{' {
				n := var_name_prefix_len(rest[1:])
				if n == 0 || 1 + n >= len(rest) || rest[1 + n] != '}' {
					return "", "parameter expansion", false
				}
				name = rest[1:1 + n]
				i += 3 + n
			} else {
				n := var_name_prefix_len(rest)
				if n == 0 {
					return "", "command substitution or special parameter", false
				}
				name = rest[:n]
				i += 1 + n
			}
			if !slice.contains(ctx.known_vars, name) && !slice.contains(RC_BASE_VARS, name) {
				return "", fmt.tprintf("uses $%s, which wayu doesn't define", name), false
			}
			if i < len(text) && var_name_prefix_len(text[i:i + 1]) > 0 ||
			   (i < len(text) && text[i] >= '0' && text[i] <= '9') {
				fmt.sbprintf(&b, "${{%s}}", name)
			} else {
				fmt.sbprintf(&b, "$%s", name)
			}
		case '~':
			if i != 0 || (len(text) > 1 && text[1] != '/') {
				return "", "'~' that wayu can't expand", false
			}
			strings.write_string(&b, "$HOME")
			i += 1
		case '`', '*', '?', '[', ']', '{', '}', '!':
			return "", "expansion wayu can't reproduce", false
		case:
			strings.write_byte(&b, c)
			i += 1
		}
	}
	return strings.to_string(b), "", true
}

// `export NAME=value` / `set -gx NAME value`
@(private = "file")
rc_classify_env :: proc(name, text: string, active: []bool, ctx: RcContext) -> RcClass {
	if !is_shell_var_name(name) {
		return rc_keep("not a variable name")
	}
	if slice.contains(RC_ENV_DENY, name) ||
	   strings.has_prefix(name, "WAYU_") ||
	   strings.has_prefix(name, "_WAYU") {
		return rc_keep("a variable wayu or the shell manages")
	}
	if len(text) == 0 {
		return rc_keep("empty value")
	}
	value, reason, ok := rc_word_value(text, active, ctx)
	if !ok {
		return rc_keep(reason)
	}
	if strings.contains_any(value, "\n\r") {
		return rc_keep("multi-line value")
	}
	secret := looks_secret(name, value)
	if secret && strings.contains_rune(value, '$') {
		return rc_keep("secret-looking value with variables")
	}
	return RcClass{kind = .ENV, name = name, value = value, secret = secret}
}

// Is `s` a reference to variable `name`: `$name` / `${name}` (and, for zsh
// arrays, `$name[@]` / `${name[@]}`)? (Built with concatenation: fmt
// formats read `{` as an argument index.)
@(private = "file")
rc_is_self_ref :: proc(s, name: string, array: bool) -> bool {
	t := context.temp_allocator
	if s == strings.concatenate({"$", name}, t) || s == strings.concatenate({"${", name, "}"}, t) {
		return true
	}
	return(
		array &&
		(s == strings.concatenate({"$", name, "[@]"}, t) ||
				s == strings.concatenate({"${", name, "[@]}"}, t)) \
	)
}

// `PATH=a:b:$PATH:c` (also FPATH): dirs before $PATH are prepended, after
// it appended.
@(private = "file")
rc_classify_colon_list :: proc(name, text: string, active: []bool, ctx: RcContext) -> RcClass {
	pre := make([dynamic]string, context.temp_allocator)
	post := make([dynamic]string, context.temp_allocator)
	seen_self := false
	start := 0
	for i := 0; i <= len(text); i += 1 {
		if i < len(text) && text[i] != ':' {
			continue
		}
		seg, seg_active := text[start:i], active[start:i]
		start = i + 1
		if rc_is_self_ref(seg, name, false) && len(seg_active) > 0 && seg_active[0] {
			if seen_self {
				return rc_keep(fmt.tprintf("$%s appears twice", name))
			}
			seen_self = true
			continue
		}
		if len(seg) == 0 {
			return rc_keep("empty entry (the current directory)")
		}
		v, reason, ok := rc_word_value(seg, seg_active, ctx)
		if !ok {
			return rc_keep(reason)
		}
		append(&post if seen_self else &pre, v)
	}
	if !seen_self {
		return rc_keep(fmt.tprintf("replaces $%s instead of extending it", name))
	}
	if len(pre) + len(post) == 0 {
		return rc_keep("no directories")
	}
	return RcClass {
		kind = .FPATH if name == "FPATH" else .PATH,
		prepend = pre[:],
		appends = post[:],
	}
}

// zsh `path=(a $path)`, `fpath=($fpath b)`, `fpath+=(b)`, `fpath+=b`.
@(private = "file")
rc_classify_zsh_array :: proc(
	name: string,
	appending: bool,
	rhs: string,
	toks: []ShellToken,
	ctx: RcContext,
) -> RcClass {
	words: []ShellToken
	if len(rhs) > 0 {
		// `fpath+=dir` (one element) — `fpath=dir` would replace it.
		if !appending || len(toks) != 1 {
			return rc_keep("replaces the array")
		}
		w := toks[0].word
		v, reason, ok := rc_word_value(rhs, w.active[len(w.text) - len(rhs):], ctx)
		if !ok {
			return rc_keep(reason)
		}
		out := make([]string, 1, context.temp_allocator)
		out[0] = v
		return RcClass{kind = .FPATH if name == "fpath" else .PATH, appends = out}
	}
	if len(toks) < 3 ||
	   toks[1].kind != .Op ||
	   toks[1].op != "(" ||
	   toks[len(toks) - 1].kind != .Op ||
	   toks[len(toks) - 1].op != ")" {
		return rc_keep("not an array assignment")
	}
	words = toks[2:len(toks) - 1]
	pre := make([dynamic]string, context.temp_allocator)
	post := make([dynamic]string, context.temp_allocator)
	seen_self := appending
	for t in words {
		if t.kind != .Word {
			return rc_keep("array with operators")
		}
		w := t.word
		if rc_is_self_ref(w.text, name, true) {
			if seen_self {
				return rc_keep(fmt.tprintf("$%s appears twice", name))
			}
			seen_self = true
			continue
		}
		v, reason, ok := rc_word_value(w.text, w.active, ctx)
		if !ok {
			return rc_keep(reason)
		}
		append(&post if seen_self else &pre, v)
	}
	if !seen_self {
		return rc_keep(fmt.tprintf("replaces $%s instead of extending it", name))
	}
	if len(pre) + len(post) == 0 {
		return rc_keep("no directories")
	}
	return RcClass {
		kind = .FPATH if name == "fpath" else .PATH,
		prepend = pre[:],
		appends = post[:],
	}
}

// fish `set -gx NAME value` / `set -gx PATH dir $PATH`
@(private = "file")
rc_classify_fish_set :: proc(toks: []ShellToken, ctx: RcContext) -> RcClass {
	exported, global, universal := false, false, false
	i := 1
	for i < len(toks) && toks[i].kind == .Word && strings.has_prefix(toks[i].word.text, "-") {
		f := toks[i].word.text
		switch f {
		case "--export":
			exported = true
		case "--global":
			global = true
		case "--universal":
			universal = true
		case:
			if strings.has_prefix(f, "--") {
				return rc_keep("set with options wayu doesn't model")
			}
			for c in f[1:] {
				switch c {
				case 'x':
					exported = true
				case 'g':
					global = true
				case 'U':
					universal = true
				case:
					return rc_keep("set with options wayu doesn't model")
				}
			}
		}
		i += 1
	}
	if universal {
		return rc_keep("universal variable (persisted by fish)")
	}
	_ = global
	if i >= len(toks) || toks[i].kind != .Word {
		return rc_keep("set without a name")
	}
	name := toks[i].word.text
	vals := toks[i + 1:]
	for t in vals {
		if t.kind != .Word {
			return rc_keep("set combined with other commands")
		}
	}
	if name == "PATH" {
		pre := make([dynamic]string, context.temp_allocator)
		post := make([dynamic]string, context.temp_allocator)
		seen_self := false
		for t in vals {
			if t.word.text == "$PATH" && t.word.active[0] {
				if seen_self {
					return rc_keep("$PATH appears twice")
				}
				seen_self = true
				continue
			}
			v, reason, ok := rc_word_value(t.word.text, t.word.active, ctx)
			if !ok {
				return rc_keep(reason)
			}
			append(&post if seen_self else &pre, v)
		}
		if !seen_self {
			return rc_keep("replaces $PATH instead of extending it")
		}
		if len(pre) + len(post) == 0 {
			return rc_keep("no directories")
		}
		return RcClass{kind = .PATH, prepend = pre[:], appends = post[:]}
	}
	if !exported {
		return rc_keep("not exported")
	}
	if len(vals) != 1 {
		return rc_keep("list value")
	}
	return rc_classify_env(name, vals[0].word.text, vals[0].word.active, ctx)
}

// fish `fish_add_path [-g -p -a -m -P] dir...`
@(private = "file")
rc_classify_fish_add_path :: proc(toks: []ShellToken, ctx: RcContext) -> RcClass {
	appending := false
	dirs := make([dynamic]string, context.temp_allocator)
	for t in toks[1:] {
		if t.kind != .Word {
			return rc_keep("fish_add_path combined with other commands")
		}
		w := t.word.text
		if strings.has_prefix(w, "-") {
			switch w {
			case "-a", "--append":
				appending = true
			case "-p",
			     "--prepend",
			     "-g",
			     "--global",
			     "-U",
			     "--universal",
			     "-m",
			     "--move",
			     "-P",
			     "--path":
			case:
				return rc_keep("fish_add_path with options wayu doesn't model")
			}
			continue
		}
		v, reason, ok := rc_word_value(w, t.word.active, ctx)
		if !ok {
			return rc_keep(reason)
		}
		append(&dirs, v)
	}
	if len(dirs) == 0 {
		return rc_keep("no directories")
	}
	if appending {
		return RcClass{kind = .PATH, appends = dirs[:]}
	}
	return RcClass{kind = .PATH, prepend = dirs[:]}
}

// One statement of an rc file and its class.
RcFinding :: struct {
	first_line: int, // 1-based, inclusive
	last_line:  int,
	class:      RcClass,
}

// Block nesting after a statement. kw: if/case/for/while/until/select/
// repeat/{ (fish: if/for/while/function/begin/switch) minus their closers;
// paren: `(` minus `)` (an unmatched `)` is a case pattern: ignored);
// foreach: zsh `foreach` minus `end`, apart from kw so that an `end` which
// is not a loop's (a case pattern) never closes another block. bash only:
// array: the `paren` level of an open `name=(`, 0 when none; cond: inside
// `[[ ... ]]`.
RcDepth :: struct {
	kw:      int,
	paren:   int,
	foreach: int,
	array:   int,
	cond:    bool,
}

// Is the word written without any quoting? Only then can it be a brace or
// a keyword.
@(private = "file")
rc_word_plain :: proc(w: ShellWord) -> bool {
	return !w.quoted && slice.all_of(w.active, true)
}

// Does the statement leave a command open, so that the next statement is
// part of it: a trailing `&&`, `||`, `|` or `|&`, or a function header
// (`name ()`, `function name [()]`) whose body comes next?
@(private = "package")
rc_leaves_open :: proc(toks: []ShellToken, shell: ShellType) -> bool {
	n := len(toks)
	if n == 0 {
		return false
	}

	if last := toks[n - 1]; last.kind == .Op {
		switch last.op {
		case "&&", "||", "|", "|&":
			return true
		}
	}

	if shell == .FISH || toks[0].kind != .Word {
		return false // fish function bodies are blocks (rc_depth_delta)
	}

	parens := n >= 3 && toks[n - 2].op == "(" && toks[n - 1].op == ")"
	names := toks[:n - 2] if parens else toks
	if len(names) == 2 && names[1].kind == .Word {
		return rc_word_plain(names[0].word) && names[0].word.text == "function"
	}

	// `name=()` is an empty array.
	return parens && len(names) == 1 && !strings.has_suffix(names[0].word.text, "=")
}

// The WORD of a file test's operands `-f WORD` (or `-r`, `-e`, `-s`).
@(private = "file")
rc_file_test_operand :: proc(toks: []ShellToken) -> (file: ShellWord, ok: bool) {
	if len(toks) != 2 || !rc_word_plain(toks[0].word) {
		return
	}

	switch toks[0].word.text {
	case "-f", "-r", "-e", "-s":
		return toks[1].word, true
	}

	return
}

// Do two words name the same file: the same text, expanded in the same
// places (`"~/x"` is not `~/x`)?
@(private = "file")
rc_same_file_word :: proc(a, b: ShellWord) -> bool {
	if a.text != b.text {
		return false
	}

	for c, i in transmute([]byte)a.text {
		switch c {
		case '$', '`', '~':
			if a.active[i] != b.active[i] {
				return false
			}
		}
	}

	return true
}

// Is the word one command substitution of a simple command and nothing else:
// `$(cmd args)` or backticks, bare or in double quotes? (`eval '[[ ... ]] &&
// source ...'` may load wayu under a condition.)
@(private = "file")
rc_one_substitution :: proc(w: ShellWord) -> bool {
	n := len(w.text)
	if n == 0 || !w.active[0] || !w.active[n - 1] {
		return false
	}

	inner := ""
	switch {
	case n > 3 && strings.has_prefix(w.text, "$(") && w.text[n - 1] == ')':
		inner = w.text[2:n - 1]
	case n > 2 && w.text[0] == '`' && w.text[n - 1] == '`':
		inner = w.text[1:n - 1]
	}
	return len(inner) > 0 && !strings.contains_any(inner, "&|;<>()`\n\r")
}

// Does the statement (which loads wayu) load it in every shell that reaches
// it? `source WORD`, `. WORD` or `eval "$(cmd args)"` (also after `builtin`
// or `command`), the same `source` behind a test that its file exists, or the
// line `wayu init` writes.
@(private = "file")
rc_loader_plain :: proc(toks: []ShellToken, raw: string, ctx: ^RcContext) -> bool {
	if strings.trim_space(raw) == bootstrap_source_line(shell_config_name(ctx.shell)) {
		return true
	}

	// The words before and after the one `&&`; any other operator does more.
	split := -1
	for t, i in toks {
		if t.kind == .Word {
			continue
		}

		if t.op != "&&" || split >= 0 {
			return false
		}

		split = i
	}

	if split < 0 {
		words := toks
		if len(words) == 3 &&
		   (words[0].word.text == "builtin" || words[0].word.text == "command") {
			words = words[1:]
		}

		if len(words) != 2 {
			return false
		}

		switch words[0].word.text {
		case "source", ".":
			return true
		case "eval":
			ctx.eval_only = rc_one_substitution(words[1].word)
			return ctx.eval_only
		}

		return false
	}

	test, load := toks[:split], toks[split + 1:]
	if len(test) < 3 || len(load) != 2 || !rc_word_plain(test[0].word) {
		return false
	}

	if load[0].word.text != "source" && load[0].word.text != "." {
		return false
	}

	operands := test[1:]
	closer := ""
	switch test[0].word.text {
	case "[":
		closer = "]"
	case "[[":
		closer = "]]"
	case "test":
	case:
		return false
	}

	if len(closer) > 0 {
		if operands[len(operands) - 1].word.text != closer {
			return false
		}

		operands = operands[:len(operands) - 1]
	}

	file, ok := rc_file_test_operand(operands)
	return ok && rc_same_file_word(file, load[1].word)
}

// Block nesting after the statement `toks`, added to `d`.
//
// zsh reads a lone `}` as a closing brace anywhere on a line. bash reads it
// as one only where a command starts, or directly after `fi`, `done`,
// `esac`, `}`, `]]`, or the `)` that closes a subshell or an arithmetic
// command; anywhere else it is an ordinary word: an argument (`echo }`), a
// redirection's file, an array element, a word of `[[ ... ]]`, or what
// follows `a=(1)` or `<(cmd)`. Checked with bash 3.2.57 and 5.3.9; they
// differ only after `]]` and `))`, where 3.2 rejects the text. When it isn't
// certain that `}` closes the block, the block stays open: the lines after
// it then stay in the rc file.
@(private = "package")
rc_depth_delta :: proc(toks: []ShellToken, shell: ShellType, d: ^RcDepth) {
	bash := shell == .BASH
	cmdpos := true
	closes := !d.cond && d.array == 0 // bash: would a `}` here close a block?
	header := false // the previous token ends a function header's `()`
	groups := make([dynamic]bool, context.temp_allocator) // bash: open `(`: a command?
	for t, i in toks {
		after_header := header
		header = false
		if t.kind == .Op {
			switch t.op {
			case "(":
				d.paren += 1
				if bash && !d.cond && d.array == 0 && i > 0 {
					prev := toks[i - 1]
					if prev.kind == .Word &&
					   prev.end == t.start &&
					   strings.has_suffix(prev.word.text, "=") {
						d.array = d.paren
						closes = false
					}
				}

				append(&groups, closes)
			case ")":
				array := d.array > 0 && d.paren == d.array
				if array {
					d.array = 0
				}

				if d.paren > 0 {
					d.paren -= 1
				}
				// A `(` of an earlier statement: unknown, so not a command.
				closes = pop(&groups) if len(groups) > 0 else false
				header = !array && i > 0 && toks[i - 1].op == "("
			case:
				closes = !d.cond && d.array == 0 && !strings.contains_any(t.op, "<>")
			}
			// A redirection target named "done" or "fi" is data.
			cmdpos = !strings.contains_any(t.op, "<>")
			continue
		}

		w := t.word.text if rc_word_plain(t.word) else ""
		if shell == .FISH {
			if cmdpos {
				switch w {
				case "if", "for", "while", "function", "begin", "switch":
					d.kw += 1
				case "end":
					if d.kw > 0 {
						d.kw -= 1
					}
				}
			}
			// `else if` continues the open `if`.
			cmdpos = w == "and" || w == "or" || w == "not" || w == "begin"
			continue
		}
		if d.array > 0 {
			continue // an array's elements are data
		}

		if d.cond {
			if w == "]]" {
				d.cond = false
				closes = true
				cmdpos = false
			}

			continue
		}

		// A case pattern like `})` is data, even at command position.
		if i + 1 < len(toks) && toks[i + 1].op == ")" && d.paren == 0 {
			cmdpos = false
			closes = false
			continue
		}

		switch w {
		case "{":
			d.kw += 1
			cmdpos = true
			closes ||= after_header || (i == 2 && toks[0].word.text == "function")
			continue
		case "}":
			if !bash || closes {
				if d.kw > 0 {
					d.kw -= 1
				}

				cmdpos = true
				continue
			}
		case "[[":
			if bash && closes {
				d.cond = true
				closes = false
				continue
			}
		}
		if cmdpos {
			switch w {
			case "if", "case", "for", "while", "until", "select", "repeat":
				d.kw += 1
			case "fi", "esac", "done":
				if d.kw > 0 {
					d.kw -= 1
				}
			case "foreach":
				if shell == .ZSH {
					d.foreach += 1
				}
			case "end":
				if d.foreach > 0 {
					d.foreach -= 1
				}
			}
		}
		switch w {
		case "then", "do", "else", "elif", "if", "while", "until", "!":
			cmdpos = true
		case "function":
			cmdpos = true
			closes = false
		case "fi", "esac", "done":
			cmdpos = false // `closes` stays: `fi }` closes a block, `echo fi }` doesn't
		case:
			cmdpos = false
			closes = false
		}
	}
}

// What a scan knows when it reaches the end of a file's content.
RcScan :: struct {
	findings:    [dynamic]RcFinding, // statements classified in isolation
	first_kept:  int, // the first statement after the loader that must stay
	loaded:      bool, // a statement that loads wayu was seen (or `after_loader`)
	loader_line: int, // first line of that statement, 0 when it is in an earlier file
	plain:       bool, // that statement is a plain loader (rc_loader_plain)
}

// Classify every top-level statement of an rc file's `content` and return
// the candidates. Only the prefix before first_kept can move. Statements
// before the line that loads wayu (unless
// `after_loader`), inside blocks, joined to the next or previous one (`&&`,
// `||`, `|`, a function header), or after a statement the tokenizer could
// not read are never returned. ctx.known_vars grows with the constants found
// movable (in order). When the statement that loads wayu is not plain, the
// lines after it may run without wayu: none is returned.
rc_scan_content :: proc(content: string, ctx: ^RcContext, after_loader: bool) -> (scan: RcScan) {
	context.allocator = context.temp_allocator
	scan.findings = make([dynamic]RcFinding, context.temp_allocator)
	scan.loaded = after_loader
	scan.plain = after_loader
	fish := ctx.shell == .FISH
	stmts := shell_parse_statements(content, .FISH if fish else .POSIX)
	lines := strings.split(content, "\n", context.temp_allocator)
	depth: RcDepth
	open := false // the previous statement left a command open
	for st in stmts {
		if len(st.error) > 0 {
			if scan.loaded && scan.first_kept == 0 {
				scan.first_kept = st.first_line
			}

			break
		}

		before := depth
		rc_depth_delta(st.tokens[:], ctx.shell, &depth)
		continued := open
		open = rc_leaves_open(st.tokens[:], ctx.shell)
		raw := strings.join(
			lines[st.first_line - 1:min(st.last_line, len(lines))],
			"\n",
			context.temp_allocator,
		)
		if !scan.loaded {
			if rc_loads_wayu(raw) {
				scan.loaded = true
				scan.loader_line = st.first_line
				scan.plain =
					before == {} &&
					depth == {} &&
					!continued &&
					!open &&
					rc_loader_plain(st.tokens[:], raw, ctx)
				if !scan.plain {
					return
				}
			}

			continue
		}
		c: RcClass
		if before == {} && depth == {} && !continued && !open {
			c = rc_classify_statement(st.tokens[:], raw, ctx^)
		}

		if ctx.eval_only && (c.kind == .GENERATOR || c.kind == .FPATH || c.kind == .COMPINIT) {
			c = rc_keep("export --eval does not load completions or generators")
		}

		if c.kind == .KEEP {
			if scan.first_kept == 0 {
				scan.first_kept = st.first_line
			}

			continue
		}

		if c.kind == .ENV {
			kv := make([dynamic]string, context.temp_allocator)
			append(&kv, ..ctx.known_vars)
			append(&kv, c.name)
			ctx.known_vars = kv[:]
		}
		append(&scan.findings, RcFinding{st.first_line, st.last_line, c})
	}
	return
}

// ============================================================================
// Plan: which files, which lines, what goes into the store
// ============================================================================

// Startup files of `shell` in LOAD order (fish: conf.d before config.fish),
// existing or not, temp-allocated. `interactive` marks the file generator
// lines may move from.
OptimizeRcFile :: struct {
	path:        string,
	interactive: bool,
}

optimize_rc_files :: proc(shell: ShellType) -> []OptimizeRcFile {
	files := shell_startup_files(shell, context.temp_allocator)
	out := make([dynamic]OptimizeRcFile, context.temp_allocator)
	switch shell {
	case .FISH:
		// conf.d/*.fish run before config.fish.
		for f in files[1:] {append(&out, OptimizeRcFile{f, true})}
		if len(files) > 0 {
			append(&out, OptimizeRcFile{files[0], true})
		}
	case .ZSH:
		for f in files {append(&out, OptimizeRcFile{f, strings.has_suffix(f, "/.zshrc")})}
	case .BASH:
		for f in files {append(&out, OptimizeRcFile{f, strings.has_suffix(f, "/.bashrc")})}
	case .UNKNOWN:
	}
	return out[:]
}

// Has every shell that reads `file` loaded wayu before it, when
// `loader_file` loads it? Only then does a line moved out of `file` still
// run in the same shells. (zsh with the loader in .zshenv: an interactive or
// login file's line then also applies to the other shells, as everything
// wayu manages does there.)
optimize_file_covered :: proc(shell: ShellType, loader_file, file: string) -> bool {
	if file == loader_file {
		return true
	}

	switch shell {
	case .FISH:
		return true // every fish reads every file
	case .ZSH:
		return(
			strings.has_suffix(loader_file, "/.zshenv") ||
			(strings.has_suffix(loader_file, "/.zprofile") &&
					strings.has_suffix(file, "/.zlogin")) \
		)
	case .BASH, .UNKNOWN:
	}

	return false
}

OptimizeFile :: struct {
	path:     string,
	content:  string,
	findings: []RcFinding,
}

// A file whose lines stay because not every shell that reads it loaded wayu.
OptimizeUncovered :: struct {
	path:  string,
	count: int, // lines that could move otherwise
}

OptimizePlan :: struct {
	shell:        ShellType,
	loaded:       bool, // some startup file loads wayu
	loader_file:  string, // the first one that does
	loader_line:  int,
	loader_plain: bool, // it does so unconditionally; otherwise nothing moves
	kept_file:    string,
	kept_line:    int,
	files:        [dynamic]OptimizeFile, // only files with findings, load order
	uncovered:    [dynamic]OptimizeUncovered,
}

optimize_plan_count :: proc(plan: ^OptimizePlan) -> (n: int) {
	for f in plan.files {
		for fd in f.findings {
			if fd.class.kind != .KEEP {
				n += 1
			}
		}
	}
	return
}

// Scan the startup files of `shell`. `store` provides the constants a moved
// value may reference. Everything is temp-allocated.
optimize_build_plan :: proc(shell: ShellType, store: ^EntryStore) -> OptimizePlan {
	plan := OptimizePlan {
		shell = shell,
	}
	plan.files = make([dynamic]OptimizeFile, context.temp_allocator)
	plan.uncovered = make([dynamic]OptimizeUncovered, context.temp_allocator)
	known := make([dynamic]string, context.temp_allocator)
	// Each name has one slot in entries.json. Replacing it in place
	// would change all earlier references to its previous value.
	assigned := make(map[string]bool, context.temp_allocator)
	for e in store.env {
		append(&known, e.name)
		if !e.secret do assigned[e.name] = true
	}

	// The generated shell runs generators after constants and paths, and
	// before aliases. Crossing a generator can change either side's values.
	// Include previously moved generators so a second pass is safe too.
	has_generator := false
	for g in store.generators {
		if g.shell == shell_config_name(shell) do has_generator = true
	}

	has_alias := len(store.aliases) > 0
	ctx := RcContext {
		shell      = shell,
		known_vars = known[:],
	}
	for f in optimize_rc_files(shell) {
		if !os.is_file(f.path) {
			continue
		}
		data, err := read_entire_file_capped(f.path, context.temp_allocator)
		if err != nil {
			// An unreadable file could set up anything in later files.
			break
		}

		ctx.interactive = f.interactive
		known_before := ctx.known_vars
		scan := rc_scan_content(string(data), &ctx, plan.loaded)
		if scan.loader_line > 0 {
			plan.loaded = true
			plan.loader_file = f.path
			plan.loader_line = scan.loader_line
			plan.loader_plain = scan.plain
			if !scan.plain {
				break
			}
		}

		// Moved lines run at the loader. Even a harmless-looking skipped
		// command can affect later statements (for example a guarded PATH
		// change before an init generator). Never cross it, even across files.
		findings := scan.findings[:]
		if !optimize_file_covered(shell, plan.loader_file, f.path) {
			// Its constants stay too: later files can't rely on them.
			ctx.known_vars = known_before
			if len(findings) > 0 {
				append(&plan.uncovered, OptimizeUncovered{f.path, len(findings)})
				break
			}

			if scan.first_kept > 0 {
				plan.kept_file, plan.kept_line = f.path, scan.first_kept
				break
			}

			continue
		}

		if scan.first_kept > 0 {
			plan.kept_file, plan.kept_line = f.path, scan.first_kept
			for fd, i in findings {
				if fd.first_line >= scan.first_kept {
					findings = findings[:i]
					break
				}
			}
		}

		// A constant wayu already keeps encrypted stays a secret (and is
		// masked in the diff and the plan).
		for &fd, index in findings {
			kind := fd.class.kind
			early := kind == .ENV || kind == .PATH || kind == .FPATH || kind == .COMPINIT
			if (kind == .ENV && assigned[fd.class.name]) ||
			   (has_generator && early && !ctx.eval_only) ||
			   (has_alias && kind == .GENERATOR) {
				plan.kept_file, plan.kept_line = f.path, fd.first_line
				findings = findings[:index]
				break
			}

			if kind == .GENERATOR do has_generator = true
			if kind == .ALIAS do has_alias = true
			if kind == .ENV {
				assigned[fd.class.name] = true
				if i := entries_find(store, .ENV, fd.class.name); i >= 0 && store.env[i].secret {
					fd.class.secret = true
					fd.class.run_only = store.env[i].run_only
				}
			}
		}
		if len(findings) > 0 {
			append(&plan.files, OptimizeFile{f.path, string(data), findings})
		}

		if plan.kept_line > 0 {
			break
		}
	}

	return plan
}

// The file's content without the lines of its movable findings.
optimize_new_content :: proc(f: OptimizeFile, allocator := context.temp_allocator) -> string {
	lines := strings.split(f.content, "\n", context.temp_allocator)
	drop := make([]bool, len(lines), context.temp_allocator)
	for fd in f.findings {
		if fd.class.kind == .KEEP {
			continue
		}
		for l in fd.first_line ..= fd.last_line {
			if l - 1 < len(drop) {
				drop[l - 1] = true
			}
		}
	}
	b := strings.builder_make(allocator)
	first := true
	for l, i in lines {
		if drop[i] {
			continue
		}
		if !first {
			strings.write_byte(&b, '\n')
		}
		strings.write_string(&b, l)
		first = false
	}
	return strings.to_string(b)
}

// `~/x` for paths under $HOME (messages).
optimize_tilde :: proc(path: string) -> string {
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) > 0 &&
	   strings.has_prefix(path, home) &&
	   len(path) > len(home) &&
	   path[len(home)] == '/' {
		return fmt.tprintf("~%s", path[len(home):])
	}
	return path
}

// The backup group name `wayu backup restore` takes for an rc file.
optimize_backup_name :: proc(path: string) -> string {
	return backup_key(path, context.temp_allocator)
}

// Report ranges and kinds without quoting any rc text. Context, aliases,
// generator arguments and ordinary-looking exports can all contain secrets.
optimize_file_diff :: proc(f: OptimizeFile) -> string {
	b := strings.builder_make(context.temp_allocator)
	shown := optimize_tilde(f.path)
	fmt.sbprintfln(&b, "%s--- %s%s", get_bold(), shown, RESET)
	fmt.sbprintfln(&b, "%s+++ %s (optimized)%s", get_bold(), shown, RESET)
	dropped := 0
	for fd in f.findings {
		if fd.class.kind == .KEEP {
			continue
		}

		n := fd.last_line - fd.first_line + 1
		fmt.sbprintfln(
			&b,
			"%s@@ -%d,%d +%d,0 @@%s",
			get_help_accent(),
			fd.first_line,
			n,
			fd.first_line - 1 - dropped,
			RESET,
		)
		for _ in 0 ..< n {
			if fd.class.secret {
				fmt.sbprintfln(
					&b,
					"%s-%s  (line of secret %s, value hidden)%s",
					get_error(),
					SECRET_MASK,
					fd.class.name,
					RESET,
				)
			} else {
				fmt.sbprintfln(&b, "%s-%s  (%v)%s", get_error(), SECRET_MASK, fd.class.kind, RESET)
			}
		}

		dropped += n
	}

	return strings.to_string(b)
}

// Shared by the preview, --check, auto_optimize and both doctor formats.
optimize_describe :: proc(c: RcClass, shell: ShellType) -> string {
	switch c.kind {
	case .GENERATOR:
		return fmt.tprintf(
			"generator  %s (arguments hidden, cached for %s)",
			c.cmd,
			shell_config_name(shell),
		)
	case .FPATH:
		return "fpath      directories hidden"
	case .COMPINIT:
		return "compinit   removed (wayu already runs compinit)"
	case .PATH:
		return "path       directories hidden"
	case .ALIAS:
		return fmt.tprintf("alias      %s (value hidden)", c.name)
	case .ENV:
		if c.secret {
			return fmt.tprintf(
				"const      %s (%s)",
				c.name,
				"run-only secret" if c.run_only else "secret: stored encrypted",
			)
		}

		return fmt.tprintf("const      %s (value hidden)", c.name)
	case .KEEP:
		return "kept"
	}

	return ""
}

// Normalized form of a stored dir for comparisons (`~/x` == `$HOME/x`).
@(private = "file")
optimize_norm_dir :: proc(d: string) -> string {
	return expand_leading_tilde_to_home_var(d, context.temp_allocator)
}

@(private = "file")
optimize_index :: proc(list: []string, v: string) -> int {
	for x, i in list {
		if optimize_norm_dir(x) == optimize_norm_dir(v) {
			return i
		}
	}
	return -1
}

// Final order of a dir list (PATH entries or fpath) after the rc lines ran:
// each prepend puts its dirs in front (later lines further front, a line's
// own dirs left to right), then the dirs already listed. Returns the new
// list (temp) and whether it differs from `existing`.
optimize_merge_dirs :: proc(
	existing: []string,
	findings: []RcClass,
) -> (
	out: []string,
	changed: bool,
) {
	front := make([dynamic]string, context.temp_allocator)
	for c in findings {
		if len(c.prepend) > 0 {
			nf := make([dynamic]string, context.temp_allocator)
			append(&nf, ..c.prepend)
			for x in front {
				if optimize_index(c.prepend, x) < 0 {
					append(&nf, x)
				}
			}
			front = nf
		}
	}
	res := make([dynamic]string, context.temp_allocator)
	for d in front {
		if optimize_index(res[:], d) < 0 {
			append(&res, d)
		}
	}
	for d in existing {
		if optimize_index(res[:], d) < 0 {
			append(&res, d)
		}
	}
	if len(res) != len(existing) {
		return res[:], true
	}
	for d, i in res {
		if optimize_norm_dir(d) != optimize_norm_dir(existing[i]) {
			return res[:], true
		}
	}
	return res[:], false
}

// Apply the plan's findings to `store` (heap strings, owned by the store).
// Returns whether anything changed. Secret constants become markers (the
// caller stores their values with secrets_set).
optimize_merge_store :: proc(store: ^EntryStore, plan: ^OptimizePlan) -> (changed: bool) {
	paths := make([dynamic]RcClass, context.temp_allocator)
	fpaths := make([dynamic]RcClass, context.temp_allocator)
	tools := read_wayu_toml_tools()
	defer {
		for &t in tools {destroy_tool_entry(&t)}
		delete(tools)
	}
	shell_name := shell_config_name(plan.shell)
	for f in plan.files {
		for fd in f.findings {
			c := fd.class
			#partial switch c.kind {
			case .PATH:
				append(&paths, c)
			case .FPATH:
				append(&fpaths, c)
			case .GENERATOR:
				dup := false
				for t in tools {
					if tool_kind_is_evalcache(t.kind) && t.name == c.cmd && t.args == c.args {
						dup = true
					}
				}
				for g in store.generators {
					if g.shell == shell_name && g.cmd == c.cmd && g.args == c.args {
						dup = true
					}
				}
				if !dup {
					append(
						&store.generators,
						StoreGenerator {
							strings.clone(shell_name),
							strings.clone(c.cmd),
							strings.clone(c.args),
						},
					)
					changed = true
				}
			case .ALIAS:
				if i := entries_find(store, .ALIAS, c.name); i >= 0 {
					if store.aliases[i].value != c.value {
						delete(store.aliases[i].value)
						store.aliases[i].value = strings.clone(c.value)
						changed = true
					}
				} else {
					append(
						&store.aliases,
						StoreAlias{name = strings.clone(c.name), value = strings.clone(c.value)},
					)
					changed = true
				}
			case .ENV:
				i := entries_find(store, .ENV, c.name)
				// A constant that is already a secret stays one.
				secret := c.secret || (i >= 0 && store.env[i].secret)
				if i >= 0 {
					e := &store.env[i]
					if secret {
						if !e.secret || len(e.value) > 0 || e.run_only != c.run_only {
							changed = true
						}
						delete(e.value)
						e.value = ""
						e.secret = true
						e.run_only = c.run_only
					} else if e.value != c.value {
						delete(e.value)
						e.value = strings.clone(c.value)
						changed = true
					}
				} else {
					append(
						&store.env,
						StoreEnv {
							name = strings.clone(c.name),
							value = "" if secret else strings.clone(c.value),
							secret = secret,
							run_only = c.run_only,
						},
					)
					changed = true
				}
			}
		}
	}
	if len(paths) > 0 {
		existing := make([dynamic]string, context.temp_allocator)
		for p in store.paths {append(&existing, p.dir)}
		merged, ch := optimize_merge_dirs(existing[:], paths[:])
		if ch {
			taken := make(map[string]bool, allocator = context.temp_allocator)
			for p in store.paths {taken[p.key] = true}
			np := make([dynamic]StorePath, 0, len(merged))
			for d in merged {
				if i := optimize_index(existing[:], d); i >= 0 {
					append(&np, store.paths[i])
					store.paths[i] = {}
					continue
				}
				expanded := d
				if home := os.get_env("HOME", context.temp_allocator); len(home) > 0 {
					expanded, _ = strings.replace_all(d, "$HOME", home, context.temp_allocator)
				}
				key := derive_path_key(expanded, taken)
				taken[key] = true
				append(&np, StorePath{key, strings.clone(d)})
			}
			for p in store.paths {delete(p.key); delete(p.dir)} 	// the moved ones are zeroed
			delete(store.paths)
			store.paths = np
			changed = true
		}
	}
	if len(fpaths) > 0 {
		merged, ch := optimize_merge_dirs(store.fpath[:], fpaths[:])
		if ch {
			nf := make([dynamic]string, 0, len(merged))
			for d in merged {append(&nf, strings.clone(d))}
			for f in store.fpath {delete(f)}
			delete(store.fpath)
			store.fpath = nf
			changed = true
		}
	}
	return
}

// ============================================================================
// Apply
// ============================================================================

// <data>/rc_check.stamp: mtime = last time the prompt hook's rc check ran.
optimize_stamp_path :: proc() -> string {
	return fmt.tprintf("%s/rc_check.stamp", wayu.data)
}

@(private = "file")
optimize_touch_stamp :: proc() {
	if !os.is_dir(wayu.data) {
		return
	}
	// Atomic, new file 0600 (was a truncating write).
	_ = write_file_atomic(optimize_stamp_path(), nil)
}

// Move the plan's lines into wayu: secrets first (a secret that can't be
// stored keeps its line), then entries.json, then each rc file (backup,
// atomic write). Under the config lock; the caller regenerates core.
// Returns the number of statements moved. `quiet`: no warnings on stdout.
optimize_apply :: proc(
	plan: ^OptimizePlan,
	quiet := false,
) -> (
	moved: int,
	ok: bool,
	err: string,
) {
	if !config_lock_acquire() {
		return 0, false, "could not lock the wayu config"
	}
	defer config_lock_release()

	store, serr, sok := entries_read()
	if !sok {
		return 0, false, serr
	}
	defer entries_store_destroy(&store)

	// A competing writer can change which lines may be moved, even when
	// the rc file itself has not changed. Check the selected prefix again
	// under the lock. --notify may have selected only the first few files.
	fresh := optimize_build_plan(plan.shell, &store)
	if fresh.loader_file != plan.loader_file ||
	   fresh.loader_line != plan.loader_line ||
	   len(fresh.files) < len(plan.files) {
		return 0, false, "Startup files or entries changed. Run 'wayu optimize' again."
	}

	for f, i in plan.files {
		now := fresh.files[i]
		if now.path != f.path || now.content != f.content || len(now.findings) != len(f.findings) {
			return 0, false, fmt.tprintf(
				"%s or its entries changed while optimizing. Run 'wayu optimize' again.",
				optimize_tilde(f.path),
			)
		}
	}

	resize(&fresh.files, len(plan.files))
	plan^ = fresh

	// Secrets this run created (not secret before, not in secrets.json): the
	// ones to remove again when entries.json cannot be saved.
	added_secrets := make([dynamic]string, context.temp_allocator)
	// Consult both markers under the lock. A copied or interrupted store
	// may have a run-only record in just one file. Never broaden its scope.
	secrets: Secrets_Store
	defer secrets_store_destroy(&secrets)

	checked_secrets := false
	stopped := false
	for &f in plan.files {
		for &fd in f.findings {
			c := &fd.class
			if stopped {
				c.kind = .KEEP
				continue
			}

			if c.kind != .ENV {
				continue
			}
			if !checked_secrets {
				load_err: string
				secrets, _, load_err = secrets_store_load()
				if len(load_err) > 0 {
					return 0, false, load_err
				}

				checked_secrets = true
			}

			was_secret := false
			if i := entries_find(&store, .ENV, c.name); i >= 0 && store.env[i].secret {
				c.secret = true
				c.run_only ||= store.env[i].run_only
				was_secret = true
			}

			if i := secrets_store_find(&secrets, c.name); i >= 0 {
				c.secret = true
				c.run_only ||= secrets.entries[i].run_only
			}

			if !c.secret {
				continue
			}

			existed, ok2, e := secrets_set(c.name, c.value, run_only = c.run_only)
			if ok2 && !existed && !was_secret {
				append(&added_secrets, c.name)
			}

			if !ok2 {
				if !quiet {
					print_warning(
						"%s stays in %s: cannot store it encrypted (%s)",
						c.name,
						optimize_tilde(f.path),
						e,
					)
				}
				c.kind = .KEEP
				c.reason = "secret could not be stored"
				stopped = true
			}
		}
	}

	if optimize_merge_store(&store, plan) {
		if !entries_save(&store) {
			// Undo this run's secrets: nothing references them now.
			for name in added_secrets {
				if _, rok, rerr := secrets_remove(name); !rok {
					return 0, false, fmt.tprintf(
						"could not update %s; %s stays in secrets.json (%s)",
						ENTRIES_FILE,
						name,
						rerr,
					)
				}
			}

			return 0, false, fmt.tprintf("could not update %s", ENTRIES_FILE)
		}
	}

	for f in plan.files {
		n := 0
		for fd in f.findings {
			if fd.class.kind != .KEEP {
				n += 1
			}
		}
		if n == 0 {
			continue
		}
		content := optimize_new_content(f)
		if !create_backup_cli(f.path) {
			return moved, false, fmt.tprintf(
				"could not back up %s; it was not changed",
				optimize_tilde(f.path),
			)
		}
		if werr := write_file_atomic(f.path, transmute([]byte)content); werr != nil {
			return moved, false, fmt.tprintf(
				"could not write %s: %v",
				optimize_tilde(f.path),
				werr,
			)
		}
		moved += n
	}
	return moved, true, ""
}

// Whether the plan moves a secret constant out of an rc file.
optimize_plan_moves_secret :: proc(plan: ^OptimizePlan) -> bool {
	for f in plan.files {
		for fd in f.findings {
			if fd.class.kind == .ENV && fd.class.secret {
				return true
			}
		}
	}
	return false
}

// After moving a secret: the rc file's backup (the undo) still holds it in
// plaintext until it is deleted or rotates out.
OPTIMIZE_SECRET_BACKUP_NOTE :: "the rc file backup still holds the secret value in plaintext (it is the undo); delete it from <data>/backup/ once you no longer need it"

// ============================================================================
// `wayu optimize`
// ============================================================================

handle_optimize_command :: proc(action: Action, args: []string) {
	check, notify := false, false
	for a in args {
		switch a {
		case "--check":
			check = true
		case "--notify":
			notify = true
		case "help", "-h", "--help":
			print_optimize_help()
			return
		case:
			print_error_simple("Unknown argument: %s", a)
			print_optimize_help()
			wayu_exit(EXIT_USAGE)
		}
	}
	if action == .HELP {
		print_optimize_help()
		return
	}

	// Notifications update the stamp and can apply changes automatically.
	if notify && !check && !wayu.dry_run {
		optimize_notify()
		return
	}
	if wayu.shell == .UNKNOWN {
		print_error_simple("Could not determine your shell - pass --shell zsh|bash|fish")
		wayu_exit(EXIT_USAGE)
	}

	store := entries_load()
	defer entries_store_destroy(&store)
	plan := optimize_build_plan(wayu.shell, &store)
	n := optimize_plan_count(&plan)
	notes := optimize_stay_notes(&plan)

	if check {
		for f in plan.files {
			for fd in f.findings {
				fmt.printfln(
					"%s:%d: %s",
					optimize_tilde(f.path),
					fd.first_line,
					optimize_describe(fd.class, plan.shell),
				)
			}
		}
		for note in notes {fmt.println(note)}

		if n > 0 {
			fmt.printfln("%d line%s can be optimized (wayu optimize)", n, "" if n == 1 else "s")
			wayu_exit(EXIT_FAILURE)
		}
		if !plan.loaded {
			fmt.println("wayu is not loaded from any startup file; nothing to check")
		} else if len(notes) == 0 {
			fmt.println("Nothing to optimize")
		}
		return
	}

	if !plan.loaded {
		print_info(
			"wayu is not loaded from any %s startup file; only lines after that line are optimized (see 'wayu init')",
			get_shell_name(wayu.shell),
		)
		return
	}
	if n == 0 {
		if len(notes) > 0 {
			print_info("Nothing to optimize")
			for note in notes {print_info("%s", note)}

			return
		}


		print_success(
			"Nothing to optimize: no startup-file line after wayu loads can move into wayu",
		)
		return
	}

	optimize_print_plan(&plan)
	for note in notes {print_info("%s", note)}

	if wayu.dry_run {
		print_info("Dry run: nothing was changed. Apply with 'wayu optimize --yes'")
		return
	}
	if !wayu.yes_flag {
		print_error(
			"wayu optimize rewrites your shell startup files (each is backed up first). Pass --yes to apply, or --dry-run to preview.",
		)
		wayu_exit(EXIT_USAGE)
	}

	moved, ok, err := optimize_apply(&plan)
	if !ok {
		print_error_simple("%s", err)
		if moved > 0 {
			_ = regenerate_init_core_silently()
		}
		wayu_exit(EXIT_IOERR)
	}
	if !regenerate_init_core_silently() {
		print_error_simple("%s", PUBLISH_SAVED_ERROR); wayu_exit(EXIT_IOERR)
	}

	optimize_touch_stamp()
	print_success(
		"Moved %d line%s into wayu; open a new shell to use them",
		moved,
		"" if moved == 1 else "s",
	)
	undo := make([dynamic]Help_Example, context.temp_allocator)
	for f in plan.files {
		append(
			&undo,
			Help_Example {
				fmt.tprintf("Restore %s", optimize_tilde(f.path)),
				fmt.tprintf("wayu backup restore %s --yes", optimize_backup_name(f.path)),
			},
		)
	}

	append(&undo, Help_Example{"Restore the entries", "wayu backup restore entries --yes"})
	help_examples("Undo", undo[:])
	if optimize_plan_moves_secret(&plan) {
		print_warning("Note: %s", OPTIMIZE_SECRET_BACKUP_NOTE)
	}
}

// Why lines after the one that loads wayu stay, one message per case.
optimize_stay_notes :: proc(plan: ^OptimizePlan) -> []string {
	notes := make([dynamic]string, context.temp_allocator)
	if plan.loaded && !plan.loader_plain {
		append(
			&notes,
			fmt.tprintf(
				"%s:%d loads wayu, but not as a plain 'source' line: the lines after it are not moved",
				optimize_tilde(plan.loader_file),
				plan.loader_line,
			),
		)
	}

	if plan.kept_line > 0 {
		append(
			&notes,
			fmt.tprintf(
				"%s:%d stays in place. Later lines stay too to preserve startup order.",
				optimize_tilde(plan.kept_file),
				plan.kept_line,
			),
		)
	}

	for u in plan.uncovered {
		path := optimize_tilde(u.path)
		append(
			&notes,
			fmt.tprintf(
				"%s: %d line%s: wayu is loaded from %s, which not every shell that reads %s reads",
				path,
				u.count,
				" stays" if u.count == 1 else "s stay",
				optimize_tilde(plan.loader_file),
				path,
			),
		)
	}

	return notes[:]
}

// The diff of each startup file, then the moves as a table: the line, what
// kind of entry it becomes, and the entry.
optimize_print_plan :: proc(plan: ^OptimizePlan) {
	for f in plan.files {
		fmt.print(optimize_file_diff(f))
		fmt.println()
	}

	t := new_table([]string{"📦 Startup line", "Kind", "Moves into wayu as"})
	defer table_destroy(&t)

	rows := make([dynamic][]string, context.temp_allocator)
	for f in plan.files {
		for fd in f.findings {
			if fd.class.kind == .KEEP {
				continue
			}

			// optimize_describe: the kind padded with spaces, then the entry.
			desc := optimize_describe(fd.class, plan.shell)
			kind, detail := desc, ""
			if i := strings.index_byte(desc, ' '); i >= 0 {
				kind, detail = desc[:i], strings.trim_left_space(desc[i:])
			}

			row := make([]string, 3, context.temp_allocator)
			row[0] = fmt.tprintf("%s:%d", optimize_tilde(f.path), fd.first_line)
			row[1], row[2] = kind, detail
			append(&rows, row)
		}
	}

	table_add_wrapped_rows(&t, rows[:], get_cli_terminal_width())
	out := table_render(t, get_cli_terminal_width())
	defer delete(out)

	fmt.print(out)
	print_list_footer(count_noun(len(rows), "line", "lines"))
	fmt.println()
}

print_optimize_help :: proc() {
	spec := find_command_spec_by_name("optimize")
	help_usage("wayu optimize [--dry-run | --yes | --check]")
	help_description("Move installer lines from your shell startup files into wayu.")
	help_options_panel(
		spec,
		{
			{"--dry-run", "-n", "Show the diff without writing (same as no option)"},
			{"--yes", "-y", "Apply: back up and rewrite the startup files"},
		},
	)
	help_examples(
		"Examples",
		{
			{"Show the diff and what moves into wayu", "wayu optimize"},
			{"Same, explicitly without writing", "wayu optimize --dry-run"},
			{"Apply: back up and rewrite the startup files", "wayu optimize --yes"},
			{"Exit 1 when lines can be optimized (no writes)", "wayu optimize --check"},
		},
	)
	help_panel(
		"What moves",
		{
			{`source <(tool completion zsh), eval "$(tool init zsh)"`, "", "cached generator"},
			{"fpath=(dir $fpath)", "", "completion fpath"},
			{"compinit / autoload -Uz compinit", "", "removed (wayu runs it)"},
			{"export PATH=dir:$PATH, path=(dir $path)", "", "PATH entries"},
			{"alias name=value, export NAME=value", "", "aliases, constants"},
		},
	)
	help_notes(
		"Notes",
		{
			"Only lines after the one that loads wayu, outside blocks, move. Anything else stays.",
			"Secret-looking constants are stored encrypted.",
		},
	)
	help_examples("Undo", {{"", "wayu backup restore <rc file key, e.g. .zshrc> --yes"}})
}

// ============================================================================
// Prompt-hook notice / [settings] auto_optimize
// ============================================================================

// `[settings] auto_optimize = true` in wayu.toml.
optimize_auto_enabled :: proc() -> bool {
	content, ok := get_cached_toml_content()
	if !ok {
		return false
	}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return false
	}
	defer virtual.arena_destroy(&arena)
	doc, _ := toml_doc_parse_alloc(content, virtual.arena_allocator(&arena))
	v := get_toml_value(&doc, "settings.auto_optimize")
	return v != nil && v.type == .BOOLEAN && v.bool_val
}

// `wayu optimize --notify` (run by the prompt hook when a startup file is
// newer than the stamp): count the optimizable lines in the files that
// changed since the last check and print ONE line to stderr, or apply them
// with auto_optimize. Always refreshes the stamp, so the same change is
// reported once. Never exits non-zero.
optimize_notify :: proc() {
	if wayu.shell == .UNKNOWN {
		return
	}
	stamp := optimize_stamp_path()
	since: time.Time
	has_stamp := false
	if fi, err := os.stat(stamp, context.temp_allocator); err == nil {
		since = fi.modification_time
		has_stamp = true
	}
	changed := make([dynamic]string, context.temp_allocator)
	for f in optimize_rc_files(wayu.shell) {
		fi, err := os.stat(f.path, context.temp_allocator)
		if err != nil {
			continue
		}
		if !has_stamp || time.diff(since, fi.modification_time) > 0 {
			append(&changed, f.path)
		}
	}
	defer optimize_touch_stamp()
	if len(changed) == 0 {
		return
	}

	store, _, ok := entries_read()
	if !ok {
		return
	}
	defer entries_store_destroy(&store)
	plan := optimize_build_plan(wayu.shell, &store)
	n := 0
	names := make([dynamic]string, context.temp_allocator)
	for f in plan.files {
		if !slice.contains(changed[:], f.path) {
			continue
		}
		k := 0
		for fd in f.findings {
			if fd.class.kind != .KEEP {
				k += 1
			}
		}
		if k > 0 {
			n += k
			append(&names, optimize_tilde(f.path))
		}
	}
	if n == 0 {
		return
	}
	files := strings.join(names[:], ", ", context.temp_allocator)

	if !optimize_auto_enabled() {
		fmt.eprintfln(
			"wayu: %s changed: %d line%s can be optimized (wayu optimize)",
			files,
			n,
			"" if n == 1 else "s",
		)
		return
	}
	// Rewriting only changed files must not move a line past one
	// in an unchanged file, even if both would normally move.
	for f, i in plan.files {
		if !slice.contains(changed[:], f.path) {
			resize(&plan.files, i)
			break
		}
	}

	if len(plan.files) == 0 {
		return
	}

	moved, aok, err := optimize_apply(&plan, quiet = true)
	if moved > 0 {
		if !regenerate_init_core_silently() {
			fmt.eprintln(PUBLISH_SAVED_ERROR); return
		}
	}
	if !aok {
		fmt.eprintfln("wayu: auto_optimize: %s", err)
		return
	}
	for f in plan.files {
		for fd in f.findings {
			if fd.class.kind == .KEEP {
				continue
			}
			fmt.eprintfln(
				"wayu: moved %s:%d into wayu: %s",
				optimize_tilde(f.path),
				fd.first_line,
				optimize_describe(fd.class, plan.shell),
			)
		}
	}
	undo := make([dynamic]string, context.temp_allocator)
	for f in plan.files {append(&undo, optimize_backup_name(f.path))}
	fmt.eprintfln(
		"wayu: auto_optimize moved %d line%s (undo: wayu backup restore %s --yes)",
		moved,
		"" if moved == 1 else "s",
		strings.join(undo[:], " / ", context.temp_allocator),
	)
	if optimize_plan_moves_secret(&plan) {
		fmt.eprintfln("wayu: note: %s", OPTIMIZE_SECRET_BACKUP_NOTE)
	}
}

// ============================================================================
// Generated shell code (init_generator.odin calls these)
// ============================================================================

// zsh: the managed completion dirs (entries.json `fpath`) in front of fpath,
// right before compinit, in list order; a dir already on fpath is not added
// again (re-sourcing init.zsh).
emit_managed_fpath :: proc(b: ^strings.Builder) {
	store, _, ok := entries_read()
	if !ok {
		return
	}
	defer entries_store_destroy(&store)
	if len(store.fpath) == 0 {
		return
	}
	words := make([dynamic]string, context.temp_allocator)
	for d in store.fpath {
		append(
			&words,
			path_value_shell_word(expand_leading_tilde_to_home_var(d, context.temp_allocator)),
		)
	}
	fmt.sbprintfln(
		b,
		`() {{ emulate -L zsh; local d; for d in "${{(@Oa)argv}}"; do (( ${{fpath[(Ie)$d]}} )) || fpath=( "$d" "${{fpath[@]}}" ); done }} %s`,
		strings.join(words[:], " ", context.temp_allocator),
	)
}

// The cached generators of `shell` (entries.json `generators`), run through
// the evalcache; zsh/bash in interactive shells only (they came from the
// interactive rc file).
emit_generators :: proc(b: ^strings.Builder, shell: ShellType) {
	store, _, ok := entries_read()
	if !ok {
		return
	}
	defer entries_store_destroy(&store)
	name := shell_config_name(shell)
	calls := make([dynamic]string, context.temp_allocator)
	for g in store.generators {
		if g.shell != name {
			continue
		}
		words: string
		reason: string
		valid: bool
		if shell == .FISH {
			words, reason, valid = tool_args_to_fish(g.args)
		} else {
			words, reason, valid = tool_args_to_shell(g.args, context.temp_allocator)
		}
		if !valid {
			append(&calls, fmt.tprintf("# wayu: generator %s: args %s - skipping", g.cmd, reason))
			continue
		}
		append(&calls, fmt.tprintf("_wayu_evalcache %s %s", g.cmd, words))
	}
	if len(calls) == 0 {
		return
	}
	fmt.sbprintln(b, "# === Cached generators (wayu optimize) ===")
	switch shell {
	case .ZSH:
		fmt.sbprintln(b, "if [[ -o interactive ]]; then")
		for c in calls {fmt.sbprintfln(b, "  %s", c)}
		fmt.sbprintln(b, "fi")
	case .BASH:
		fmt.sbprintln(b, "case $- in")
		fmt.sbprintln(b, "  *i*)")
		for c in calls {fmt.sbprintfln(b, "    %s", c)}
		fmt.sbprintln(b, "    ;;")
		fmt.sbprintln(b, "esac")
	case .FISH, .UNKNOWN:
		for c in calls {fmt.sbprintln(b, c)}
	}
	fmt.sbprintln(b)
}

// fish core needs the evalcache helper for generators even without [tools].
fish_has_generators :: proc() -> bool {
	store, _, ok := entries_read()
	if !ok {
		return false
	}
	defer entries_store_destroy(&store)
	for g in store.generators {
		if g.shell == "fish" {
			return true
		}
	}
	return false
}

// Prompt hook: when a startup file is newer than the stamp (`-nt`, a
// builtin test: no fork in the steady state), run `wayu optimize --notify`
// once; it prints the notice (or applies auto_optimize) and refreshes the
// stamp. If the stamp can't be refreshed the check stops for this shell.
emit_rc_watch :: proc(b: ^strings.Builder, shell: ShellType) {
	files := optimize_rc_files(shell)
	if len(files) == 0 {
		return
	}
	stamp := optimize_stamp_path()
	fmt.sbprintln(b, "# === Startup-file watch (wayu optimize notice) ===")
	switch shell {
	case .ZSH, .BASH:
		zsh := shell == .ZSH
		qs := make([dynamic]string, context.temp_allocator)
		for f in files {append(&qs, shell_double_quote_literal(f.path, context.temp_allocator))}
		fmt.sbprintfln(
			b,
			"_WAYU_RC_STAMP=%s",
			shell_double_quote_literal(stamp, context.temp_allocator),
		)
		fmt.sbprintln(b, "_wayu_rc_check() {")
		fmt.sbprintln(b, "  local s=$? f")
		fmt.sbprintln(b, `  [ "${_WAYU_RC_CHECK-1}" = 1 ] || return $s`)
		fmt.sbprintfln(b, "  for f in %s; do", strings.join(qs[:], " ", context.temp_allocator))
		// A missing stamp counts as older: zsh's test -nt is false then.
		fmt.sbprintln(
			b,
			`    if [ -e "$f" ] && { [ ! -e "$_WAYU_RC_STAMP" ] || [ "$f" -nt "$_WAYU_RC_STAMP" ]; }; then`,
		)
		fmt.sbprintfln(
			b,
			`      _wayu_refresh_bin
      command "${{_WAYU_BIN:-wayu}}" optimize --notify --shell %s </dev/null >/dev/null`,
			shell_config_name(shell),
		)
		fmt.sbprintln(
			b,
			`      { [ ! -e "$_WAYU_RC_STAMP" ] || [ "$f" -nt "$_WAYU_RC_STAMP" ]; } && _WAYU_RC_CHECK=0`,
		)
		fmt.sbprintln(b, "      break")
		fmt.sbprintln(b, "    fi")
		fmt.sbprintln(b, "  done")
		fmt.sbprintln(b, "  return $s")
		fmt.sbprintln(b, "}")
		if zsh {
			fmt.sbprintln(b, "autoload -Uz add-zsh-hook")
			fmt.sbprintln(b, "add-zsh-hook precmd _wayu_rc_check")
		} else {
			fmt.sbprintln(b, `case ";${PROMPT_COMMAND-};" in`)
			fmt.sbprintln(b, `  *";_wayu_rc_check;"*) ;;`)
			fmt.sbprintln(
				b,
				`  *) PROMPT_COMMAND="_wayu_rc_check${PROMPT_COMMAND:+;$PROMPT_COMMAND}" ;;`,
			)
			fmt.sbprintln(b, "esac")
		}
	case .FISH:
		fmt.sbprintfln(
			b,
			"set -g _WAYU_RC_STAMP %s",
			escape_fish_string(stamp, context.temp_allocator),
		)
		fmt.sbprintln(b, "function _wayu_rc_check --on-event fish_prompt")
		fmt.sbprintln(b, `    test "$_WAYU_RC_CHECK" != 0; or return 0`)
		qs := make([dynamic]string, context.temp_allocator)
		for f in files {append(&qs, escape_fish_string(f.path, context.temp_allocator))}
		fmt.sbprintfln(b, "    for f in %s", strings.join(qs[:], " ", context.temp_allocator))
		fmt.sbprintln(
			b,
			`        if test -e $f; and begin; not test -e "$_WAYU_RC_STAMP"; or test $f -nt "$_WAYU_RC_STAMP"; end`,
		)
		fmt.sbprintln(b, `            set -l bin wayu`)
		fmt.sbprintln(
			b,
			`            test -f "$_WAYU_BIN"; and test -x "$_WAYU_BIN"; and set bin $_WAYU_BIN`,
		)
		fmt.sbprintln(
			b,
			`            command $bin optimize --notify --shell fish </dev/null >/dev/null`,
		)
		fmt.sbprintln(
			b,
			`            begin; not test -e "$_WAYU_RC_STAMP"; or test $f -nt "$_WAYU_RC_STAMP"; end; and set -g _WAYU_RC_CHECK 0`,
		)
		fmt.sbprintln(b, "            break")
		fmt.sbprintln(b, "        end")
		fmt.sbprintln(b, "    end")
		fmt.sbprintln(b, "end")
	case .UNKNOWN:
	}
	fmt.sbprintln(b)
}

// ============================================================================
// `wayu completions fpath [list|add DIR|rm DIR]`
// ============================================================================

// Resolve a relative completion directory at add time, never at shell startup.
fpath_add_dir :: proc(dir, cwd: string) -> (stored, reason: string) {
	if completion_has_control(dir) do return "", "contains a control character"
	candidate := dir
	if dir != "~" && !strings.has_prefix(dir, "~/") && !strings.has_prefix(dir, "/") {
		if cwd == "" do return "", "the current directory is unknown"
		joined, err := filepath.join({cwd, dir}, context.temp_allocator)
		if err != nil do return "", "could not resolve the directory"
		candidate = joined
	}

	if completion_has_control(candidate) do return "", "contains a control character"
	if problem := fpath_entry_error(candidate); problem != "" do return "", problem
	return candidate, ""
}

handle_completions_fpath :: proc(args: []string) {
	sub := args[0] if len(args) > 0 else "list"
	rest := args[1:] if len(args) > 0 else nil
	switch sub {
	case "list", "ls":
		store := entries_load()
		defer entries_store_destroy(&store)
		if len(store.fpath) == 0 {
			print_info("No managed completion dirs (wayu completions fpath add DIR)")
			return
		}
		for d in store.fpath {fmt.println(d)}
	case "add", "rm", "remove":
		if len(rest) != 1 {
			print_error_simple("Usage: wayu completions fpath %s DIR", sub)
			wayu_exit(EXIT_USAGE)
		}
		dir := rest[0]
		if len(strings.trim_space(dir)) == 0 {
			print_error_simple("Invalid directory: %q (empty)", dir)
			wayu_exit(EXIT_DATAERR)
		}

		cwd, _ := os.getwd(context.temp_allocator)
		resolved, problem := fpath_add_dir(dir, cwd)
		if sub == "add" {
			if problem != "" {
				print_error_simple("Invalid directory: %q (%s)", dir, problem)
				wayu_exit(EXIT_DATAERR)
			}

			dir = resolved
		}

		config_lock_acquire_or_exit()
		defer config_lock_release()
		store := entries_load()
		defer entries_store_destroy(&store)
		idx := optimize_index(store.fpath[:], dir)
		// Prefer removing a legacy relative entry exactly as listed.
		if sub != "add" && idx < 0 && problem == "" && resolved != dir {
			dir = resolved
			idx = optimize_index(store.fpath[:], dir)
		}

		if sub == "add" {
			if idx >= 0 {
				print_info("Already on the managed fpath: %s", dir)
				return
			}
			if wayu.dry_run {
				print_info("[dry-run] Would add %s to the managed fpath", dir)
				return
			}
			inject_at(&store.fpath, 0, strings.clone(dir))
		} else {
			if idx < 0 {
				print_error_simple("Not on the managed fpath: %s", dir)
				wayu_exit(EXIT_DATAERR)
			}
			if wayu.dry_run {
				print_info("[dry-run] Would remove %s from the managed fpath", dir)
				return
			}
			delete(store.fpath[idx])
			ordered_remove(&store.fpath, idx)
		}
		if !entries_save(&store) {
			wayu_exit(EXIT_IOERR)
		}
		if !regenerate_init_core_silently() {
			print_error_simple("%s", PUBLISH_SAVED_ERROR); wayu_exit(EXIT_IOERR)
		}

		print_success(
			"%s %s (zsh: new shells put it on fpath before compinit)",
			"Added" if sub == "add" else "Removed",
			dir,
		)
	case:
		print_error_simple("Unknown fpath action: %s (expected list, add, rm)", sub)
		wayu_exit(EXIT_USAGE)
	}
}

// ============================================================================
// Doctor check
// ============================================================================

// Fixed estimate for a second compinit (the maintainer measured 268 ms).
OPTIMIZE_COMPINIT_COST_MS :: 250

check_rc_optimize :: proc(results: ^[dynamic]CheckResult) {
	ensure_arena_initialized()
	alloc := get_doctor_allocator()
	if wayu.shell == .UNKNOWN {
		return
	}
	store, _, ok := entries_read()
	if !ok {
		return
	} // the entries check reports it
	defer entries_store_destroy(&store)
	plan := optimize_build_plan(wayu.shell, &store)
	n := optimize_plan_count(&plan)
	if n == 0 {
		append(
			results,
			CheckResult {
				name = clone_arena("startup files"),
				status = .OK,
				message = clone_arena(
					"No startup-file line after wayu loads needs to move into wayu",
				),
			},
		)
		return
	}
	parts := make([dynamic]string, context.temp_allocator)
	total := 0
	for f in plan.files {
		for fd in f.findings {
			c := fd.class
			cost := ""
			#partial switch c.kind {
			case .KEEP:
				continue
			case .COMPINIT:
				cost = fmt.tprintf(" (~%d ms)", OPTIMIZE_COMPINIT_COST_MS)
				total += OPTIMIZE_COMPINIT_COST_MS
			case .GENERATOR:
				// Not timed: doctor never runs commands read from rc files.
				cost = " (runs a command every start)"
			}
			label := optimize_describe(c, plan.shell)
			append(
				&parts,
				fmt.tprintf(
					"%s:%d %s%s",
					optimize_tilde(f.path),
					fd.first_line,
					strings.trim_space(label),
					cost,
				),
			)
		}
	}
	append(
		results,
		CheckResult {
			name = clone_arena("startup files"),
			status = .WARNING,
			message = fmt.aprintf(
				"%d line%s can move into wayu (%swayu optimize): %s",
				n,
				"" if n == 1 else "s",
				fmt.tprintf("compinit ~%d ms per start; ", total) if total > 0 else "",
				strings.join(parts[:], "; ", context.temp_allocator),
				allocator = alloc,
			),
			fixable = true,
		},
	)
}

// doctor --fix: run optimize (the caller requires --yes or --dry-run).
doctor_fix_rc_optimize :: proc() -> (ok: bool, message: string) {
	store, err, sok := entries_read()
	if !sok {
		return false, err
	}
	defer entries_store_destroy(&store)
	plan := optimize_build_plan(wayu.shell, &store)
	n := optimize_plan_count(&plan)
	if n == 0 {
		return true, "nothing to optimize"
	}
	if wayu.dry_run {
		optimize_print_plan(&plan)
		return true, fmt.tprintf("would move %d line%s into wayu", n, "" if n == 1 else "s")
	}
	moved, aok, aerr := optimize_apply(&plan)
	if moved > 0 {
		if !regenerate_init_core_silently() {
			return false, PUBLISH_SAVED_ERROR
		}
	}
	if !aok {
		return false, aerr
	}
	optimize_touch_stamp()
	return true, fmt.tprintf(
		"moved %d line%s into wayu (undo: wayu backup restore <rc file>)%s",
		moved,
		"" if moved == 1 else "s",
		fmt.tprintf("; %s", OPTIMIZE_SECRET_BACKUP_NOTE) if \
			optimize_plan_moves_secret(&plan) else \
			"",
	)
}
