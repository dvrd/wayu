// wayu build script — replaces Taskfile.yml
//
// Bootstrap:
//   odin build build -out:build_it && ./build_it <target>
//
// Targets:
//   build     — optimized release build (default); --target=<odin target>
//               cross-compiles (release: darwin_amd64 on an arm64 Mac)
//   debug     — debug build with symbols
//   test      — run unit tests
//   check     — type-check only
//   clean     — remove build artifacts
//   install   — build + copy to $PREFIX/bin (default /usr/local/bin, through sudo
//               when not writable) + init for bash/zsh/fish;
//               refuses while Homebrew manages wayu unless --force
//   dev       — debug build + run with remaining args
//   release   — test + commit + tag + atomic push of main and the tag
//               (the push to main runs bump.yml: CI, then publish + Homebrew)
//   docs      — sync docs/index.html + README.md version from src/main.odin and
//               regenerate the docs pages, sitemap and test count (site.odin)
//               (--check: verify only, exit 1 on drift)
//   help      — show available targets

package main

import bld "../bld"
import "core:c"
import "core:fmt"
import "core:hash"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

SRC_DIR :: "src"
BIN_DIR :: "bin"
BINARY_NAME :: "wayu"
TEST_DIR :: "tests/unit"
INTEGRATION_TEST_DIR :: "tests/integration"

// How long each test command may run before it is stopped, so that a hung
// test ends the run. WAYU_TEST_TIME_LIMIT (seconds) replaces all three.
UNIT_TESTS_TIME_LIMIT :: 20 * time.Minute
INTEGRATION_TESTS_TIME_LIMIT :: 30 * time.Minute
RUBY_SUITE_TIME_LIMIT :: 15 * time.Minute

// Computed paths — avoids repeating fmt.tprintf("%s/%s", ...) everywhere.
bin_path :: proc() -> string {
	return fmt.tprintf("%s/%s", BIN_DIR, BINARY_NAME)
}

debug_path :: proc() -> string {
	return fmt.tprintf("%s/%s_debug", BIN_DIR, BINARY_NAME)
}

main :: proc() {
	when ODIN_OS == .Darwin {
		if len(os.args) > 1 && os.args[1] == "install" {
			dir, _ := install_dir()
			clean, _ := os.clean_path(dir, context.temp_allocator)
			if clean == "/bin" || clean == "/usr/bin" {
				bld.log_error(
					"%s is a protected macOS system directory. Run ./build_it install for /usr/local/bin, or set PREFIX to another directory.",
					clean,
				)
				os.exit(1)
			}
		}
	}

	bld.go_rebuild_urself("build", "bld", "build/markdown")

	target := "build"
	if len(os.args) > 1 {
		target = os.args[1]
	}

	switch target {
	case "build", "debug", "test", "integration", "check", "install", "dev", "release":
		warn_if_odin_unpinned()
	}

	switch target {
	case "build":
		do_build(build_target_arg())
	case "debug":
		do_debug()
	case "test":
		do_test()
	case "integration":
		if !run_integration_tests() {
			os.exit(1)
		}
	case "check":
		do_check()
	case "clean":
		do_clean()
	case "install":
		do_install()
	case "dev":
		do_dev()
	case "release":
		do_release()
	case "docs":
		sync_docs_version()
	case "help":
		do_help()
	case:
		bld.log_error("Unknown target: %s", target)
		do_help()
		os.exit(1)
	}
}

// The Odin compiler wayu is built and released with (CI + release builds):
// `<version>:<commit>` of odin-lang/Odin master, for example
// dev-2026-11:b5370a9bb8939e1618ee87e46edb88004d71fd2b.
ODIN_PIN_FILE :: ".github/odin-release"

compiler_version: string

// Warn (never fail) when the local `odin` isn't the pinned compiler.
warn_if_odin_unpinned :: proc() {
	data, err := os.read_entire_file_from_path(ODIN_PIN_FILE, context.temp_allocator)
	if err != nil {
		return
	}
	pin := strings.trim_space(string(data))
	if pin == "" {
		return
	}

	cmd := bld.cmd_create(context.temp_allocator)
	bld.cmd_append(&cmd, "odin", "version")
	out, ok := bld.cmd_run_capture(&cmd, context.temp_allocator)
	if !ok {
		return
	}
	have := strings.trim_space(string(out))
	compiler_version = strings.clone(have)
	if odin_matches_pin(have, pin) {
		return
	}
	bld.log_warn("Odin is '%s' but wayu pins %s (see %s).", have, pin, ODIN_PIN_FILE)
	bld.log_warn(
		"Build that commit of https://github.com/odin-lang/Odin (README.md, \"From source\").",
	)
}

// `have` is what `odin version` prints: it ends in `<version>:<commit>` with
// the commit abbreviated (7 characters or more, depending on the checkout).
// `pin` is `<version>:<full commit>`.
odin_matches_pin :: proc(have, pin: string) -> bool {
	fields := strings.fields(have, context.temp_allocator)
	if len(fields) == 0 {
		return false
	}

	version, _, short := strings.partition(fields[len(fields) - 1], ":")
	pin_version, _, pin_commit := strings.partition(pin, ":")
	return version == pin_version && len(short) >= 7 && strings.has_prefix(pin_commit, short)
}

// bump.yml's "Install git-cliff" step pins CLIFF_VERSION; a local release
// must use the same git-cliff, or the version bump and CHANGELOG can differ
// from what CI would produce.
CLIFF_PIN_FILE :: ".github/workflows/bump.yml"

// Exit unless `git-cliff --version` is the version bump.yml pins.
require_pinned_git_cliff :: proc() {
	data, err := os.read_entire_file_from_path(CLIFF_PIN_FILE, context.temp_allocator)
	if err != nil {
		bld.log_error("Cannot read %s for the pinned git-cliff version", CLIFF_PIN_FILE)
		os.exit(1)
	}
	pin := ""
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		l := strings.trim_space(line)
		if strings.has_prefix(l, "CLIFF_VERSION:") {
			pin = strings.trim_space(l[len("CLIFF_VERSION:"):])
			break
		}
	}
	if pin == "" {
		bld.log_error("No CLIFF_VERSION in %s", CLIFF_PIN_FILE)
		os.exit(1)
	}

	cmd := bld.cmd_create(context.temp_allocator)
	bld.cmd_append(&cmd, "git-cliff", "--version")
	out, ok := bld.cmd_run_capture(&cmd, context.temp_allocator)
	have := strings.trim_space(string(out))
	if !ok || have != fmt.tprintf("git-cliff %s", pin) {
		bld.log_error(
			"git-cliff is '%s' but releases use git-cliff %s (CLIFF_VERSION in %s)",
			have,
			pin,
			CLIFF_PIN_FILE,
		)
		bld.log_error("Install it from https://github.com/orhun/git-cliff/releases/tag/v%s", pin)
		os.exit(1)
	}
}

