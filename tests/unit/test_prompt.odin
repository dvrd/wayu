package test_wayu

// Tests for the native zsh prompt generator (prompt.odin): opt-in gate,
// escaping of [prompt] config text, and the async temp-file handling.

import wayu "../../src"
import "core:strings"
import "core:testing"

@(test)
test_prompt_is_enabled_opt_in :: proc(t: ^testing.T) {
	testing.expect(t, !wayu.prompt_is_enabled(""), "no config -> off")
	testing.expect(t, !wayu.prompt_is_enabled("[aliases]\nll = \"ls\"\n"), "no [prompt] -> off")
	testing.expect(
		t,
		!wayu.prompt_is_enabled("[prompt]\nformat = \"{dir}\"\n"),
		"[prompt] without enabled -> off",
	)
	testing.expect(
		t,
		!wayu.prompt_is_enabled("[prompt]\nenabled = false\n"),
		"enabled = false -> off",
	)
	testing.expect(
		t,
		!wayu.prompt_is_enabled("[prompt.interactive]\nenabled = true\n"),
		"enabled in a subtable doesn't count",
	)
	testing.expect(
		t,
		!wayu.prompt_is_enabled("[settings]\nenabled = true\n[prompt]\n"),
		"enabled in another table doesn't count",
	)
	testing.expect(
		t,
		wayu.prompt_is_enabled("[prompt]\nformat = \"x\"\nenabled = true\n"),
		"enabled = true -> on",
	)
	testing.expect(
		t,
		wayu.prompt_is_enabled("[prompt]\n  enabled=true # opt in\n"),
		"comment and spacing tolerated",
	)
}

@(test)
test_prompt_dq_escape :: proc(t: ^testing.T) {
	testing.expect_value(
		t,
		wayu.prompt_dq_escape(`a"b\c$(id)` + "`x`"),
		`a\"b\\c\$(id)` + "\\`x\\`",
	)
	testing.expect_value(t, wayu.prompt_dq_escape("%n ➜"), "%n ➜")
}

@(test)
test_prompt_config_text_is_escaped :: proc(t: ^testing.T) {
	toml := `[prompt]
enabled = true
format = 'it"s $(id -un) {dir} {character}'

[prompt.character]
success_symbol = "[$(touch x)](green)"

[prompt.dir]
format = '[$dir "q" $(id)](cyan)'
`
	cfg := wayu.parse_full_prompt_config(toml)
	defer wayu.destroy_full_prompt_config(&cfg)
	out := wayu.generate_full_prompt(cfg)
	defer delete(out)

	testing.expect(
		t,
		strings.contains(out, `result+="it\"s \$(id -un) "`),
		"format literal escaped",
	)
	testing.expect(
		t,
		strings.contains(out, `%~ \"q\" \$(id)`),
		"module text escaped, $dir still substituted",
	)
	testing.expect(
		t,
		strings.contains(out, `char_symbol="\$(touch x)"`),
		"character symbol escaped",
	)
	testing.expect(t, !strings.contains(out, `"it"s`), "no raw quote splice")
	testing.expect(
		t,
		!strings.contains(out, `echo "$result"`),
		"print -r, not echo (no backslash escapes)",
	)
}

@(test)
test_prompt_interactive_values_quoted :: proc(t: ^testing.T) {
	toml := `[prompt.interactive]
toggle_enabled = true
toggle_key = "^X'; touch pwn; '"
rprompt_format = '[{git_pending} $(id)](242)'
`
	icfg := wayu.parse_interactive_config(toml)
	code := wayu.generate_interactive_prompt("", icfg)
	defer delete(code)

	testing.expect(
		t,
		strings.contains(code, `bindkey -M emacs '^X'\''; touch pwn; '\''' _wayu_toggle_prompt`),
		"toggle key single-quoted",
	)
	testing.expect(
		t,
		strings.contains(code, `git_pending="%F{242}${git_pending} \$(id)%f"`),
		"rprompt text escaped, token kept",
	)
}

