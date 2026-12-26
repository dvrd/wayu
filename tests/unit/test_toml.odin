// test_toml.odin - Unit tests for TOML configuration module

package test_wayu

import wayu "../../src"
import "core:fmt"
import "core:strings"
import "core:testing"

// ============================================================================
// TOML PARSING TESTS
// ============================================================================

@(test)
test_toml_parse_basic :: proc(t: ^testing.T) {
	content := `
version = "1.0"

[shell]
type = "zsh"
`
	config, ok := wayu.toml_parse(content)
	defer wayu.cleanup_toml_config(&config)

	testing.expect(t, ok, "Basic TOML parsing should succeed")
	testing.expect(t, config.version == "1.0", "Version should be 1.0")
	testing.expect(t, config.shell == "zsh", "Shell should be zsh")
}

@(test)
test_toml_parse_settings :: proc(t: ^testing.T) {
	content := `
[settings]
autosuggestions_accept_keys = ["^Y", "^[[121;5u"]
`
	config, ok := wayu.toml_parse(content)
	defer wayu.cleanup_toml_config(&config)

	testing.expect(t, ok, "Settings parsing should succeed")
	testing.expect_value(t, len(config.settings.autosuggestions_accept_keys), 2)
}

// Keys wayu does not read are reported (warnings) with their line; tables
// of the wrong shape ([[paths]]) are errors.
@(test)
test_toml_schema_issues :: proc(t: ^testing.T) {
	content := `wayu_version = "3.4.0"
[shell]
type = "zsh"
[settings]
auto_backup = true
autosuggestions_accept_keys = ["^Y"]
[tools]
zoxide = { args = "init zsh", bogus = 1 }
[prompt.username]
style_user = "red"
format = "x"
[constants]
X = "1"
Y = "2"
`
	issues := wayu.toml_content_schema_issues(content)
	want := []string {
		"unknown key wayu_version (ignored)",
		"unknown key settings.auto_backup (ignored)",
		"unknown key tools.zoxide.bogus (ignored)",
		"unknown key prompt.username.style_user (ignored)",
		"unknown table [constants] (ignored)",
	}
	want_lines := []int{1, 5, 8, 10, 12}
	testing.expect_value(t, len(issues), len(want))
	if len(issues) != len(want) {
		return
	}
	for is, i in issues {
		testing.expect_value(t, is.msg, want[i])
		testing.expect_value(t, is.line, want_lines[i])
		testing.expect(t, !is.is_error)
	}

	for bad in ([]string {
			"[[paths]]\npath = \"/usr/bin\"\n",
			"paths = \"x\"\n",
			"[[aliases]]\nname = \"ll\"\n",
		}) {
		errs := wayu.toml_content_schema_issues(bad)
		testing.expectf(t, len(errs) > 0 && errs[0].is_error, "%q must be a schema error", bad)
	}

	for bad in ([]string {
			"[settings]\nautosuggest = \"yes\"\n",
			"[autosuggest]\nenabled = 1\n",
			"[autosuggest]\naccept_keybind = \"ctrl+shift+y\"\n",
			"[autosuggest]\naccept_keybind = [\"ctrl+y\"]\n",
			"[settings]\nautosuggest_style = 8\n",
			"[settings]\nautosuggest_style = \"\"\n",
		}) {
		errs := wayu.toml_content_schema_issues(bad)
		testing.expectf(
			t,
			len(errs) == 1 && errs[0].is_error && errs[0].line == 2,
			"%q must be a schema error: %v",
			bad,
			errs,
		)
	}

	for bad in ([]string {
			"[settings]\nhighlight = 1\n",
			"[settings]\nhighlight_styles = \"fg=1\"\n",
			"[settings]\nhighlight_styles = { command = 3 }\n",
			"[settings]\nhighlight_styles = { command = \"\" }\n",
			"[settings.highlight_styles]\ncomment = \"fg=1\\nbold\"\n",
		}) {
		errs := wayu.toml_content_schema_issues(bad)
		testing.expectf(
			t,
			len(errs) == 1 && errs[0].is_error && errs[0].line == 2,
			"%q must be a schema error: %v",
			bad,
			errs,
		)
	}
	for unknown in ([]string {
			"[settings]\nhighlight_styles = { nosuch = \"fg=1\" }\n",
			"[settings.highlight_styles]\nnosuch = \"fg=1\"\n",
		}) {
		w := wayu.toml_content_schema_issues(unknown)
		testing.expectf(
			t,
			len(w) == 1 &&
			!w[0].is_error &&
			strings.contains(w[0].msg, "settings.highlight_styles.nosuch"),
			"%q: unknown style is a warning: %v",
			unknown,
			w,
		)
	}

	clean := wayu.toml_content_schema_issues(
		"version = \"1.0\"\n[settings]\nautosuggest = true\nautosuggest_style = \"fg=8\"\nhighlight = true\nhighlight_styles = { command = \"fg=blue\", unknown-token = \"none\", path_prefix = \"fg=8,underline\" }\n[tools.atuin]\nkind = \"evalcache\"\n[prompt]\nenabled = true\n[prompt.contexts]\ngo = { format = \"go\", detect = [\"go.mod\"] }\n[prompt.interactive]\nasync_rprompt = false\n",
	)
	testing.expectf(t, len(clean) == 0, "known keys must not be reported: %v", clean)
}