// The oldest macOS the binaries run on (LC_BUILD_VERSION minos). Without
// -minimum-os-version Odin stamps the build host's version, so a release
// built on a new runner refused to start on older macOS. CI checks the
// released binary against this file (.github/scripts/check-macos-minos.sh).
MACOS_MIN_VERSION_FILE :: ".github/macos-minimum-version"

// Extra compiler flags when the binary is for macOS (the host's OS, or
// `target` when cross-compiling): -minimum-os-version, and -dead_strip_dylibs.
// core:crypto imports core:sys/info, which links Foundation.framework to read
// the OS version; wayu never asks for it, but loading Foundation and the
// Objective-C runtime at every launch cost about 3.5 ms (8.3 ms to start
// `wayu -v` instead of 4.9 ms) and 3 MiB. The linker drops a library none of
// whose symbols are used.
platform_flags :: proc(target := "") -> []string {
	for_macos := strings.has_prefix(target, "darwin_") if len(target) > 0 else ODIN_OS == .Darwin
	if !for_macos {
		return nil
	}
	data, err := os.read_entire_file_from_path(MACOS_MIN_VERSION_FILE, context.temp_allocator)
	version := strings.trim_space(string(data))
	if err != nil || version == "" {
		bld.log_error("Cannot read the macOS minimum version from %s", MACOS_MIN_VERSION_FILE)
		os.exit(1)
	}
	flags := make([]string, 2, context.temp_allocator)
	flags[0] = fmt.tprintf("-minimum-os-version:%s", version)
	flags[1] = "-extra-linker-flags:-Wl,-dead_strip_dylibs"
	return flags
}

// Odin targets `./build_it build --target=<t>` accepts: the release
// platforms. The macOS x86_64 release is cross-compiled on an arm64 Mac
// (Odin ships no macOS x86_64 toolchain for the pinned release).
BUILD_TARGETS :: [?]string{"darwin_arm64", "darwin_amd64", "linux_amd64", "linux_arm64"}

// `./build_it build [--target=<odin target>]`: "" builds for the host.
build_target_arg :: proc() -> string {
	target := ""
	for i := 2; i < len(os.args); i += 1 {
		arg := os.args[i]
		if !strings.has_prefix(arg, "--target=") {
			bld.log_error(
				"Unknown build option '%s' (usage: ./build_it build [--target=<odin target>])",
				arg,
			)
			os.exit(1)
		}
		target = arg[len("--target="):]
	}
	if target == "" {
		return ""
	}
	targets := BUILD_TARGETS
	for t in targets {
		if t == target {
			return target
		}
	}
	bld.log_error("Unknown build target '%s' (one of: %v)", target, targets)
	os.exit(1)
}

// The source package is flat and embeds highlight.zsh alongside its Odin files.
build_inputs :: proc(config: bld.Build_Config) -> string {
	paths, err := os.glob("src/*.odin", context.temp_allocator)
	if err != nil || len(paths) == 0 {
		bld.log_error("Cannot enumerate Wayu source files")
		os.exit(1)
	}
	slice.sort(paths)
	inputs := strings.builder_make(context.temp_allocator)
	fmt.sbprintln(
		&inputs,
		compiler_version,
		ODIN_OS,
		ODIN_ARCH,
		config.target,
		config.opt,
		config.debug,
		config.extra_flags,
	)
	for env in ([]string{"ODIN_ROOT", "SDKROOT", "MACOSX_DEPLOYMENT_TARGET"}) {
		fmt.sbprintln(&inputs, env, os.get_env(env, context.temp_allocator))
	}

	files := make([dynamic]string, context.temp_allocator)
	append(&files, ..paths)
	append(&files, "src/highlight.zsh", "build/build.odin", "bld/odin.odin", ODIN_PIN_FILE)
	for path in files {
		data, read_err := os.read_entire_file_from_path(path, context.temp_allocator)
		if read_err != nil {
			bld.log_error("Cannot read build input %s: %v", path, read_err)
			os.exit(1)
		}

		fmt.sbprintfln(&inputs, "%s %x", path, hash.fnv64a(data))
	}

	return fmt.tprintf("%x", hash.fnv64a(transmute([]byte)strings.to_string(inputs)))
}

// Verify both the inputs and the actual executable: host and cross builds
// share bin/wayu, and an interrupted build can leave an old stamp behind.
build_stamp :: proc(path, inputs: string) -> string {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil || len(data) == 0 {
		return ""
	}
	return fmt.tprintf("%s %x\n", inputs, hash.fnv64a(data))
}

build_binary :: proc(config: bld.Build_Config, install_to := "") {
	bld.mkdir_if_not_exists(BIN_DIR)
	lock, err := os.open(fmt.tprintf("%s.lock", config.out), {.Read, .Write, .Create})
	if err != nil {
		bld.log_error("Cannot open build lock: %v", err)
		os.exit(1)
	}
	defer os.close(lock)

	for posix.lockf(posix.FD(os.fd(lock)), .LOCK, 0) != .OK {
		if posix.errno() != .EINTR {
			bld.log_error("Cannot lock %s", config.out)
			os.exit(1)
		}
	}

	inputs := build_inputs(config)
	stamp_path := fmt.tprintf("%s.build-id", config.out)
	saved, read_err := os.read_entire_file_from_path(stamp_path, context.temp_allocator)
	if compiler_version != "" &&
	   read_err == nil &&
	   len(saved) > 0 &&
	   string(saved) == build_stamp(config.out, inputs) {
		bld.log_info("%s is up to date", config.out)
	} else {
		if !bld.build(config) {
			bld.log_error("Build failed")
			os.exit(1)
		}
		stamp := build_stamp(config.out, inputs)
		if stamp == "" || os.write_entire_file(stamp_path, transmute([]byte)stamp) != nil {
			bld.log_error("Cannot record build of %s", config.out)
			os.exit(1)
		}
		bld.log_info("Built %s", config.out)
	}

	if install_to != "" {
		install_binary(install_to)
	}
}

do_build :: proc(target := "", install_to := "") {
	build_binary(
		{
			package_path = SRC_DIR,
			out = bin_path(),
			opt = .Speed,
			target = target,
			extra_flags = platform_flags(target),
		},
		install_to,
	)
}