@(test)
test_prompt_async_private_tempdir :: proc(t: ^testing.T) {
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	wayu.generate_async_feature(&sb, "[{git_pending}](242)", true)
	code := strings.to_string(sb)

	testing.expect(t, !strings.contains(code, ".wayu_async_$$"), "no predictable shared temp file")
	// The pending count never runs repo-configured commands (fsmonitor off,
	// skipped when the repo defines a filter driver), zsh and fish.
	fish_worker := wayu.fish_async_worker_script(true)
	for c in ([]string{code, fish_worker}) {
		testing.expect(t, strings.contains(c, wayu.PROMPT_GIT_STATUS), "hardened git status")
		testing.expect(t, strings.contains(c, wayu.PROMPT_GIT_FILTER_RE), "filter driver check")
		testing.expect(t, !strings.contains(c, "command git status"), "no bare git status")
	}
	testing.expect(
		t,
		strings.contains(code, `zf_mkdir -m 700 -- "$_d"`),
		"private 0700 dir, builtin mkdir (no fork)",
	)
	testing.expect(
		t,
		strings.contains(code, `mktemp -d "${TMPDIR:-/tmp}/wayu-async.XXXXXX"`),
		"mktemp -d fallback without zsh/files",
	)
	testing.expect(
		t,
		strings.contains(code, "_wayu_async_worker &!") &&
		!strings.contains(code, "(_wayu_async_worker &)"),
		"worker started with one fork",
	)
	testing.expect(
		t,
		strings.contains(code, `mktemp "$dir/.w.XXXXXX"`),
		"worker writes a fresh (O_EXCL) file",
	)
	testing.expect(
		t,
		strings.contains(code, `mv -f -- "$tmpf" "$dir/data"`),
		"atomic rename into place",
	)
	testing.expect(
		t,
		strings.contains(code, "add-zsh-hook zshexit _wayu_async_cleanup"),
		"dir removed on shell exit",
	)
	// OKAMI-349: no fork in the USR1 handler, none at all when there is
	// nothing to fetch.
	handler := code[strings.index(code, "_wayu_async_on_usr1() {"):strings.index(
		code,
		"function TRAPUSR1",
	)]
	testing.expect(t, strings.contains(handler, `zf_rm -f -- "$f"`), "handler removes with zf_rm")
	testing.expect(t, !strings.contains(handler, "$(<"), "handler reads without $(<)")
	testing.expect(
		t,
		strings.contains(
			code,
			`if [[ -z "$_WAYU_GIT_BRANCH" && ( -z $_WAYU_VERSIONED || $_WAYU_CONTEXT != ${~_WAYU_VERSIONED} ) ]]; then`,
		),
		"worker skipped outside git / versioned contexts",
	)
	testing.expect(
		t,
		strings.contains(code, "_WAYU_VERSIONED='(rust|bun|") &&
		strings.contains(code, `zf_mv -f -- "$tmpf" "$dir/data"`),
		"versioned contexts listed; worker renames with zf_mv",
	)
}