// A value of another type than its reader takes is ignored by the reader, so
// the schema check reports it as an error.
@(test)
test_toml_schema_types :: proc(t: ^testing.T) {
	rows := [][2]string {
		{"version = 2\n", "version must be a string"},
		{"[shell]\ntype = 5\n", "shell.type must be a string"},
		{"[settings]\nlazy_compinit = \"true\"\n", "settings.lazy_compinit must be true or false"},
		{"[settings]\ndefer_plugins = \"yes\"\n", "settings.defer_plugins must be true or false"},
		{"[settings]\ncompinit_guard = 0\n", "settings.compinit_guard must be true or false"},
		{"[settings]\nauto_optimize = 1\n", "settings.auto_optimize must be true or false"},
		{
			"[settings]\nautosuggestions_accept_keys = \"^Y\"\n",
			"settings.autosuggestions_accept_keys must be an array of strings",
		},
		{
			"[settings]\nautosuggestions_accept_keys = [\"^Y\", 5]\n",
			"settings.autosuggestions_accept_keys must be an array of strings",
		},
		{"[prompt]\nenabled = \"true\"\n", "prompt.enabled must be true or false"},
		{"[prompt]\nvi_mode = 1\n", "prompt.vi_mode must be true or false"},
		{"[prompt]\nformat = true\n", "prompt.format must be a string"},
		{
			"[prompt.username]\nshow_always = \"no\"\n",
			"prompt.username.show_always must be true or false",
		},
		{"[prompt.dir]\nformat = 3\n", "prompt.dir.format must be a string"},
		{
			"[prompt.character]\nsuccess_symbol = 1\n",
			"prompt.character.success_symbol must be a string",
		},
		{
			"[prompt.interactive]\ntransient_enabled = \"on\"\n",
			"prompt.interactive.transient_enabled must be true or false",
		},
		{
			"[prompt.interactive]\ntoggle_key = 7\n",
			"prompt.interactive.toggle_key must be a string",
		},
		{"[prompt.contexts]\nnode = \"x\"\n", "prompt.contexts.node must be a table"},
		{
			"[prompt.contexts]\nnode = { format = 1 }\n",
			"prompt.contexts.node.format must be a string",
		},
		{
			"[prompt.contexts.node]\ndetect = \"package.json\"\n",
			"prompt.contexts.node.detect must be an array of strings",
		},
		{"[tools]\nzoxide = \"init zsh\"\n", "tools.zoxide must be a table"},
		{"[tools]\nzoxide = { args = 5 }\n", "tools.zoxide.args must be a string"},
		{"[tools.zoxide]\neager = \"yes\"\n", "tools.zoxide.eager must be true or false"},
		{
			"[tools.zoxide]\nhook_commands = [\"a\", 1]\n",
			"tools.zoxide.hook_commands must be an array of strings",
		},
		{"tools.zoxide.kind = 1\n", "tools.zoxide.kind must be a string"},
	}

	for row in rows {
		issues := wayu.toml_content_schema_issues(row[0])
		line := strings.count(row[0], "\n")
		testing.expectf(
			t,
			len(issues) == 1 &&
			issues[0].is_error &&
			issues[0].line == line &&
			issues[0].msg == row[1],
			"%q: want error %q on line %d, got %v",
			row[0],
			row[1],
			line,
			issues,
		)
	}

	two := wayu.toml_content_schema_issues("[tools]\nzoxide = { eager = 1, args = 5 }\n")
	testing.expect_value(t, len(two), 2)
	if len(two) == 2 {
		testing.expect_value(t, two[0].msg, "tools.zoxide.args must be a string")
		testing.expect_value(t, two[1].msg, "tools.zoxide.eager must be true or false")
		for is in two {
			testing.expect_value(t, is.line, 2)
			testing.expect(t, is.is_error)
		}
	}

	// Every key wayu reads, with the type its reader takes: no issue.
	full := wayu.toml_content_schema_issues(
		`version = "1.0"

[shell]
type = "zsh"

[autosuggest]
enabled = true
accept_keybind = "ctrl+y"
style = "fg=8"

[settings]
autosuggest = true
autosuggest_style = "fg=8"
autosuggestions_accept_keys = ["^Y"]
auto_optimize = false
compinit_guard = true
defer_plugins = false
highlight = true
highlight_styles = { command = "fg=green" }
lazy_compinit = false
capture_bytes = 1
undo_bytes = 0
history_bytes = 1
history_entries = 1

[scripts]
default_lang = "bash"

[secrets]
backend = "file"

[tools]
zoxide = { kind = "evalcache", args = "init zsh" }
atuin  = { args = "init zsh --disable-up-arrow", eager = true }
nvm    = { kind = "nvm" }
sdk    = { kind = "lazy", init_script = "~/.sdkman/bin/sdkman-init.sh", hook_commands = ["sdk"] }
keychain = { args = "--eval --quiet id_ed25519", login_only = true }

[prompt]
enabled = true
vi_mode = false
format  = "{username}{dir}{git_branch}[{language_context}](yellow){character} "

[prompt.username]
show_always = true
format = "[$user](white bold) in "

[prompt.hostname]
format = "$hostname"

[prompt.localip]
format = "$localip"

[prompt.dir]
format = "[$dir](cyan bold) "

[prompt.git_branch]
format = "on [$branch](magenta bold) "

[prompt.character]
success_symbol = "[>](green)"
error_symbol   = "[x](red)"
vimcmd_symbol = "[<](green)"
vimcmd_visual_symbol = "[<](yellow)"
vimcmd_replace_symbol = "[<](red)"

[prompt.contexts]
rust   = { format = "rs $version ", detect = ["Cargo.toml"] }
kotlin = { format = "kt ", detect = ["*.kt", "build.gradle.kts"] }

[prompt.interactive]
toggle_enabled = true
toggle_key = "^G"
transient_enabled = true
vi_mode_indicator = true
context_aware = true
async_rprompt = true
rprompt_format = "[ {git_pending}](242)"
`,
	)
	testing.expectf(t, len(full) == 0, "a correct file has no issue: %v", full)

	table := wayu.toml_content_schema_issues(
		"[prompt.contexts.node]\nformat = \"n \"\ndetect = [\"package.json\"]\n",
	)
	testing.expectf(t, len(table) == 0, "a context table is read: %v", table)

	bogus := wayu.toml_content_schema_issues("[prompt.contexts.node]\nbogus = 1\n")
	testing.expect_value(t, len(bogus), 1)
	if len(bogus) == 1 {
		testing.expect_value(t, bogus[0].msg, "unknown key prompt.contexts.node.bogus (ignored)")
		testing.expect_value(t, bogus[0].line, 2)
		testing.expect(t, !bogus[0].is_error)
	}
}