do_debug :: proc() {
	build_binary(
		{package_path = SRC_DIR, out = debug_path(), debug = true, extra_flags = platform_flags()},
	)
}

do_test :: proc() {
	// `./build_it test NAME[,NAME...]` runs only those tests
	// (package-qualified names, e.g. test_wayu.test_path_add).
	names := os.args[2] if len(os.args) > 2 else ""
	if names != "" && !test_names_exist(TEST_DIR, names) {
		os.exit(1)
	}

	if !run_unit_tests(names) {
		bld.log_error("Tests failed")
		os.exit(1)
	}
	bld.log_info("All tests passed")
}

// The selectors in `names` (comma-separated `package.name` or bare `name`, as
// core:testing reads ODIN_TEST_NAMES) that match no test declared in `dir`.
// The test runner only warns about those and exits 0 having skipped them.
unknown_test_names :: proc(dir, names: string) -> []string {
	declared := make(map[string]bool, allocator = context.temp_allocator)
	files, glob_err := os.glob(fmt.tprintf("%s/*.odin", dir), context.temp_allocator)
	if glob_err != nil {
		bld.log_error("Cannot enumerate tests in %s: %v", dir, glob_err)
	}

	for file in files {
		data, read_err := os.read_entire_file_from_path(file, context.temp_allocator)
		if read_err != nil {
			bld.log_error("Cannot read %s: %v", file, read_err)
			continue
		}

		pkg := ""
		is_test := false
		text := string(data)
		for line in strings.split_lines_iterator(&text) {
			trimmed := strings.trim_space(line)
			if pkg == "" && strings.has_prefix(trimmed, "package ") {
				pkg = strings.trim_space(trimmed[len("package "):])
			} else if trimmed == "@(test)" {
				is_test = true
			} else if is_test && trimmed != "" {
				is_test = false
				end := strings.index(trimmed, "::")
				if end < 0 {
					continue
				}

				name := strings.trim_space(trimmed[:end])
				declared[name] = true
				declared[fmt.tprintf("%s.%s", pkg, name)] = true
			}
		}
	}

	unknown := make([dynamic]string, context.temp_allocator)
	for selector in strings.split(names, ",", context.temp_allocator) {
		if selector not_in declared {
			append(&unknown, selector)
		}
	}

	return unknown[:]
}

// Log every selector that matches no test; true when all of them match.
test_names_exist :: proc(dir, names: string) -> bool {
	unknown := unknown_test_names(dir, names)
	for selector in unknown {
		bld.log_error("No test named \"%s\" in %s", selector, dir)
	}

	return len(unknown) == 0
}

// The time limit for a test command: `default_limit`, unless
// WAYU_TEST_TIME_LIMIT gives a number of seconds. Exits on a bad value.
test_time_limit :: proc(default_limit: time.Duration) -> time.Duration {
	value, supplied := os.lookup_env("WAYU_TEST_TIME_LIMIT", context.temp_allocator)
	if !supplied {
		return default_limit
	}

	seconds, ok := strconv.parse_int(value, 10)
	if !ok || seconds <= 0 || seconds > int(max(time.Duration) / time.Second) {
		bld.log_error("WAYU_TEST_TIME_LIMIT must be a whole number of seconds above zero")
		os.exit(1)
	}

	return time.Duration(seconds) * time.Second
}

run_integration_tests :: proc() -> bool {
	// Read first: a bad WAYU_TEST_TIME_LIMIT must stop the run before it builds.
	odin_limit := test_time_limit(INTEGRATION_TESTS_TIME_LIMIT)
	ruby_limit := test_time_limit(RUBY_SUITE_TIME_LIMIT)

	if len(os.args) > 2 && !test_names_exist(INTEGRATION_TEST_DIR, os.args[2]) {
		return false
	}

	if _, supplied := os.lookup_env("WAYU_BIN", context.temp_allocator); !supplied {
		do_build()
	}
	dir, ok := make_private_tmp_dir("wayu_integration_*")
	if !ok {
		return false
	}
	defer remove_private_tmp_dir(dir)
	defines := make([dynamic]bld.Define, context.temp_allocator)
	append(
		&defines,
		bld.Define{name = "ODIN_TEST_THREADS", value = "1"},
		bld.Define{name = "ODIN_TEST_FAIL_ON_BAD_MEMORY", value = "true"},
	)
	if len(os.args) > 2 {
		append(&defines, bld.Define{name = "ODIN_TEST_NAMES", value = os.args[2]})
	}
	passed := bld.test(
		{
			package_path = INTEGRATION_TEST_DIR,
			out = fmt.tprintf("%s/integration", dir),
			defines = defines[:],
			ignore_unused_defineables = true,
		},
		{timeout = odin_limit},
	)
	if len(os.args) > 2 {
		return passed
	}

	// Keep unported suites in the same local and CI gate during migration.
	suites, err := os.glob("tests/integration/test_*.rb", context.temp_allocator)
	if err != nil {
		bld.log_error("Cannot enumerate integration suites: %v", err); return false
	}
	for suite in suites {
		if strings.has_suffix(suite, "/test_helper.rb") {
			continue
		}
		cmd := bld.cmd_create(context.temp_allocator)
		bld.cmd_append(&cmd, "ruby", suite)
		if !bld.cmd_run(&cmd, {timeout = ruby_limit}) {
			passed = false
		}
	}
	return passed
}