// The version probe runs only when a context format shows $version (zsh and
// fish), and the version text is stripped of control characters.
@(test)
test_prompt_version_probe_gated :: proc(t: ^testing.T) {
	worker_call := `ver="$(_wayu_version_cmd "$_WAYU_CONTEXT")"`
	for show in ([]bool{false, true}) {
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)

		wayu.generate_async_feature(&sb, "[{git_pending}](242)", show)
		code := strings.to_string(sb)
		testing.expect_value(t, strings.contains(code, worker_call), show)
		testing.expect_value(t, strings.contains(code, "_WAYU_VERSIONED=''"), !show)
		testing.expect(
			t,
			strings.contains(code, `_WAYU_CONTEXT_VER=${v//[[:cntrl:]]/}`),
			"zsh version stripped of control characters",
		)
		fish_worker := wayu.fish_async_worker_script(show)
		testing.expect_value(t, strings.contains(fish_worker, "set ver ("), show)
	}

	for pair in wayu.PROMPT_VERSION_CMDS {
		switch pair[0] {
		case "rust":
			testing.expect(
				t,
				strings.has_prefix(
					pair[1],
					`command sh -c 'd=$PWD; while :; do [ -e "$d/rust-toolchain" ]`,
				) &&
				strings.contains(pair[1], `d=${d%/*}; done' && command rustc`),
				"no rustc under a dir with a rust-toolchain file (any parent)",
			)
		case "golang":
			testing.expect(
				t,
				strings.has_prefix(pair[1], "GOTOOLCHAIN=local "),
				"go never downloads a toolchain",
			)
		}
	}

	cfg := wayu.parse_full_prompt_config(
		"[prompt]\nenabled = true\n[prompt.contexts]\nrust = { format = \"rs \" }\n",
	)
	defer wayu.destroy_full_prompt_config(&cfg)

	testing.expect(t, !wayu.prompt_shows_version(&cfg), "no $version: no probe")
	testing.expect(t, !wayu.prompt_shows_version(nil), "no contexts: no probe")
	cfg2 := wayu.parse_full_prompt_config(
		"[prompt]\nenabled = true\n[prompt.contexts]\nrust = { format = \"rs $version \" }\n",
	)
	defer wayu.destroy_full_prompt_config(&cfg2)

	testing.expect(t, wayu.prompt_shows_version(&cfg2), "$version shown: probe")
	icfg := wayu.parse_interactive_config("[prompt]\nenabled = true\n")
	icfg.contexts = &cfg2
	fish := wayu.generate_fish_prompt(cfg2, icfg)
	defer delete(fish)

	testing.expect(
		t,
		strings.contains(
			fish,
			`if test -z "$_wayu_git_branch"; and not contains -- "$_wayu_context" rust bun`,
		),
		"fish worker also starts in a versioned context",
	)
	testing.expect(
		t,
		strings.contains(
			fish,
			`set -g _wayu_context_ver (string replace -ra '[[:cntrl:]]' '' -- "$v")`,
		),
		"fish version stripped of control characters",
	)
}

// GEN-19: the toggle is opt-in, bound after `bindkey -v` and in explicit
// keymaps (it used to land in the emacs map, then reset by `bindkey -v`).
@(test)
test_prompt_toggle_keymap :: proc(t: ^testing.T) {
	{
		icfg := wayu.parse_interactive_config("")
		code := wayu.generate_interactive_prompt("", icfg)
		defer delete(code)
		testing.expect(
			t,
			!strings.contains(code, "_wayu_toggle_prompt"),
			"toggle disabled by default",
		)
	}
	{
		icfg := wayu.parse_interactive_config(
			"[prompt]\nvi_mode = true\n\n[prompt.interactive]\ntoggle_enabled = true\n",
		)
		code := wayu.generate_interactive_prompt("", icfg)
		defer delete(code)
		vi := strings.index(code, "bindkey -v")
		bind := strings.index(code, "bindkey -M viins '^G' _wayu_toggle_prompt")
		testing.expect(t, vi >= 0 && bind > vi, "toggle bound in viins after bindkey -v")
		testing.expect(
			t,
			strings.contains(code, "bindkey -M vicmd '^G' _wayu_toggle_prompt"),
			"and in vicmd",
		)
		testing.expect(
			t,
			!strings.contains(code, "bindkey '^G'"),
			"never into the current main keymap",
		)
	}
	{
		icfg := wayu.parse_interactive_config(
			"[prompt.interactive]\ntoggle_enabled = true\nvi_mode_indicator = false\n",
		)
		code := wayu.generate_interactive_prompt("", icfg)
		defer delete(code)
		testing.expect(
			t,
			strings.contains(code, "bindkey -M emacs '^G' _wayu_toggle_prompt"),
			"emacs keymap without vi mode",
		)
		testing.expect(t, !strings.contains(code, "bindkey -v"), "no vi keymap forced")
	}
}

// GEN-26: default modules carry separators; the user name only shows over
// SSH / as root unless [prompt.username] show_always = true.
@(test)
test_prompt_default_separators_and_username :: proc(t: ^testing.T) {
	{
		cfg := wayu.parse_full_prompt_config("[prompt]\nenabled = true\n")
		defer wayu.destroy_full_prompt_config(&cfg)
		out := wayu.generate_full_prompt(cfg)
		defer delete(out)
		testing.expect(t, strings.contains(out, `%~%b%f "`), "dir followed by a space")
		testing.expect(t, strings.contains(out, `result+="on %`), "git branch prefixed with 'on '")
		testing.expect(
			t,
			strings.contains(
				out,
				`if [[ -n "${SSH_CONNECTION-}${SSH_CLIENT-}${SSH_TTY-}" ]] || (( EUID == 0 )); then`,
			),
			"username gated on ssh/root",
		)
	}
	{
		cfg := wayu.parse_full_prompt_config(
			"[prompt]\nenabled = true\n\n[prompt.username]\nshow_always = true\n",
		)
		defer wayu.destroy_full_prompt_config(&cfg)
		out := wayu.generate_full_prompt(cfg)
		defer delete(out)
		testing.expect(
			t,
			!strings.contains(out, "SSH_CONNECTION"),
			"show_always shows the user name unconditionally",
		)
		testing.expect(t, strings.contains(out, "%n"), "user name still rendered")
	}
}

