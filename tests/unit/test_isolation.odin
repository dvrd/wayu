// test_isolation.odin - Tests keep wayu's config dir and data dir apart.
//
// A teardown that restores both globals to the same value ("config = original;
// data = original") leaves every test that runs afterwards with data == config,
// so a bug that writes a managed file into the config dir can never be caught.
// Tests swap the dirs with dirs_use and restore them with dirs_restore. This
// check reads every tests/unit file and fails on any line that assigns the
// config dir and the data dir the same right-hand side. It is static, so it
// does not depend on the order the runner picks.

package test_wayu

import "core:strings"
import "core:testing"

// assigned_value returns the right-hand side of `<target> = ` on line, up to
// the next `;`, `}` or the end of the line.
assigned_value :: proc(line, target: string) -> (value: string, ok: bool) {
	needle := strings.concatenate({target, " = "}, context.temp_allocator)
	at := strings.index(line, needle)
	if at < 0 {
		return "", false
	}

	rest := line[at + len(needle):]
	end := strings.index_any(rest, ";}")
	if end >= 0 {
		rest = rest[:end]
	}

	return strings.trim_space(rest), true
}

@(test)
test_no_config_equals_data_assignment :: proc(t: ^testing.T) {
	files := #load_directory(".")
	checked := 0
	for f in files {
		if !strings.has_suffix(f.name, ".odin") || f.name == "test_isolation.odin" do continue
		checked += 1
		text := string(f.data)
		line_no := 0
		for line in strings.split_lines_iterator(&text) {
			line_no += 1
			config, has_config := assigned_value(line, "wayu.wayu.config")
			data, has_data := assigned_value(line, "wayu.wayu.data")
			if has_config && has_data && config == data {
				testing.expectf(
					t,
					false,
					"%s:%d assigns the config dir and the data dir the same value (%s): restore them with dirs_restore",
					f.name,
					line_no,
					config,
				)
			}
		}
	}

	testing.expectf(t, checked > 20, "tests/unit not loaded (%d files)", checked)
}