// [paths]/[aliases]/[env] live in entries.json: in wayu.toml they are schema
// errors that name the command which manages them.
@(test)
test_toml_moved_tables_are_errors :: proc(t: ^testing.T) {
	Case :: struct {
		src, cmd: string,
		line:     int,
	}
	cases := []Case {
		{"[shell]\ntype = \"zsh\"\n[paths]\nx = \"/x\"\n", "wayu path add", 3},
		{"[aliases]\nll = \"ls -la\"\n", "wayu alias add", 1},
		{"[env]\nEDITOR = \"vim\"\n", "wayu const add", 1},
		{"env = { A = \"1\" }\n", "wayu const add", 1},
	}
	for c in cases {
		issues := wayu.toml_content_schema_issues(c.src)
		testing.expectf(t, len(issues) == 1, "%q: %v", c.src, issues)
		if len(issues) != 1 {
			continue
		}
		testing.expectf(t, issues[0].is_error, "%q must be an error", c.src)
		testing.expect_value(t, issues[0].line, c.line)
		testing.expectf(t, strings.contains(issues[0].msg, c.cmd), "%q: %s", c.src, issues[0].msg)
		testing.expectf(
			t,
			strings.contains(issues[0].msg, "entries.json"),
			"%q: %s",
			c.src,
			issues[0].msg,
		)
	}
}

