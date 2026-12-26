package test_wayu

import wayu "../../src"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_startup_check_separate_files :: proc(t: ^testing.T) {
	root := test_tmp("startup_syntax")
	testing.expect_value(t, wayu.make_wayu_dir(root), nil)
	defer os.remove_all(root)

	original := wayu.wayu
	defer {
		wayu.wayu = original
	}

	wayu.wayu.shell = .BASH
	wayu.wayu.config, wayu.wayu.data = root, root
	results := make([dynamic]wayu.CheckResult)
	defer delete(results)

	wayu.check_generated_startup(&results)
	testing.expect_value(t, len(results), 0)

	// A second file must not accidentally close the first file's open quote.
	for row in ([][2]string{{"init", "true\n"}, {"tools", "echo 'private\n"}, {"extra", "'\n"}}) {
		path := fmt.tprintf("%s/%s.bash", root, row[0])
		testing.expect_value(t, os.write_entire_file(path, transmute([]byte)row[1]), nil)
	}

	wayu.check_generated_startup(&results)
	testing.expect_value(t, len(results), 1)
	if len(results) == 1 {
		r := results[0]
		testing.expect_value(t, r.status, .ERROR)
		testing.expect(t, !strings.contains(r.message, "private"))
		for name in ([]string{"core", "path_sync", "tools", "extra"}) {
			testing.expect(t, strings.contains(r.message, fmt.tprintf("%s.bash", name)))
		}
	}
}