// OKAMI-279: generated prompt code never calls git/awk/sed/... bare, so a
// user alias or function of that name can't change or break it.
@(test)
test_prompt_external_commands_use_command :: proc(t: ^testing.T) {
	cfg := wayu.parse_full_prompt_config(
		"[prompt]\nenabled = true\nformat = \"{localip}{git_branch}\"\n",
	)
	defer wayu.destroy_full_prompt_config(&cfg)
	base := wayu.generate_full_prompt(cfg)
	defer delete(base)
	icfg := wayu.parse_interactive_config("")
	code := wayu.generate_interactive_prompt(base, icfg)
	defer delete(code)

	for bad in ([]string {
			"(git ",
			"| awk ",
			"| sed ",
			"| head ",
			"| wc ",
			"| tr ",
			"$(mktemp ",
			"    rm -",
			"&& rm ",
			"|| ip ",
			"$(ipconfig ",
		}) {
		testing.expectf(
			t,
			!strings.contains(code, bad),
			"bare external command %q in prompt code",
			bad,
		)
	}
	testing.expect(
		t,
		!strings.contains(code, "git rev-parse"),
		"branch read without forking git (OKAMI-285)",
	)
	testing.expect(
		t,
		strings.contains(
			code,
			"command go version 2>/dev/null | command awk '{print $3}' | command sed 's/go//'",
		),
		"version pipeline via command",
	)
}

// Field-by-field coverage of parse_full_prompt_config (OKAMI-277 split).
@(test)
test_prompt_parse_full_config_fields :: proc(t: ^testing.T) {
	toml := `[prompt]
enabled = true
format = "{dir}{character}"

[prompt.character]
success_symbol = "[> ](green)"
error_symbol = "[x](red)"
vimcmd_symbol = "[N](blue)"
vimcmd_visual_symbol = "[V](blue)"
vimcmd_replace_symbol = "[R](blue)"

[prompt.username]
show_always = true
format = "[$user](red) @ "

[prompt.hostname]
format = "<$hostname>"

[prompt.localip]
format = '($localip)'

[prompt.dir]
format = "[$dir](blue) "

[prompt.git_branch]
format = "br:$branch "

[prompt.contexts]
go = { format = "go $version", detect = ["go.mod", "*.go"] }
rust = { format = "rs", detect = ["Cargo.toml"] }
go = { format = "go2", detect = ["go.work"] }

[other]
format = "ignored"
`
	cfg := wayu.parse_full_prompt_config(toml)
	defer wayu.destroy_full_prompt_config(&cfg)

	testing.expect_value(t, cfg.format, "{dir}{character}")
	testing.expect_value(t, cfg.character_success, ">")
	testing.expect_value(t, cfg.character_error, "x")
	testing.expect_value(t, cfg.vimcmd_symbol, "N")
	testing.expect_value(t, cfg.vimcmd_visual_symbol, "V")
	testing.expect_value(t, cfg.vimcmd_replace_symbol, "R")
	testing.expect_value(t, cfg.username_show_always, true)
	testing.expect_value(t, cfg.username_format, "[$user](red) @ ")
	testing.expect_value(t, cfg.hostname_format, "<$hostname>")
	testing.expect_value(t, cfg.localip_format, "($localip)")
	testing.expect_value(t, cfg.dir_format, "[$dir](blue) ")
	testing.expect_value(t, cfg.git_branch_format, "br:$branch ")

	testing.expect_value(t, len(cfg.context_order), 2)
	if len(cfg.context_order) == 2 {
		testing.expect_value(t, cfg.context_order[0], "go")
		testing.expect_value(t, cfg.context_order[1], "rust")
	}
	testing.expect_value(t, cfg.context_formats["go"], "go2")
	testing.expect_value(t, cfg.context_formats["rust"], "rs")
	go_detect := cfg.context_detects["go"]
	testing.expect_value(t, len(go_detect), 1)
	if len(go_detect) == 1 {
		testing.expect_value(t, go_detect[0], "go.work")
	}
	testing.expect_value(t, len(cfg.context_detects["rust"]), 1)
}