// ============================================================================
// TOML VALIDATION TESTS
// ============================================================================

@(test)
test_toml_validate_valid_config :: proc(t: ^testing.T) {
	content := `
version = "1.0"

[shell]
type = "zsh"
`
	config, ok := wayu.toml_parse(content)
	defer wayu.cleanup_toml_config(&config)

	testing.expect(t, ok, "Parsing should succeed")

	result := wayu.toml_validate(config)
	defer if result.error_message != "" do delete(result.error_message)

	testing.expect(t, result.valid, "Valid config should pass validation")
}

@(test)
test_toml_validate_invalid_shell :: proc(t: ^testing.T) {
	content := `
version = "1.0"

[shell]
type = "invalid_shell"
`
	config, ok := wayu.toml_parse(content)
	defer wayu.cleanup_toml_config(&config)

	testing.expect(t, ok, "Parsing should succeed even with invalid shell")

	result := wayu.toml_validate(config)
	defer if result.error_message != "" do delete(result.error_message)

	testing.expect(t, !result.valid, "Invalid shell should fail validation")
}

// OKAMI-277 (CFG-23): the scaffold's `[shell] type` is what gets validated,
// case-insensitively (pre-6.0 scaffolds wrote "ZSH" / "Bash").
@(test)
test_toml_shell_type_table_is_read_and_validated :: proc(t: ^testing.T) {
	cases := []struct {
		value, want: string,
		valid:       bool,
	} {
		{"zsh", "zsh", true},
		{"ZSH", "zsh", true},
		{"Bash", "bash", true},
		{"fish", "fish", true},
		{"tcsh", "tcsh", false},
	}
	for c in cases {
		content := fmt.aprintf("[shell]\ntype = \"%s\"\n", c.value)
		defer delete(content)
		config, ok := wayu.toml_parse(content)
		defer wayu.cleanup_toml_config(&config)
		testing.expect(t, ok, "Parsing should succeed")
		testing.expect_value(t, config.shell, c.want)

		result := wayu.toml_validate(config)
		defer if result.error_message != "" do delete(result.error_message)
		testing.expectf(
			t,
			result.valid == c.valid,
			"[shell] type = %q: valid=%v",
			c.value,
			result.valid,
		)
	}
}

@(test)
test_wayu_toml_scaffold_uses_lowercase_shell_type :: proc(t: ^testing.T) {
	shells := []wayu.ShellType{.ZSH, .BASH, .FISH, .UNKNOWN}
	wants := []string{"zsh", "bash", "fish", "zsh"}
	for s, i in shells {
		scaffold := wayu.wayu_toml_scaffold(s)
		defer delete(scaffold)
		want := fmt.tprintf("[shell]\ntype = \"%s\"\n", wants[i])
		testing.expectf(t, strings.has_prefix(scaffold, want), "scaffold for %v: %q", s, scaffold)

		config, ok := wayu.toml_parse(scaffold)
		defer wayu.cleanup_toml_config(&config)
		testing.expect(t, ok, "scaffold must parse")
		result := wayu.toml_validate(config)
		defer if result.error_message != "" do delete(result.error_message)
		testing.expect(t, result.valid, "scaffold must validate")
	}
}

@(test)
test_toml_parse_empty :: proc(t: ^testing.T) {
	config, ok := wayu.toml_parse("")
	defer wayu.cleanup_toml_config(&config)

	testing.expect(t, ok, "Empty TOML parsing should succeed")
}

@(test)
test_toml_parse_comments :: proc(t: ^testing.T) {
	content := `
# This is a comment
version = "1.0"  # inline comment

# Another comment
[shell]
type = "bash"  # inline comment
`
	config, ok := wayu.toml_parse(content)
	defer wayu.cleanup_toml_config(&config)

	testing.expect(t, ok, "TOML with comments should parse")
	testing.expect(t, config.version == "1.0", "Version should be 1.0")
	testing.expect(t, config.shell == "bash", "Shell should be bash")
}

@(test)
test_toml_parse_rejects_malformed_input :: proc(t: ^testing.T) {
	bad_inputs := []string {
		"version = \"1.0",
		"[paths",
		"= \"value\"",
		"x = [1,",
		"x = { a = 1",
		"shell = zsh",
		"not a key value line",
	}

	for input in bad_inputs {
		config, ok := wayu.toml_parse(input)
		defer wayu.cleanup_toml_config(&config)
		testing.expect(t, !ok, fmt.tprintf("Malformed TOML should fail: %s", input))
	}
}