// Run the unit tests with HOME sandboxed, then restore HOME and remove the
// sandbox before returning. Returns instead of exiting so the restore and
// cleanup always run; do_release runs git afterwards and needs the real HOME
// for ~/.gitconfig (identity, commit signing, credential helper).
run_unit_tests :: proc(names := "") -> bool {
	// Read first: a bad value must not leave a sandbox behind.
	time_limit := test_time_limit(UNIT_TESTS_TIME_LIMIT)
	bld.log_info("Running unit tests...")
	bld.mkdir_if_not_exists(BIN_DIR)
	// Sandbox HOME so no test can ever write into the real ~/.config/wayu
	// (several tests swap the global config dir; a missed restore used to
	// leak fixture plugins into the user's plugins.json).
	test_home, home_ok := make_private_tmp_dir("wayu_unit_home_*")
	if !home_ok {
		return false
	}
	real_home, had_home := os.lookup_env("HOME", context.temp_allocator)
	os.set_env("HOME", test_home)
	// Drop the caller's directory and shell-history overrides: a test must not
	// read the developer's real dirs, history or Atuin database.
	isolated_env := [?]string {
		"WAYU_CONFIG_DIR",
		"WAYU_DATA_DIR",
		"XDG_CONFIG_HOME",
		"XDG_DATA_HOME",
		"XDG_CACHE_HOME",
		"XDG_STATE_HOME",
		"ZDOTDIR",
		"HISTFILE",
		"ATUIN_SESSION",
	}
	saved_env: [len(isolated_env)]string
	had_env: [len(isolated_env)]bool
	for key, i in isolated_env {
		saved_env[i], had_env[i] = os.lookup_env(key, context.temp_allocator)
		os.unset_env(key)
	}
	// Tests put scratch files under this per-run root (tests/unit/test_tmp.odin),
	// removed with the sandbox: concurrent runs never share a /tmp path.
	os.set_env("WAYU_TEST_TMPDIR", fmt.tprintf("%s/tmp", test_home))
	defer {
		if had_home {
			os.set_env("HOME", real_home)
		} else {
			os.unset_env("HOME")
		}
		os.unset_env("WAYU_TEST_TMPDIR")
		for key, i in isolated_env {
			if had_env[i] {
				os.set_env(key, saved_env[i])
			}
		}
		remove_private_tmp_dir(test_home)
	}
	// The test runner reports progress, per-test logs, leaks and the names of
	// failed tests on stderr, which is passed through. The tested code's own
	// stdout (CLI output, TUI escape sequences — some query the terminal and
	// would inject replies into its input) goes to a log, shown on failure.
	stdout_log := fmt.tprintf("%s/unit-tests.stdout.log", test_home)
	defines := make([dynamic]bld.Define, context.temp_allocator)
	append(&defines, bld.Define{name = "ODIN_TEST_THREADS", value = "1"})
	// A leak or bad free (tracking allocator, on by default) fails the
	// test instead of only printing a warning.
	append(&defines, bld.Define{name = "ODIN_TEST_FAIL_ON_BAD_MEMORY", value = "true"})
	if len(names) > 0 {
		append(&defines, bld.Define{name = "ODIN_TEST_NAMES", value = names})
	}
	ok := bld.test(
	{
		package_path              = TEST_DIR,
		// Per-run binary: odin test otherwise writes ./unit in the cwd, which
		// concurrent runs in one checkout would overwrite mid-run.
		out                       = fmt.tprintf("%s/wayu_unit_tests", test_home),
		file_mode                 = true,
		opt                       = .Speed,
		defines                   = defines[:],
		ignore_unused_defineables = true,
	},
	{stdout_path = stdout_log, timeout = time_limit},
	)
	if !ok {
		show_test_stdout(stdout_log)
	}
	return ok
}

// A fresh private scratch dir: mkdtemp under $TMPDIR (else /tmp), then 0700.
// Never a fixed, guessable /tmp name: another local user could create it
// first (or a symlink in its place) and have our writes, or the cleanup's
// remove_all, land on files they choose. Logs and returns false on failure.
make_private_tmp_dir :: proc(pattern: string) -> (string, bool) {
	dir, err := os.make_directory_temp("", pattern, context.temp_allocator)
	if err != nil {
		bld.log_error("Cannot create a private temp dir (%s): %v", pattern, err)
		return "", false
	}
	if os.chmod(dir, os.Permissions{.Read_User, .Write_User, .Execute_User}) != nil {
		bld.log_error("Cannot make %s private", dir)
		remove_private_tmp_dir(dir)
		return "", false
	}
	return dir, true
}

// Remove a dir made by make_private_tmp_dir, only while it is still a plain
// directory: remove_all follows a symlink at the top, so a path swapped for a
// link is left alone.
remove_private_tmp_dir :: proc(dir: string) {
	fi, err := os.lstat(dir, context.temp_allocator)
	if err != nil {
		return
	}
	if fi.type != .Directory {
		bld.log_error("Not removing %s: no longer a plain directory", dir)
		return
	}
	os.remove_all(dir)
}

// On failure: keep the tested code's stdout as bin/unit-tests.stdout.log
// (the sandbox is removed) and print its tail.
show_test_stdout :: proc(stdout_log: string) {
	TAIL_LINES :: 40
	kept := fmt.tprintf("%s/unit-tests.stdout.log", BIN_DIR)
	data, err := os.read_entire_file_from_path(stdout_log, context.temp_allocator)
	if err != nil || len(data) == 0 {
		return
	}
	_ = os.write_entire_file(kept, data)
	lines := strings.split_lines(strings.trim_right(string(data), "\n"), context.temp_allocator)
	from := max(0, len(lines) - TAIL_LINES)
	fmt.eprintfln("---- last %d lines of test stdout (full log: %s) ----", len(lines) - from, kept)
	for line in lines[from:] {
		// Show escape sequences instead of sending them: some (cursor
		// position queries) make the terminal type a reply into its input.
		safe, _ := strings.replace_all(line, "\x1b", "^[", context.temp_allocator)
		fmt.eprintln(safe)
	}
	fmt.eprintln("---- end of test stdout ----")
}

// Run `git <args>`; true on exit status 0.
git_ok :: proc(args: ..string) -> bool {
	cmd := bld.cmd_create(context.temp_allocator)
	bld.cmd_append(&cmd, "git")
	bld.cmd_append(&cmd, ..args)
	return bld.cmd_run(&cmd)
}

// Run `git <args>`; abort the release naming `what` on failure.
git_must :: proc(what: string, args: ..string) {
	if !git_ok(..args) {
		bld.log_error("%s failed — aborting release", what)
		os.exit(1)
	}
}

// Run `git <args>` and return its trimmed stdout.
git_output :: proc(args: ..string) -> (out: string, ok: bool) {
	tmp_dir, dir_ok := make_private_tmp_dir("wayu_build_git_*")
	if !dir_ok {
		return "", false
	}
	defer remove_private_tmp_dir(tmp_dir)
	tmp := fmt.tprintf("%s/out", tmp_dir)
	cmd := bld.cmd_create(context.temp_allocator)
	bld.cmd_append(&cmd, "git")
	bld.cmd_append(&cmd, ..args)
	if !bld.cmd_run(&cmd, {stdout_path = tmp}) {
		return "", false
	}
	data, err := os.read_entire_file_from_path(tmp, context.temp_allocator)
	if err != nil {
		return "", false
	}
	return strings.trim_space(string(data)), true
}

do_check :: proc() {
	bld.log_info("Checking code...")
	ok := bld.check({package_path = SRC_DIR, vet = {.Unused_Procedures}, vet_packages = {"wayu"}})
	if !ok {
		bld.log_error("Check failed")
		os.exit(1)
	}
	bld.log_info("Check passed")
}

