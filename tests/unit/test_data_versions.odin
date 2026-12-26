package test_wayu

import wayu "../../src"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

@(test)
test_entries_newer_version_is_named :: proc(t: ^testing.T) {
	for c in ([]struct {
			version, want: string,
		} {
			{
				"2",
				"version 2 was written by a newer wayu (this one reads up to version 1): upgrade wayu",
			},
			{"0", "must be the number 1"},
			{`"2"`, "must be the number 1"},
			{"1", "unknown field"},
		}) {
		_, problem, ok := wayu.entries_parse(
			fmt.tprintf(`%c"version":%s,"profiles":[]%c`, '{', c.version, '}'),
		)
		testing.expectf(
			t,
			!ok && strings.contains(problem, c.want),
			"version %s: %s",
			c.version,
			problem,
		)
	}
}

@(test)
test_plugins_json_version_rule :: proc(t: ^testing.T) {
	for v in ([]string{"", "1.0"}) {
		testing.expect_value(t, wayu.plugin_json_version_problem(v), "")
	}

	for v in ([]string{"2.0", "1.1", "10.0"}) {
		testing.expect_value(
			t,
			wayu.plugin_json_version_problem(v),
			wayu.newer_data_version(v, "1.0"),
		)
	}

	for v in ([]string{"0.9", "banana", "1", "1.0.0", "1..2"}) {
		testing.expectf(
			t,
			strings.contains(wayu.plugin_json_version_problem(v), "unsupported version"),
			"%s",
			v,
		)
	}
}

// Pin the serialized keys, including nested and optional ones. Each object
// includes all keys except env entries, whose two shapes are checked separately.
expect_fields :: proc(t: ^testing.T, v: json.Value, keys: string, message: string) -> json.Object {
	obj, ok := v.(json.Object)
	expected := strings.fields(keys, context.temp_allocator)
	testing.expectf(t, ok && len(obj) == len(expected), "%s Expected: %s", message, keys)
	for key in expected {
		testing.expectf(t, key in obj, "%s Missing: %s", message, key)
	}

	return obj
}

@(test)
test_entries_format_is_pinned :: proc(t: ^testing.T) {
	msg :: "entries.json's fields changed: raise ENTRIES_FORMAT_VERSION, migrate the previous format (docs/STABILITY.md), then update this list."
	testing.expect(t, wayu.ENTRIES_FORMAT_VERSION == 1, msg)
	context.allocator = context.temp_allocator
	s: wayu.EntryStore
	append(&s.paths, wayu.StorePath{"bin", "/bin"})
	append(&s.aliases, wayu.StoreAlias{"a", "echo", true})
	append(&s.env, wayu.StoreEnv{"A", "a", false, false}, wayu.StoreEnv{"B", "", true, true})
	append(&s.fpath, "/completions")
	append(&s.generators, wayu.StoreGenerator{"zsh", "tool", "completion"})
	doc, err := json.parse_string(wayu.entries_serialize(&s), .JSON, true, context.temp_allocator)
	testing.expect(t, err == nil, msg)
	root := expect_fields(t, doc, "version paths aliases env fpath generators", msg)
	expect_fields(t, root["paths"].(json.Array)[0], "key dir", msg)
	expect_fields(t, root["aliases"].(json.Array)[0], "name value host_only", msg)
	expect_fields(t, root["env"].(json.Array)[0], "name value", msg)
	expect_fields(t, root["env"].(json.Array)[1], "name secret run_only", msg)
	expect_fields(t, root["generators"].(json.Array)[0], "shell cmd args", msg)
}

@(test)
test_plugins_json_format_is_pinned :: proc(t: ^testing.T) {
	msg :: "plugins.json's fields changed: raise PLUGINS_FORMAT_VERSION, migrate the previous format (docs/STABILITY.md), then update this list."
	testing.expect(t, wayu.PLUGINS_FORMAT_VERSION == "1.0", msg)
	context.allocator = context.temp_allocator
	cfg := wayu.PluginConfigJSON {
		version      = wayu.PLUGINS_FORMAT_VERSION,
		last_updated = "now",
	}

	append(
		&cfg.plugins,
		wayu.PluginMetadata {
			name = "demo",
			enabled = true,
			git = {branch = "main"},
			conflicts = {detected = true},
		},
	)
	data, err := json.marshal(cfg, wayu.PLUGIN_MARSHAL_OPTIONS)
	testing.expect(t, err == nil, msg)
	doc, parse_err := json.parse_string(string(data), .JSON5, true, context.temp_allocator)
	testing.expect(t, parse_err == nil, msg)
	root := expect_fields(t, doc, "version last_updated plugins", msg)
	p := expect_fields(
		t,
		root["plugins"].(json.Array)[0],
		"name display_name url source_type enabled shell installed_path use template git dependencies priority conflicts",
		msg,
	)
	expect_fields(
		t,
		p["git"],
		"ref_type branch tag commit pinned_ref last_checked remote_commit",
		msg,
	)
	expect_fields(
		t,
		p["conflicts"],
		"env_vars functions aliases_ detected conflicting_plugins",
		msg,
	)
}
