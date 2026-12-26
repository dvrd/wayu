package test_wayu

import wayu "../../src"
import "core:testing"

@(test)
test_explicit_suggestion_setting_overrides_legacy_key :: proc(t: ^testing.T) {
	cfg := wayu.Native_Suggest_Config {
		enabled = true,
	}
	wayu.native_suggest_configure(
		&cfg,
		"[settings]\nautosuggest = true\n[autosuggest]\nenabled = false\n",
	)
	testing.expect(t, !cfg.enabled)
}

// Each new query releases the previous answer's memory and still returns
// correct results; extending the prefix reuses the loaded answer.
@(test)
test_suggest_query_resets_its_arena :: proc(t: ^testing.T) {
	s: wayu.Native_Session
	q: wayu.Native_Suggest_Query
	defer wayu.native_suggest_query_destroy(&q)

	first := wayu.native_command_matches(&q, &s, "ech")
	testing.expect(t, len(first) > 0 && first[0] == "echo")
	testing.expect(t, len(wayu.native_command_matches(&q, &s, "echo")) > 0)
	testing.expect_value(t, q.prefix, "ech")
	for _ in 0 ..< 3 {
		_ = wayu.native_command_matches(&q, &s, "pw")
		again := wayu.native_command_matches(&q, &s, "ech")
		testing.expect(t, len(again) > 0 && again[0] == "echo")
	}
	testing.expect_value(t, q.prefix, "ech")
}

@(test)
test_atuin_requires_a_tool_table :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	cfg := wayu.Native_Suggest_Config {
		enabled = true,
	}

	wayu.native_suggest_configure(&cfg, "[tools]\natuin = false\n")
	testing.expect(t, !cfg.atuin)
	wayu.native_suggest_configure(&cfg, "[tools]\natuin = {}\n")
	testing.expect(t, cfg.atuin)
}