do_clean :: proc() {
	bld.log_info("Cleaning build artifacts...")
	bld.remove_all(BIN_DIR)
	bld.mkdir_if_not_exists(BIN_DIR)
	bld.log_info("Clean complete")
}

DEFAULT_INSTALL_DIR :: "/usr/local/bin"

// Install directory: $PREFIX/bin when PREFIX is set, else /usr/local/bin,
// where a login shell can name it (/etc/shells) for every user. It is
// root-owned on many Macs: install_binary then copies through sudo, and the
// build and `wayu init` still run as the user (never `sudo ./build_it`).
install_dir :: proc() -> (dir: string, ok: bool) {
	if prefix, found := os.lookup_env("PREFIX", context.temp_allocator); found && len(prefix) > 0 {
		return fmt.tprintf("%s/bin", strings.trim_right(prefix, "/")), true
	}
	return DEFAULT_INSTALL_DIR, true
}

// Before 10.0 the default was ~/.local/bin. A wayu left there would shadow
// the new install on PATH (two copies: the shell runs one, upgrades replace
// the other), so a default install replaces it with a symlink to the new
// one, saying so. A link rather than a removal: shells started before the
// upgrade call that path directly (_WAYU_BIN) and must keep working.
remove_previous_default_install :: proc(install_path: string) {
	home, found := os.lookup_env("HOME", context.temp_allocator)
	if !found || len(home) == 0 {
		return
	}

	old := fmt.tprintf("%s/.local/bin/%s", home, BINARY_NAME)
	if old == install_path {
		return
	}

	fi, stat_err := os.lstat(old, context.temp_allocator)
	if stat_err != nil || fi.type != .Regular {
		return
	}

	version := bld.cmd_create(context.temp_allocator)
	bld.cmd_append(&version, old, "--version")
	out, ok := bld.cmd_run_capture(&version, context.temp_allocator)
	if !ok || !strings.has_prefix(string(out), "wayu v") {
		return
	}

	// Link next to it, then rename over it: the old path never goes missing.
	tmp_link := fmt.tprintf("%s.link-%d", old, os.get_pid())
	if err := os.symlink(install_path, tmp_link); err != nil {
		bld.log_warn(
			"Could not link the previous install %s to %s: %v; delete it so it does not shadow %s",
			old,
			install_path,
			err,
			install_path,
		)
		return
	}

	if err := os.rename(tmp_link, old); err != nil {
		os.remove(tmp_link)
		bld.log_warn(
			"Could not replace the previous install %s: %v; delete it so it does not shadow %s",
			old,
			err,
			install_path,
		)
		return
	}

	bld.log_info(
		"Replaced the previous install %s with a link to %s (the default is now %s)",
		old,
		install_path,
		DEFAULT_INSTALL_DIR,
	)
}

// A wayu installed by Homebrew: <prefix>/bin/wayu is a symlink into
// <prefix>/Cellar/wayu/. Returns the link path, "" when there is none.
homebrew_wayu :: proc() -> string {
	prefixes := make([dynamic]string, context.temp_allocator)
	if p, found := os.lookup_env("HOMEBREW_PREFIX", context.temp_allocator); found && len(p) > 0 {
		append(&prefixes, p)
	}
	append(&prefixes, "/opt/homebrew", "/usr/local", "/home/linuxbrew/.linuxbrew")
	for prefix in prefixes {
		link := fmt.tprintf("%s/bin/%s", prefix, BINARY_NAME)
		target, err := os.read_link(link, context.temp_allocator)
		if err == nil && strings.contains(target, "Cellar/wayu/") {
			return link
		}
	}
	return ""
}

// The first executable `wayu` on $PATH ("" when none).
wayu_on_path :: proc() -> string {
	path_env, _ := os.lookup_env("PATH", context.temp_allocator)
	for dir in strings.split(path_env, ":", context.temp_allocator) {
		if len(dir) == 0 {
			continue
		}
		candidate := fmt.tprintf("%s/%s", strings.trim_right(dir, "/"), BINARY_NAME)
		if fi, err := os.stat(candidate, context.temp_allocator);
		   err == nil && fi.type != .Directory {
			return candidate
		}
	}
	return ""
}

// install [--force]: build, copy to install_dir() via temp file + rename
// (never rewrite a signed binary in place: macOS kills it on next exec),
// then initialize a supported host shell. Refuses while Homebrew manages a wayu unless --force.
do_install :: proc() {
	force := false
	for i := 2; i < len(os.args); i += 1 {
		switch os.args[i] {
		case "--force":
			force = true
		case:
			bld.log_error(
				"Unknown install option '%s' (usage: ./build_it install [--force])",
				os.args[i],
			)
			os.exit(1)
		}
	}

	dir, _ := install_dir()
	install_path := fmt.tprintf("%s/%s", dir, BINARY_NAME)

	if brew := homebrew_wayu(); len(brew) > 0 && !force {
		bld.log_error("wayu is installed by Homebrew (%s).", brew)
		bld.log_error("A second, dev-built wayu would fight it for PATH precedence and")
		bld.log_error("Homebrew upgrades would not touch it. Either:")
		bld.log_error("  brew uninstall wayu && ./build_it install")
		bld.log_error("  ./build_it install --force     # install to %s anyway", install_path)
		bld.log_error("  ./build_it && ./bin/wayu ...   # or just run the build in place")
		os.exit(1)
	}

	do_build(install_to = install_path)
	if os.get_env("PREFIX", context.temp_allocator) == "" {
		remove_previous_default_install(install_path)
	}

	login_shell := os.get_env("SHELL", context.temp_allocator)
	if login_shell == "" {
		login_shell = os.get_env("0", context.temp_allocator)
	}

	name := login_shell[strings.last_index_byte(login_shell, '/') + 1:]
	if strings.equal_fold(name, "bash") ||
	   strings.equal_fold(name, "zsh") ||
	   strings.equal_fold(name, "fish") {
		bld.log_info("Running %s init...", BINARY_NAME)
		init_cmd := bld.cmd_create(context.temp_allocator)
		bld.cmd_append(&init_cmd, install_path, "init")
		if !bld.cmd_run(&init_cmd) {
			bld.log_error("Installed %s, but shell initialization failed", install_path)
			os.exit(1)
		}
	}

	bld.log_info("Installed %s", install_path)
	// Say so when a shell would not run what was just installed.
	if found := wayu_on_path(); found == "" {
		bld.log_warn("%s is not on your PATH; add it to use the installed wayu", dir)
	} else if found != install_path && resolved_path(found) != resolved_path(install_path) {
		bld.log_warn(
			"`wayu` on your PATH is %s, which shadows %s; put %s earlier in PATH",
			found,
			install_path,
			dir,
		)
	}
}