// ---------------------------------------------------------------------------
// Value / header parsing regressions (quote stripping, comments, UTF-8)
// ---------------------------------------------------------------------------

@(test)
test_toml_parse_kv_line_keeps_inner_single_quote :: proc(t: ^testing.T) {
	// Old reader trimmed `"` then `'` independently → lost the trailing `'`.
	key, val, ok := wayu.toml_parse_kv_line(`glf = "git log --format='%h'"`)
	defer delete(val)
	testing.expect(t, ok)
	testing.expect_value(t, key, "glf")
	testing.expect_value(t, val, "git log --format='%h'")
}

@(test)
test_toml_parse_kv_line_strips_inline_comment :: proc(t: ^testing.T) {
	_, val, ok := wayu.toml_parse_kv_line(`EDITOR = "nvim" # my editor`)
	defer delete(val)
	testing.expect(t, ok)
	testing.expect_value(t, val, "nvim")

	// A `#` inside the string is data, not a comment.
	_, val2, ok2 := wayu.toml_parse_kv_line(`X = "a # b"`)
	defer delete(val2)
	testing.expect(t, ok2)
	testing.expect_value(t, val2, "a # b")
}

@(test)
test_toml_parse_kv_line_literal_and_empty :: proc(t: ^testing.T) {
	// 'literal' strings are verbatim (no escape processing).
	_, lit, ok := wayu.toml_parse_kv_line(`P = 'C:\path\n'`)
	defer delete(lit)
	testing.expect(t, ok)
	testing.expect_value(t, lit, `C:\path\n`)

	// Empty quoted value is a real value, not "skip this line".
	_, empty, ok2 := wayu.toml_parse_kv_line(`FOO = ""`)
	defer delete(empty)
	testing.expect(t, ok2, "FOO = \"\" must parse (was dropped on next rewrite)")
	testing.expect_value(t, empty, "")
}

@(test)
test_unescape_toml_string_utf8 :: proc(t: ^testing.T) {
	out := wayu.unescape_toml_string("café ☕")
	defer delete(out)
	testing.expect_value(t, out, "café ☕") // was mangled to cafÃ©

	out2 := wayu.unescape_toml_string(`caf\u00e9 \U0001F600 \"q\"`)
	defer delete(out2)
	testing.expect_value(t, out2, "café 😀 \"q\"")

	// Malformed \u stays literal.
	out3 := wayu.unescape_toml_string(`\u12`)
	defer delete(out3)
	testing.expect_value(t, out3, `\u12`)
}

// Regression: toml_parse used a fixed arena capped at 1MB, so a large
// wayu.toml exhausted it and crashed.
@(test)
test_toml_parse_large_config :: proc(t: ^testing.T) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "[x]\n")
	N :: 6000
	for i in 0 ..< N {
		fmt.sbprintf(
			&b,
			"a_%d = \"echo some fairly long command number %d with --flags here\"\n",
			i,
			i,
		)
	}
	config, ok := wayu.toml_parse(strings.to_string(b))
	defer wayu.cleanup_toml_config(&config)
	testing.expect(t, ok, "large config must parse")
}

// Names decoded from wayu.toml reach `toml validate` / `toml keys` messages
// with their control characters made visible (no terminal escapes).
@(test)
test_term_safe :: proc(t: ^testing.T) {
	testing.expect_value(t, wayu.term_safe("plain [x] \\ é"), "plain [x] \\ é")
	testing.expect_value(t, wayu.term_safe("a\x1b[2Jb"), "a\\x1B[2Jb")
	testing.expect_value(t, wayu.term_safe("\x00\t\n\x7f"), "\\x00\\t\\n\\x7F")
	testing.expect_value(t, wayu.term_safe("c1\u009b31m"), "c1\\u009B31m")

	issues := wayu.toml_content_schema_issues("\"k\\u001b[2J\" = 1\n")
	testing.expect_value(t, len(issues), 1)
	if len(issues) == 1 {
		msg := wayu.term_safe(issues[0].msg)
		testing.expectf(t, !strings.contains_rune(msg, 0x1b), "escaped: %q", msg)
		testing.expectf(t, strings.contains(msg, "k\\x1B[2J"), "escaped: %q", msg)
	}
	free_all(context.temp_allocator)
}