// OKAMI-285: vi mode is opt-in ([prompt] vi_mode = true); without it the
// prompt never touches the keymap or KEYTIMEOUT. With it, zle-line-init and
// zle-keymap-select are chained to existing widgets, not replaced.
@(test)
test_prompt_vi_mode_opt_in_and_chained :: proc(t: ^testing.T) {
	{
		icfg := wayu.parse_interactive_config("[prompt]\nenabled = true\n")
		code := wayu.generate_interactive_prompt("", icfg)
		defer delete(code)
		testing.expect(t, !icfg.vi_mode, "vi_mode defaults to false")
		testing.expect(t, !strings.contains(code, "bindkey -v"), "keymap untouched by default")
		testing.expect(t, !strings.contains(code, "KEYTIMEOUT"), "KEYTIMEOUT untouched by default")
		testing.expect(
			t,
			!strings.contains(code, "zle-keymap-select"),
			"no keymap widget by default",
		)
		testing.expect(
			t,
			strings.contains(code, `typeset -g _WAYU_VI_MODE=""`),
			"character module follows exit status",
		)
	}
	{
		icfg := wayu.parse_interactive_config("[prompt]\nenabled = true\nvi_mode = true # vi\n")
		code := wayu.generate_interactive_prompt("", icfg)
		defer delete(code)
		testing.expect(t, icfg.vi_mode, "vi_mode = true parsed (inline comment ok)")
		testing.expect(t, strings.contains(code, "bindkey -v"), "vi keymap")
		testing.expect(
			t,
			strings.contains(code, "KEYTIMEOUT=1") && !strings.contains(code, "export KEYTIMEOUT"),
			"KEYTIMEOUT set, not exported",
		)
		testing.expect(
			t,
			strings.contains(code, `zle -A "$1" "_wayu_prev_$1"`),
			"existing widget kept",
		)
		testing.expect(
			t,
			strings.contains(code, "_wayu_zle_chain zle-keymap-select _wayu_zle_keymap_select"),
			"keymap-select chained",
		)
		testing.expect(
			t,
			strings.contains(code, "_wayu_zle_chain zle-line-init _wayu_zle_line_init"),
			"line-init chained",
		)
		testing.expect(
			t,
			!strings.contains(code, "zle -N zle-line-init zle-keymap-select"),
			"no plain replacement",
		)
	}
	{
		icfg := wayu.parse_interactive_config(
			"[prompt]\nvi_mode = true\n\n[prompt.interactive]\nvi_mode_indicator = false\n",
		)
		code := wayu.generate_interactive_prompt("", icfg)
		defer delete(code)
		testing.expect(t, strings.contains(code, "bindkey -v"), "vi keymap without the indicator")
		testing.expect(t, !strings.contains(code, "_wayu_zle_chain"), "no indicator widgets")
	}
	{
		// sub-table keys don't count as [prompt] keys
		v, found := wayu.prompt_table_bool("[prompt.interactive]\nvi_mode = true\n", "vi_mode")
		testing.expect(t, !v && !found, "only keys directly under [prompt]")
	}
}