// Run `sudo args...` and wait for it. Not bld.cmd_run: on macOS
// os.process_wait first reads the child's rusage, which a setuid child
// (sudo) refuses with EPERM, so a successful copy would look failed.
run_sudo :: proc(args: ..string) -> bool {
	bld.log_info("CMD: sudo %s", strings.join(args, " ", context.temp_allocator))
	argv := make([dynamic]cstring, context.temp_allocator)
	append(&argv, "sudo")
	for arg in args {
		append(&argv, strings.clone_to_cstring(arg, context.temp_allocator))
	}

	append(&argv, nil)
	pid := posix.fork()
	if pid == 0 {
		posix.execvp("sudo", raw_data(argv))
		posix._exit(127)
	}

	if pid < 0 {
		return false
	}

	status: c.int
	for posix.waitpid(pid, &status, {}) < 0 {
		if posix.errno() != .EINTR {
			return false
		}
	}

	return posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0
}

// `path` with symlinks resolved (itself when it cannot be resolved).
resolved_path :: proc(path: string) -> string {
	buf: [posix.PATH_MAX]byte
	if posix.realpath(strings.clone_to_cstring(path, context.temp_allocator), raw_data(buf[:])) ==
	   nil {
		return path
	}

	return strings.clone_from_cstring(cstring(raw_data(buf[:])), context.temp_allocator)
}

install_binary :: proc(install_path: string) {
	dir := filepath.dir(install_path)
	if !os.is_dir(dir) {
		if err := os.make_directory_all(dir); err != nil && !is_permission_error(err) {
			bld.log_error("Cannot create %s: %v", dir, err)
			os.exit(1)
		}
	}

	// A root-owned directory (/usr/local/bin on many Macs): only the copy runs
	// as root. As below, copy to a temp file in the same directory and rename
	// it over the old binary, so the path is never missing (it may be the
	// login shell) and a running or signed binary gets a new inode.
	if !os.is_dir(dir) ||
	   posix.access(strings.clone_to_cstring(dir, context.temp_allocator), {.W_OK}) != .OK {
		bld.log_info("Installing to %s with sudo (%s is not writable)...", install_path, dir)
		tmp := fmt.tprintf("%s/.%s.install-%d", dir, BINARY_NAME, os.get_pid())
		if (!os.is_dir(dir) && !run_sudo("mkdir", "-p", dir)) ||
		   !run_sudo("install", "-m", "755", bin_path(), tmp) ||
		   !run_sudo("mv", "-f", tmp, install_path) {
			_ = run_sudo("rm", "-f", tmp)
			bld.log_error(
				"Failed to install %s through sudo (set PREFIX to a directory you own instead)",
				install_path,
			)
			os.exit(1)
		}

		return
	}

	bld.log_info("Installing to %s...", install_path)
	tmp_path := fmt.tprintf("%s/.%s.install-%d", dir, BINARY_NAME, os.get_pid())
	if !bld.copy_file(bin_path(), tmp_path) {
		os.remove(tmp_path)
		bld.log_error(
			"Failed to copy the binary into %s (permissions? set PREFIX to another directory)",
			dir,
		)
		os.exit(1)
	}
	// copy_file doesn't preserve permissions; 0755 before it becomes visible.
	if err := os.chmod(tmp_path, os.perm_number(0o755)); err != nil {
		os.remove(tmp_path)
		bld.log_error("Failed to make %s executable: %v", tmp_path, err)
		os.exit(1)
	}
	// rename() replaces the old binary atomically (new inode).
	if err := os.rename(tmp_path, install_path); err != nil {
		os.remove(tmp_path)
		bld.log_error("Failed to install %s: %v", install_path, err)
		os.exit(1)
	}
}

is_permission_error :: proc(err: os.Error) -> bool {
	#partial switch e in err {
	case io.Error:
		return e == .Permission_Denied
	case os.Platform_Error:
		errno := posix.Errno(e)
		return errno == .EACCES || errno == .EPERM || errno == .EROFS
	}
	return false
}

do_dev :: proc() {
	do_debug()

	bld.log_info("Running %s...", debug_path())

	// Run the already-built debug binary instead of recompiling.
	// Pass remaining args (os.args[2:]) directly — no dynamic array needed.
	cmd := bld.cmd_create(context.temp_allocator)
	bld.cmd_append(&cmd, debug_path())
	for i := 2; i < len(os.args); i += 1 {
		bld.cmd_append(&cmd, os.args[i])
	}
	if !bld.cmd_run(&cmd) {
		os.exit(1)
	}
}

