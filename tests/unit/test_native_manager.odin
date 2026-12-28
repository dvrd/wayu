package test_wayu

import wayu "../../src"
import "core:testing"

@(test)
test_native_manager_dispatch :: proc(t: ^testing.T) {
	s: wayu.Native_Session
	for spec in wayu.WAYU_COMMAND_SPECS {
		for name in spec.names {
			testing.expect_value(
				t,
				wayu.native_manager_command(&s, []string{name, "--help"}),
				name != "find" && name != "login",
			)
		}
	}

	for word in ([]string{"--json", "--full", "--source=external", "get", "add", "remove"}) {
		testing.expect(t, wayu.native_manager_command(&s, []string{"env", word}), word)
	}

	for word in ([]string{"--", "-i", "-u", "VALUE=example", "ls", "rm", "printenv"}) {
		testing.expect(t, !wayu.native_manager_command(&s, []string{"env", word}), word)
	}

	testing.expect(t, !wayu.native_manager_command(&s, []string{"reload"}))
	testing.expect(t, !wayu.native_manager_command(&s, []string{"login"}))
	testing.expect(t, !wayu.native_manager_command(&s, []string{"login", "edit"}))
	testing.expect(
		t,
		!wayu.native_manager_command(&s, []string{"login", "edit", "--shell", "zsh"}),
	)
	testing.expect(t, !wayu.native_manager_command(&s, []string{"login", "guest"}))
	testing.expect(t, !wayu.native_manager_command(&s, []string{"login", "--", "edit"}))
	testing.expect(t, !wayu.native_manager_command(&s, []string{"login", "-h", "host", "guest"}))
	testing.expect(t, !wayu.native_manager_command(&s, []string{"login", "-f", "guest"}))
	testing.expect(t, wayu.native_manager_command(&s, []string{"reload", "status"}))
	testing.expect(t, !wayu.native_manager_command(&s, []string{"export", "check"}))
	testing.expect(t, wayu.native_manager_command(&s, []string{"export", "--check"}))
	s.jump_cmd = "path"
	testing.expect(t, !wayu.native_manager_command(&s, []string{"path", "list"}))
}

@(test)
test_native_manager_completion :: proc(t: ^testing.T) {
	s: wayu.Native_Session
	choices := make(map[string]bool, context.temp_allocator)
	for name in ([]string{"export", "script", "watch"}) {
		clear(&choices)
		wayu.native_complete_manager(&s, &choices, []string{name}, "-")
		testing.expect(t, "--help" in choices, name)
		testing.expect(t, "-n" not_in choices && "-f" not_in choices && "-y" not_in choices, name)
	}

	clear(&choices)
	wayu.native_complete_manager(&s, &choices, []string{"login"}, "ed")
	wayu.native_complete_manager(&s, &choices, []string{"login"}, "--")
	wayu.native_complete_manager(&s, &choices, []string{"login", "edit"}, "--s")
	testing.expect_value(t, len(choices), 0)
	wayu.native_complete_manager(&s, &choices, []string{"wayu", "login"}, "ed")
	testing.expect(t, "edit" in choices)
	clear(&choices)
	wayu.native_complete_manager(&s, &choices, []string{"wayu", "login"}, "--")
	testing.expect(t, "--help" in choices && "--shell" not_in choices)
	clear(&choices)
	wayu.native_complete_manager(&s, &choices, []string{"wayu", "login", "edit"}, "--s")
	testing.expect(t, "--shell" in choices)
	clear(&choices)
	wayu.native_complete_manager(&s, &choices, []string{"wayu", "login", "edit", "--shell"}, "z")
	testing.expect(t, "zsh" in choices)
	clear(&choices)
	wayu.native_complete_manager(&s, &choices, []string{"watch"}, "st")
	testing.expect(t, "start" in choices && "stop" in choices && "status" in choices)
	clear(&choices)
	wayu.native_complete_manager(&s, &choices, []string{"env"}, "r")
	testing.expect(t, "remove" in choices && "rm" not_in choices)
	clear(&choices)
	wayu.native_complete_manager(&s, &choices, []string{"wayu", "env"}, "r")
	testing.expect(t, "rm" in choices)
	clear(&choices)
	wayu.native_complete_manager(&s, &choices, []string{"const", "list"}, "--j")
	testing.expect(t, "--json" in choices)
	clear(&choices)
	wayu.native_complete_manager(&s, &choices, []string{"const", "add", "--"}, "--")
	testing.expect_value(t, len(choices), 0)
}