// OKAMI-363: [prompt] / [prompt.*] go through the TOML parser: comments,
// dotted keys, sub-table scoping, multi-line strings and value types are
// honoured (the line matcher took `# success_symbol = ...` comments, read
// `toggle_enabled = true # not false` as false, and `"false"` strings).
@(test)
test_prompt_config_uses_toml_parser :: proc(t: ^testing.T) {
	toml := `[prompt]
enabled = true
character.success_symbol = "[S](green)"
format = """{dir}
{character}"""

[prompt.character]
# error_symbol = "[X](red)"
error_symbol = "[E](red)" # vimcmd_symbol = "[Z](red)"

[prompt.contexts.kt]
format = "kt "
detect = ["*.kt"]

[prompt.interactive]
toggle_enabled = true # not false
context_aware = "false"
async_rprompt = false
rprompt_format = '[{git_branch}](242)'

[other]
vimcmd_symbol = "[O](red)"
`
	cfg := wayu.parse_full_prompt_config(toml)
	defer wayu.destroy_full_prompt_config(&cfg)
	testing.expect_value(t, cfg.character_success, "S")
	testing.expect_value(t, cfg.character_error, "E")
	testing.expect_value(t, cfg.vimcmd_symbol, "❮")
	testing.expect_value(t, cfg.format, "{dir}\n{character}")
	testing.expect_value(t, len(cfg.context_order), 1)
	testing.expect_value(t, cfg.context_formats["kt"], "kt ")
	testing.expect_value(t, len(cfg.context_detects["kt"]), 1)

	icfg := wayu.parse_interactive_config(toml)
	testing.expect(t, icfg.toggle_enabled, "boolean read, comment ignored")
	testing.expect(t, icfg.context_aware, "a string is not a boolean: default kept")
	testing.expect(t, !icfg.async_rprompt, "async_rprompt = false")
	testing.expect_value(t, icfg.rprompt_format, "[{git_branch}](242)")

	testing.expect(t, wayu.prompt_is_enabled(toml), "enabled")
	testing.expect(
		t,
		!wayu.prompt_is_enabled("[prompt]\n# enabled = true\nenabled = false\n"),
		"comment ignored",
	)
}

// OKAMI-343: values from outside the config reach PS1/RPROMPT with `%`
// doubled (async right prompt and local IP included).
@(test)
test_prompt_values_percent_escaped :: proc(t: ^testing.T) {
	cfg := wayu.parse_full_prompt_config(
		"[prompt]\nenabled = true\nformat = \"{localip}{git_branch}\"\n",
	)
	defer wayu.destroy_full_prompt_config(&cfg)
	base := wayu.generate_full_prompt(cfg)
	defer delete(base)
	icfg := wayu.parse_interactive_config(
		"[prompt.interactive]\nrprompt_format = \"{git_branch} {git_pending}\"\n",
	)
	code := wayu.generate_interactive_prompt(base, icfg)
	defer delete(code)
	testing.expect(t, strings.contains(code, `${_WAYU_LOCALIP//\%/%%}`), "local ip escaped")
	testing.expect(
		t,
		strings.count(code, `${_WAYU_GIT_BRANCH//\%/%%}`) == 2,
		"branch escaped in PS1 and the async right prompt",
	)
	testing.expect(t, !strings.contains(code, `"${_WAYU_GIT_BRANCH}"`), "no raw branch")
}

// OKAMI-368: fish prompt — styles become ANSI printf formats, config text
// is a single-quoted literal (never run), tokens map to fish expressions,
// vi mode / toggle / async parts follow [prompt.interactive].
@(test)
test_fish_prompt_generation :: proc(t: ^testing.T) {
	testing.expect_value(t, wayu.style_to_ansi("cyan bold"), `\e[36;1m`)
	testing.expect_value(t, wayu.style_to_ansi("242"), `\e[38;5;242m`)
	testing.expect_value(t, wayu.style_to_ansi("orange"), `\e[38;5;208m`)
	testing.expect_value(t, wayu.style_to_ansi("nope"), "")

	toml := `[prompt]
enabled = true
vi_mode = true
format = "{dir}$(id) it's {character}"
[prompt.interactive]
toggle_enabled = true
toggle_key = "^X'; touch pwn"
`
	cfg := wayu.parse_full_prompt_config(toml)
	defer wayu.destroy_full_prompt_config(&cfg)
	icfg := wayu.parse_interactive_config(toml)
	icfg.contexts = &cfg
	code := wayu.generate_fish_prompt(cfg, icfg)
	defer delete(code)

	testing.expect(t, strings.contains(code, "function fish_prompt\n"), "fish_prompt defined")
	testing.expect(t, strings.contains(code, `printf '%s' '$(id) it\'s '`), "config text literal")
	testing.expect(t, strings.contains(code, "printf '%s' (_wayu_prompt_dir)"), "$dir mapped")
	testing.expect(t, strings.contains(code, `printf '\e[36;1m'`), "dir style")
	testing.expect(
		t,
		strings.contains(code, "set -g fish_key_bindings fish_vi_key_bindings"),
		"vi mode",
	)
	testing.expect(
		t,
		strings.contains(code, "switch $fish_bind_mode"),
		"character follows bind mode",
	)
	testing.expect(t, !strings.contains(code, "touch pwn"), "bad toggle key not bound or echoed")
	testing.expect(t, strings.contains(code, "function fish_right_prompt"), "async right prompt")
	// No format shows $version: the worker runs only in a git work tree.
	testing.expect(
		t,
		strings.contains(code, "if test -z \"$_wayu_git_branch\"\n") &&
		!strings.contains(code, `not contains -- "$_wayu_context"`),
		"worker only where there is something to fetch",
	)

	icfg2 := wayu.parse_interactive_config(
		"[prompt]\nenabled = true\n[prompt.interactive]\ntoggle_enabled = true\n",
	)
	code2 := wayu.generate_fish_prompt(cfg, icfg2)
	defer delete(code2)
	testing.expect(t, strings.contains(code2, `    bind \cg _wayu_toggle_prompt`), "^G -> \\cg")
	testing.expect(t, !strings.contains(code2, "fish_vi_key_bindings"), "no vi mode by default")
}