do_release :: proc() {
	version: string

	// Check if git-cliff is available
	cliff_check := bld.cmd_create(context.temp_allocator)
	bld.cmd_append(&cliff_check, "which", "git-cliff")
	cliff_available := bld.cmd_run(&cliff_check)
	if cliff_available {
		require_pinned_git_cliff()
	}

	if len(os.args) >= 3 {
		// Version provided explicitly
		version = os.args[2]
		// Validate format: must start with 'v' followed by digits/dots
		if len(version) < 2 || version[0] != 'v' {
			bld.log_error("Version must start with 'v' (e.g. v3.2.0), got: %s", version)
			os.exit(1)
		}
	} else {
		// Auto-detect next version via git-cliff --bumped-version
		if !cliff_available {
			bld.log_error(
				"git-cliff not found — either install it (cargo install git-cliff) or provide an explicit version: ./build_it release <version>",
			)
			os.exit(1)
		}
		bld.log_info("Auto-detecting next version with git-cliff...")
		tmp_dir, dir_ok := make_private_tmp_dir("wayu_next_version_*")
		if !dir_ok {
			os.exit(1)
		}
		defer remove_private_tmp_dir(tmp_dir)
		tmp_file := fmt.tprintf("%s/version", tmp_dir)
		bump_cmd := bld.cmd_create(context.temp_allocator)
		bld.cmd_append(&bump_cmd, "git-cliff", "--bumped-version")
		if !bld.cmd_run(&bump_cmd, {stdout_path = tmp_file}) {
			bld.log_error("git-cliff --bumped-version failed")
			os.exit(1)
		}
		raw, read_err := os.read_entire_file_from_path(tmp_file, context.allocator)
		if read_err != nil {
			bld.log_error("Failed to read version from %s", tmp_file)
			os.exit(1)
		}
		version = strings.trim_space(string(raw))
		if len(version) < 2 || version[0] != 'v' {
			bld.log_error("git-cliff returned unexpected version: %s", version)
			os.exit(1)
		}
		bld.log_info("Auto-detected next version: %s", version)
	}

	bld.log_info("Releasing %s...", version)

	// 1. Preflight — everything checkable before touching any file.
	bld.log_info("Checking working tree is clean...")
	if !git_ok("diff", "--exit-code") {
		bld.log_error("Working tree has unstaged changes — commit or stash before releasing")
		os.exit(1)
	}
	if !git_ok("diff", "--cached", "--exit-code") {
		bld.log_error("Working tree has staged changes — commit before releasing")
		os.exit(1)
	}
	branch, branch_ok := git_output("rev-parse", "--abbrev-ref", "HEAD")
	if !branch_ok || branch != "main" {
		bld.log_error("Releases are cut from main (current branch: %s)", branch)
		os.exit(1)
	}
	git_must("git fetch origin", "fetch", "--tags", "origin", "main")
	if !git_ok("merge-base", "--is-ancestor", "origin/main", "HEAD") {
		bld.log_error("Local main is behind or diverged from origin/main — pull/rebase first")
		os.exit(1)
	}
	if git_ok("rev-parse", "-q", "--verify", fmt.tprintf("refs/tags/%s", version)) {
		bld.log_error("Tag %s already exists", version)
		os.exit(1)
	}

	// 2. Run tests — abort if any fail.
	home_before, _ := os.lookup_env("HOME", context.temp_allocator)
	if !run_unit_tests() {
		bld.log_error("Tests failed — aborting release")
		os.exit(1)
	}
	// The git commands below must see the real HOME (identity, signing, credentials).
	home_after, _ := os.lookup_env("HOME", context.temp_allocator)
	if home_after != home_before {
		bld.log_error(
			"HOME not restored after tests (%s, expected %s) — aborting release",
			home_after,
			home_before,
		)
		os.exit(1)
	}

	// 3. Generate CHANGELOG and update VERSION in src/main.odin
	if !cliff_available {
		bld.log_error(
			"git-cliff not found — cannot generate CHANGELOG (install: cargo install git-cliff)",
		)
		os.exit(1)
	}

	// 3a. Generate CHANGELOG with git-cliff
	bld.log_info("Generating CHANGELOG with git-cliff...")
	cliff_cmd := bld.cmd_create(context.temp_allocator)
	bld.cmd_append(&cliff_cmd, "git-cliff", "--tag", version, "-o", "CHANGELOG.md")
	if !bld.cmd_run(&cliff_cmd) {
		bld.log_error("git-cliff failed")
		os.exit(1)
	}

	// 3a'. Name docs/UPGRADING.md's "## Unreleased" section after the version
	//      (the release notes take their upgrade notes from it), like bump.yml.
	upgrading_cmd := bld.cmd_create(context.temp_allocator)
	bld.cmd_append(&upgrading_cmd, ".github/scripts/upgrading-version.sh", version)
	if !bld.cmd_run(&upgrading_cmd) {
		bld.log_error("upgrading-version.sh failed")
		os.exit(1)
	}

	// 3b. Update VERSION in src/main.odin
	bld.log_info("Updating VERSION in src/main.odin...")
	main_odin_path := "src/main.odin"
	main_odin_data, read_err := os.read_entire_file_from_path(main_odin_path, context.allocator)
	if read_err != nil {
		bld.log_error("Failed to read %s", main_odin_path)
		os.exit(1)
	}
	main_odin_src := string(main_odin_data)

	// Strip leading 'v' to get bare version number (e.g. "3.2.0")
	version_bare := version[1:]

	// Find and replace the existing VERSION line
	// Pattern: VERSION :: "X.Y.Z" — we replace everything between the quotes
	old_prefix := `VERSION :: "`
	start_idx := strings.index(main_odin_src, old_prefix)
	if start_idx == -1 {
		bld.log_error("Could not find VERSION :: line in %s", main_odin_path)
		os.exit(1)
	}
	quote_start := start_idx + len(old_prefix)
	quote_end := strings.index(main_odin_src[quote_start:], `"`)
	if quote_end == -1 {
		bld.log_error("Malformed VERSION line in %s", main_odin_path)
		os.exit(1)
	}
	old_version := main_odin_src[quote_start:quote_start + quote_end]
	old_version_line := fmt.tprintf(`VERSION :: "%s"`, old_version)
	new_version_line := fmt.tprintf(`VERSION :: "%s"`, version_bare)

	updated_src, _ := strings.replace(main_odin_src, old_version_line, new_version_line, 1)
	write_err := os.write_entire_file(main_odin_path, transmute([]byte)updated_src)
	if write_err != nil {
		bld.log_error("Failed to write updated %s", main_odin_path)
		os.exit(1)
	}
	bld.log_info("Updated VERSION from %s to %s", old_version, version_bare)

	// 3c. Sync version into docs/index.html and README.md, and regenerate the
	//     docs pages (UPGRADING.md's section was just renamed).
	sync_docs_version_str(version_bare)
	sync_site(false)

	// 3d. Commit CHANGELOG.md, src/main.odin, docs, and README together
	git_must(
		"git add",
		"add",
		"CHANGELOG.md",
		"src/main.odin",
		"docs/index.html",
		"docs/UPGRADING.md",
		"docs/docs",
		"docs/sitemap.xml",
		"README.md",
	)
	git_must("git commit", "commit", "-m", fmt.tprintf("chore: release %s", version))

	// 4. Tag the release commit.
	bld.log_info("Creating tag %s...", version)
	git_must(fmt.tprintf("git tag %s", version), "tag", version)

	// 5. Push main and the tag atomically: both land or neither does, so
	//    origin never has a tag without its release commit (or vice versa).
	//    The push to main runs bump.yml (CI gate, then publish + Homebrew).
	bld.log_info("Pushing main + %s to origin...", version)
	if !git_ok("push", "--atomic", "origin", "main", fmt.tprintf("refs/tags/%s", version)) {
		bld.log_error("Push failed — nothing was pushed. Deleting local tag %s.", version)
		git_ok("tag", "-d", version)
		bld.log_error("The release commit is still local; undo with: git reset --hard HEAD~1")
		os.exit(1)
	}

	bld.log_info(
		"Release %s pushed — bump.yml will run CI, then build, publish, and update the Homebrew tap",
		version,
	)
	bld.log_info("Track progress at: https://github.com/dvrd/wayu/actions")
}

// ---------------------------------------------------------------------------
// docs — sync version from src/main.odin into docs + README
// ---------------------------------------------------------------------------

