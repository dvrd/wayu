package test_wayu

import wayu "../../src"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_shell_extension_bash :: proc(t: ^testing.T) {
	ext := wayu.get_shell_extension(.BASH)
	testing.expect_value(t, ext, "bash")
}

@(test)
test_shell_extension_zsh :: proc(t: ^testing.T) {
	ext := wayu.get_shell_extension(.ZSH)
	testing.expect_value(t, ext, "zsh")
}

@(test)
test_shell_extension_fish :: proc(t: ^testing.T) {
	ext := wayu.get_shell_extension(.FISH)
	testing.expect_value(t, ext, "fish")
}

@(test)
test_shell_extension_unknown :: proc(t: ^testing.T) {
	ext := wayu.get_shell_extension(.UNKNOWN)
	testing.expect_value(t, ext, "sh")
}

@(test)
test_get_shell_name :: proc(t: ^testing.T) {
	bash_name := wayu.get_shell_name(.BASH)
	testing.expect_value(t, bash_name, "Bash")

	zsh_name := wayu.get_shell_name(.ZSH)
	testing.expect_value(t, zsh_name, "ZSH")

	fish_name := wayu.get_shell_name(.FISH)
	testing.expect_value(t, fish_name, "Fish")

	unknown_name := wayu.get_shell_name(.UNKNOWN)
	testing.expect_value(t, unknown_name, "Unknown")
}

@(test)
test_get_shebang :: proc(t: ^testing.T) {
	bash_shebang := wayu.get_shebang(.BASH)
	testing.expect_value(t, bash_shebang, "#!/usr/bin/env bash")

	zsh_shebang := wayu.get_shebang(.ZSH)
	testing.expect_value(t, zsh_shebang, "#!/usr/bin/env zsh")

	fish_shebang := wayu.get_shebang(.FISH)
	testing.expect_value(t, fish_shebang, "#!/usr/bin/env fish")

	unknown_shebang := wayu.get_shebang(.UNKNOWN)
	testing.expect_value(t, unknown_shebang, "#!/bin/sh")
}

@(test)
test_parse_shell_type :: proc(t: ^testing.T) {
	bash_type := wayu.parse_shell_type("bash")
	testing.expect_value(t, bash_type, wayu.ShellType.BASH)

	bash_upper := wayu.parse_shell_type("BASH")
	testing.expect_value(t, bash_upper, wayu.ShellType.BASH)

	zsh_type := wayu.parse_shell_type("zsh")
	testing.expect_value(t, zsh_type, wayu.ShellType.ZSH)

	zsh_upper := wayu.parse_shell_type("ZSH")
	testing.expect_value(t, zsh_upper, wayu.ShellType.ZSH)

	fish_type := wayu.parse_shell_type("fish")
	testing.expect_value(t, fish_type, wayu.ShellType.FISH)

	fish_upper := wayu.parse_shell_type("FISH")
	testing.expect_value(t, fish_upper, wayu.ShellType.FISH)

	unknown_type := wayu.parse_shell_type("tcsh")
	testing.expect_value(t, unknown_type, wayu.ShellType.UNKNOWN)
}

@(test)
test_validate_shell_compatibility :: proc(t: ^testing.T) {
	// Test valid shells
	bash_valid, bash_msg := wayu.validate_shell_compatibility(.BASH)
	testing.expect_value(t, bash_valid, true)
	testing.expect_value(t, bash_msg, "")

	zsh_valid, zsh_msg := wayu.validate_shell_compatibility(.ZSH)
	testing.expect_value(t, zsh_valid, true)
	testing.expect_value(t, zsh_msg, "")

	fish_valid, fish_msg := wayu.validate_shell_compatibility(.FISH)
	testing.expect_value(t, fish_valid, true)
	testing.expect_value(t, fish_msg, "")

	// Test unknown shell
	unknown_valid, unknown_msg := wayu.validate_shell_compatibility(.UNKNOWN)
	testing.expect_value(t, unknown_valid, false)
	testing.expect(t, len(unknown_msg) > 0, "Unknown shell should have error message")
}