// Each style word is started and ended around its own text only.
@(test)
test_prompt_zsh_styles_open_and_close :: proc(t: ^testing.T) {
	cases := [][2]string {
		{"[x](cyan)", "%F{6}x%f"},
		{"[x](bold)", "%Bx%b"},
		{"[x](cyan bold)", "%F{6}%Bx%b%f"},
		{"[x](bold underline)", "%B%Ux%u%b"},
		{"[x](italic)", "%{\x1b[3m%}x%{\x1b[23m%}"},
		{"[x](dim red)", "%{\x1b[2m%}%F{1}x%f%{\x1b[22m%}"},
		{"[x](242)", "%F{242}x%f"},
		{"[x](nonsense)", "x"},
		{"a[x](bold)b", "a%Bx%bb"},
	}
	for c in cases {
		out := wayu.dsl_to_zsh_format(c[0])
		defer delete(out)

		testing.expect_value(t, out, c[1])
	}

	cfg := wayu.parse_full_prompt_config(
		"[prompt]\nenabled = true\nformat = \"[{dir}](underline italic){character} \"\n",
	)
	defer wayu.destroy_full_prompt_config(&cfg)
	out := wayu.generate_full_prompt(cfg)
	defer delete(out)

	testing.expect(t, !strings.contains(out, "%3m"), "no host name escape for italic")
	testing.expect(t, !strings.contains(out, "%2m"), "no host name escape for dim")
	testing.expect(
		t,
		strings.contains(out, "  result+=\"%{\x1b[23m%}%u\"\n"),
		"token style ended in reverse order",
	)
}

// The case arms of {language_context} follow the file order, so the
// generated code is the same on every build.
@(test)
test_prompt_zsh_contexts_in_file_order :: proc(t: ^testing.T) {
	cfg := wayu.parse_full_prompt_config(
		`[prompt]
enabled = true
format = "{language_context}{character} "

[prompt.contexts]
c1 = { format = "c1 ", detect = ["c1.txt"] }
c2 = { format = "c2 ", detect = ["c2.txt"] }
c3 = { format = "c3 ", detect = ["c3.txt"] }
c4 = { format = "c4 ", detect = ["c4.txt"] }
c5 = { format = "c5 ", detect = ["c5.txt"] }
c6 = { format = "c6 ", detect = ["c6.txt"] }
c7 = { format = "c7 ", detect = ["c7.txt"] }
c8 = { format = "c8 ", detect = ["c8.txt"] }
`,
	)
	defer wayu.destroy_full_prompt_config(&cfg)
	out := wayu.generate_full_prompt(cfg)
	defer delete(out)

	arms := [?]string{"c1", "c2", "c3", "c4", "c5", "c6", "c7", "c8"}
	last := -1
	for name in arms {
		arm := strings.concatenate({"    ", name, ") result+="})
		defer delete(arm)

		at := strings.index(out, arm)
		testing.expectf(t, at > last, "arm %s out of order (at %d, previous %d)", name, at, last)
		last = at
	}
}