// Read the current VERSION from src/main.odin.
read_source_version :: proc() -> string {
	data, err := os.read_entire_file_from_path("src/main.odin", context.temp_allocator)
	if err != nil {
		bld.log_error("Failed to read src/main.odin")
		os.exit(1)
	}
	src := string(data)
	prefix :: `VERSION :: "`
	start := strings.index(src, prefix)
	if start == -1 {
		bld.log_error("VERSION line not found in src/main.odin")
		os.exit(1)
	}
	after := src[start + len(prefix):]
	end := strings.index(after, `"`)
	if end == -1 {
		bld.log_error("Malformed VERSION line")
		os.exit(1)
	}
	return after[:end]
}

// Where the release version appears outside src/main.odin. Only an X.Y.Z
// directly after one of these prefixes is rewritten or checked, so other
// version numbers in prose ("upgrading from 4.3.4") are never touched.
// A `required` anchor must be present, or the file's layout changed and the
// table needs updating.
Version_Anchor :: struct {
	path:     string,
	prefix:   string,
	required: bool,
}

VERSION_ANCHORS :: [?]Version_Anchor {
	{"README.md", "**v", true}, // **vX.Y.Z** under the title
	{"docs/index.html", `class="ver">v`, true}, // hero badge, announcement bar, footer
	{"docs/index.html", `">v`, false}, // any other ">vX.Y.Z" text
	{"docs/index.html", "wayu ", false}, // terminal demo "wayu X.Y.Z installed"
	{"docs/index.html", `"softwareVersion": "`, true}, // JSON-LD
}

VERSION_FILES :: [?]string{"README.md", "docs/index.html"}

// Length of the X.Y.Z at the start of s, or 0 when s doesn't start with one.
semver_len :: proc(s: string) -> int {
	i := 0
	for part in 0 ..< 3 {
		start := i
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			i += 1
		}
		if i == start {
			return 0
		}
		if part < 2 {
			if i >= len(s) || s[i] != '.' {
				return 0
			}
			i += 1
		}
	}
	return i
}

// Replace the X.Y.Z after every occurrence of prefix with new_ver. Returns the
// rewritten content and how many anchored versions were found; versions that
// differed from new_ver are appended to stale.
rewrite_anchored_versions :: proc(
	content, prefix, new_ver: string,
	stale: ^[dynamic]string,
) -> (
	out: string,
	found: int,
) {
	b := strings.builder_make(context.temp_allocator)
	rest := content
	for {
		idx := strings.index(rest, prefix)
		if idx == -1 {
			break
		}
		after := idx + len(prefix)
		strings.write_string(&b, rest[:after])
		rest = rest[after:]
		n := semver_len(rest)
		if n == 0 {
			continue
		}
		found += 1
		if rest[:n] != new_ver {
			append(stale, rest[:n])
		}
		strings.write_string(&b, new_ver)
		rest = rest[n:]
	}
	strings.write_string(&b, rest)
	return strings.to_string(b), found
}

// Sync README.md + docs/index.html to new_ver, or with check only report
// drift. Returns false when check finds a stale version.
sync_docs_version_str :: proc(new_ver: string, check := false) -> bool {
	ok := true
	for path in VERSION_FILES {
		data, err := os.read_entire_file_from_path(path, context.temp_allocator)
		if err != nil {
			bld.log_error("Failed to read %s", path)
			os.exit(1)
		}
		content := string(data)
		stale := make([dynamic]string, context.temp_allocator)
		for anchor in VERSION_ANCHORS {
			if anchor.path != path {
				continue
			}
			found: int
			content, found = rewrite_anchored_versions(content, anchor.prefix, new_ver, &stale)
			if anchor.required && found == 0 {
				bld.log_error(
					"%s: version marker '%sX.Y.Z' not found (update VERSION_ANCHORS in build/build.odin)",
					path,
					anchor.prefix,
				)
				os.exit(1)
			}
		}

		switch {
		case len(stale) == 0:
			bld.log_info("%s at v%s", path, new_ver)
		case check:
			bld.log_error(
				"%s says v%s but src/main.odin VERSION is %s — run ./build_it docs",
				path,
				stale[0],
				new_ver,
			)
			ok = false
		case:
			if os.write_entire_file(path, transmute([]byte)content) != nil {
				bld.log_error("Failed to write %s", path)
				os.exit(1)
			}
			bld.log_info("%s: v%s → v%s (%d replacements)", path, stale[0], new_ver, len(stale))
		}
	}
	return ok
}

// `./build_it docs [--check]`: sync README + docs to VERSION in src/main.odin
// and regenerate the site's generated files (site.odin). --check writes
// nothing and exits 1 on drift (CI "Release Readiness"); bump.yml runs the
// plain form before committing a release.
sync_docs_version :: proc() {
	check := false
	for i := 2; i < len(os.args); i += 1 {
		switch os.args[i] {
		case "--check":
			check = true
		case:
			bld.log_error(
				"Unknown docs option '%s' (usage: ./build_it docs [--check])",
				os.args[i],
			)
			os.exit(1)
		}
	}
	versions_ok := sync_docs_version_str(read_source_version(), check)
	site_ok := sync_site(check)
	if !versions_ok || !site_ok {
		os.exit(1)
	}
}

do_help :: proc() {
	fmt.println("wayu build system")
	fmt.println("")
	fmt.println("Usage: ./build_it <target>")
	fmt.println("")
	fmt.println("Targets:")
	fmt.println("  build     Optimized release build (default) [--target=darwin_amd64|...]")
	fmt.println("  debug     Debug build with symbols")
	fmt.println("  test      Run unit tests (optional: NAME[,NAME] to run only those)")
	fmt.println("  integration Run CLI integration suites (optional: integration.NAME[,NAME...])")
	fmt.println("  check     Type-check only")
	fmt.println("  clean     Remove build artifacts")
	fmt.println(
		"  install   Build + install to $PREFIX/bin (default /usr/local/bin) + init for bash/zsh/fish [--force]",
	)
	fmt.println("  dev       Debug build + run (extra args passed through)")
	fmt.println("  release   Run tests, commit + tag, push to main (bump.yml publishes after CI)")
	fmt.println(
		"  docs      Sync site version + regenerate docs pages, sitemap, test count [--check]",
	)
	fmt.println("  help      Show this help")
	fmt.println("")
	fmt.println("WAYU_TEST_TIME_LIMIT=<seconds> overrides the time limit of each test command.")
	fmt.println("")
	fmt.println("Bootstrap:")
	fmt.println("  odin build build -out:build_it && ./build_it")
}