@(test)
test_get_init_template :: proc(t: ^testing.T) {
	bash_template := wayu.get_init_template(.BASH)
	testing.expect(
		t,
		strings.contains(bash_template, "#!/usr/bin/env bash"),
		"Bash template should have bash shebang",
	)
	testing.expect(
		t,
		strings.contains(bash_template, ".bash"),
		"Bash init should reference .bash files",
	)

	zsh_template := wayu.get_init_template(.ZSH)
	testing.expect(
		t,
		strings.contains(zsh_template, "#!/usr/bin/env zsh"),
		"ZSH template should have zsh shebang",
	)
	testing.expect(
		t,
		strings.contains(zsh_template, ".zsh"),
		"ZSH init should reference .zsh files",
	)
}

@(test)
test_get_tools_template :: proc(t: ^testing.T) {
	// tools.{zsh,bash} is the user escape hatch for tool init that the
	// declarative [tools] table in wayu.toml doesn't model. Verify the
	// shebang is correct and the template points users at [tools].
	bash_template := wayu.get_tools_template(.BASH)
	testing.expect(
		t,
		strings.contains(bash_template, "#!/usr/bin/env bash"),
		"Bash template should have bash shebang",
	)
	testing.expect(
		t,
		strings.contains(bash_template, "[tools]") ||
		strings.contains(bash_template, "starship init bash"),
		"Bash template should reference [tools] (or keep a starship example for legacy users)",
	)

	zsh_template := wayu.get_tools_template(.ZSH)
	testing.expect(
		t,
		strings.contains(zsh_template, "#!/usr/bin/env zsh"),
		"ZSH template should have zsh shebang",
	)
	testing.expect(
		t,
		strings.contains(zsh_template, "[tools]"),
		"ZSH template should point users at the declarative [tools] table",
	)
}

// Regression test for D2: verify get_*_template routes all four ShellType
// variants correctly after collapsing the six near-identical getters into a
// shared `select_template` dispatch helper. See thoughts/code_review_2026-04-24.md D2.
@(test)
test_template_routing_all_shells :: proc(t: ^testing.T) {
	// Fish routing was not covered by the existing per-getter tests.
	fish_init := wayu.get_init_template(.FISH)
	testing.expect(
		t,
		strings.contains(fish_init, "fish") || strings.contains(fish_init, ".fish"),
		"Fish init template should mention fish",
	)

	// UNKNOWN must fall back to Bash template (matches pre-refactor behavior).
	testing.expect(
		t,
		wayu.get_init_template(.UNKNOWN) == wayu.get_init_template(.BASH),
		"UNKNOWN must fall back to the Bash template",
	)

	unknown_extra := wayu.get_extra_template(.UNKNOWN)
	bash_extra := wayu.get_extra_template(.BASH)
	testing.expect(
		t,
		unknown_extra == bash_extra,
		"UNKNOWN extra must fall back to the Bash extra template",
	)
}

@(test)
test_bash_rc_path_ownership :: proc(t: ^testing.T) {
	home := os.get_env("HOME", context.temp_allocator)
	profile := fmt.tprintf("%s/.bash_profile", home)
	expected := profile if os.exists(profile) else fmt.tprintf("%s/.bashrc", home)
	path := wayu.get_rc_file_path(.BASH)
	defer delete(path)

	testing.expect_value(t, path, expected)
}

@(test)
test_fish_rc_path_follows_xdg_config_home :: proc(t: ^testing.T) {
	home := os.get_env("HOME", context.temp_allocator)
	saved, had_saved := os.lookup_env("XDG_CONFIG_HOME", context.temp_allocator)
	defer if had_saved {
		os.set_env("XDG_CONFIG_HOME", saved)
	} else {
		os.unset_env("XDG_CONFIG_HOME")
	}

	os.set_env("XDG_CONFIG_HOME", "/xdg")
	set_path := wayu.get_rc_file_path(.FISH)
	defer delete(set_path)

	testing.expect_value(t, set_path, "/xdg/fish/config.fish")

	os.set_env("XDG_CONFIG_HOME", "")
	empty_path := wayu.get_rc_file_path(.FISH)
	defer delete(empty_path)

	testing.expect_value(t, empty_path, fmt.tprintf("%s/.config/fish/config.fish", home))
}
