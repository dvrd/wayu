// profile.odin - Implementation of `wayu build profile`
//
// Extracted from main.odin (2026-04-24) per code review L1. Measures shell
// startup time by spawning the user's shell in a subprocess and timing it.
//
// The current build has two entry points in common:
//   - `profile_startup_performance()` — run N iterations per scenario,
//     print a min/mean/max table across (no-rc, wayu-init, turbo, full).
//   - `render_phase_breakdown()` — per-unit core.<ext> timing (zsh, bash 5+):
//     each core section, each [tools] entry (evalcache call or lazy recipe,
//     all inline in core since OKAMI-284) and each plugin
//     (from the inlined plugins.<ext>), so the slow tool/plugin is named.
//
// Works for Bash/Zsh/Fish; resolves the shell binary via `which <shell>`
// before falling back to $SHELL.

package wayu

import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

// How many iterations to run per scenario when profiling startup. 5 gives
// enough samples to compute a meaningful min/mean/max without keeping the
// user waiting. Bumped up only if there's <1 percent variance.
PROFILE_ITERATIONS :: 5
// Deadline for one profiled shell run (the shell and its children are killed).
PROFILE_RUN_TIMEOUT_MS :: 30 * 1000

// Sample describes a single timed invocation.
ProfileSample :: struct {
	label:    string,
	command:  []string, // argv passed to the subprocess (no shell quoting)
	times_ms: [PROFILE_ITERATIONS]f64,
}

// Display shell startup profiling information.
//
// Before this was a stub that only rendered a pre-recorded zsh profile file.
// The real command now spawns the user's shell in a subprocess and measures
// wall time with Odin's `time.tick_now()`, running each scenario N times
// and reporting min/mean/max. Two scenarios:
//
//   1. `core` alone: an interactive shell whose only rc file sources
//      core.{ext} (profile_interactive_command) — what wayu itself adds.
//   2. interactive shell: `shell -i -c exit` — total cost the user sees on
//      every new terminal. The difference is shell-builtin work
//      (rcfile parsing, compinit, etc.) plus anything the user hand-added
//      to ~/.zshrc / ~/.bashrc / ~/.config/fish/config.fish.
//
// Works for all three supported shells. No temp files, no instrumentation
// required in the user's init.
profile_startup_performance :: proc() {
	print_header("Shell Startup Performance")

	shell_bin, ok := resolve_profile_shell(wayu.shell)
	if !ok {
		print_error_simple(
			"Could not find a %s binary on $PATH to profile",
			get_shell_name(wayu.shell),
		)
		fmt.println(
			" Install the shell or run 'wayu build profile' from an interactive session of that shell.",
		)
		wayu_exit(EXIT_CONFIG)
	}
	defer delete(shell_bin)

	core_file := fmt.aprintf("%s/core.%s", wayu.data, wayu.shell_ext)
	defer delete(core_file)

	if !os.exists(core_file) {
		print_warning(
			"core.%s not found — run 'wayu init' or any 'wayu path/alias/constants add' first.",
			wayu.shell_ext,
		)
		fmt.println()
	}

	// Build the two scenarios. Keep command slices alive until after rendering.
	// core runs in an interactive shell whose only rc file sources it
	// (OKAMI-348): `-c` skipped compinit, the prompt and the plugins.
	source_cmd := fmt.aprintf("source %s", shell_single_quote(core_file, context.temp_allocator))
	defer delete(source_cmd)
	rc_dir, rc_ok := profile_rc_dir()
	defer if rc_ok {
		_ = os.remove_all(rc_dir)
		delete(rc_dir)
	}
	core_cmd := profile_interactive_command(shell_bin, rc_dir, source_cmd, wayu.shell)
	if !rc_ok {
		core_cmd = []string{shell_bin, "-c", source_cmd}
	}

	scenarios := []ProfileSample {
		{
			label = fmt.tprintf("core.%s (interactive, no user rc)", wayu.shell_ext),
			command = core_cmd,
		},
		{
			label = "interactive shell (-i -c exit)",
			command = []string{shell_bin, "-i", "-c", "exit"},
		},
	}

	setup := make([dynamic]Help_Row, context.temp_allocator)
	append(&setup, Help_Row{"Shell", "", term_safe(shell_bin)})
	append(&setup, Help_Row{"Iterations", "", fmt.tprintf("%d per scenario", PROFILE_ITERATIONS)})
	if os.exists(core_file) {
		append(&setup, Help_Row{"Core file", "", term_safe(core_file)})
	}

	help_panel("Setup", setup[:])

	t := new_table([]string{"🚀 Scenario", "Min", "Mean", "Max", "Samples"})
	defer table_destroy(&t)

	scenario_loop: for &scenario in scenarios {
		for i in 0 ..< PROFILE_ITERATIONS {
			start := time.tick_now()
			// Deadline + new session (no controlling terminal): an rc file
			// that prompts, sleeps or attaches tmux cannot hang the profile.
			r := run_command_timeout(scenario.command, PROFILE_RUN_TIMEOUT_MS)
			elapsed := time.tick_since(start)
			timed_out := r.timed_out
			command_result_destroy(&r)
			if timed_out {
				print_warning(
					"%s: stopped after %ds (the shell did not exit); skipped",
					scenario.label,
					PROFILE_RUN_TIMEOUT_MS / 1000,
				)
				continue scenario_loop
			}
			scenario.times_ms[i] = f64(time.duration_milliseconds(elapsed))
		}
		profile_sample_row(&t, scenario)
	}

	if len(t.rows) > 0 {
		out := table_render(t, get_cli_terminal_width())
		defer delete(out)

		fmt.print(out)
		print_list_footer(
			fmt.tprintf("%d runs per scenario", PROFILE_ITERATIONS),
			"wall time in ms",
		)
	}

	// Per-unit breakdown — needs $EPOCHREALTIME (microsecond-precision):
	// zsh (zsh/datetime) and bash 5+; macOS ships bash 3.2, and fish has no
	// equivalent portable primitive. Those still get the totals above.
	if (wayu.shell == .ZSH || wayu.shell == .BASH) && os.exists(core_file) {
		render_phase_breakdown(shell_bin, core_file, wayu.shell)
	}

	notes := make([dynamic]string, context.temp_allocator)
	append(&notes, "'core' is what wayu itself costs; aim for <10ms.")
	append(&notes, "'interactive shell' includes wayu + shell rc + any user hooks.")
	append(&notes, "Difference ≈ shell/builtin overhead (compinit, rcfile, etc.).")
	if wayu.shell == .ZSH || wayu.shell == .BASH {
		append(
			&notes,
			"Phase breakdown marks where the core time is spent: per section, per [tools] entry ('tool …') and per plugin ('plugin …').",
		)
	}

	fmt.println()
	help_notes("Interpretation", notes[:])
	help_panel(
		"Next steps",
		{
			{"wayu export", "", "Write turbo.{ext} (same as core, refreshed on build)"},
			{"wayu doctor", "", "Health check and optimization hints"},
		},
	)
}

// Private 0700 dir (under $TMPDIR, else /tmp) for the rc file of the
// profiled interactive shells. Caller removes and frees it.
profile_rc_dir :: proc() -> (string, bool) {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if len(base) == 0 {
		base = "/tmp"
	}
	base = strings.trim_right(base, "/")
	for attempt in 0 ..< 5 {
		dir := fmt.aprintf(
			"%s/wayu-profile.%d.%x",
			base,
			os.get_pid(),
			rand.uint64() ~ u64(time.now()._nsec) ~ u64(attempt),
		)
		if os.make_directory(dir, SECRET_DIR_PERMS) == nil {
			return dir, true
		}
		delete(dir)
	}
	return "", false
}

// argv (temp-allocated) of an interactive `shell` whose only startup code
// is `code` (OKAMI-348: `-c` is non-interactive, so compinit, the prompt
// and the plugins never ran): zsh reads <dir>/.zshrc (ZDOTDIR=<dir>, so the
// user's own startup files are skipped), bash `--rcfile <dir>/rc`, fish
// `-i --no-config -c code`. nil when the rc file can't be written.
profile_interactive_command :: proc(shell_bin, dir, code: string, shell: ShellType) -> []string {
	switch shell {
	case .ZSH:
		rc := fmt.tprintf("%s/.zshrc", dir)
		if os.write_entire_file(rc, transmute([]byte)code, SECRET_FILE_PERMS) != nil {
			return nil
		}
		return slice.clone(
			[]string{"env", fmt.tprintf("ZDOTDIR=%s", dir), shell_bin, "-i", "-c", "exit 0"},
			context.temp_allocator,
		)
	case .BASH:
		rc := fmt.tprintf("%s/rc", dir)
		if os.write_entire_file(rc, transmute([]byte)code, SECRET_FILE_PERMS) != nil {
			return nil
		}
		return slice.clone(
			[]string{shell_bin, "--rcfile", rc, "-i", "-c", "exit 0"},
			context.temp_allocator,
		)
	case .FISH, .UNKNOWN:
	}
	return slice.clone(
		[]string{shell_bin, "-i", "--no-config", "-c", code},
		context.temp_allocator,
	)
}

// Render a per-unit timing breakdown of core.<ext> (OKAMI-180).
//
// Strategy: split core into units (profile_core_units: `# === <name> ===`
// sections, with plugins.<ext> inlined, split per tool / plugin), generate a script that records $EPOCHREALTIME before and after
// each unit, run it once under the user's shell, parse `PHASE=...` lines
// from stdout, and print a sorted table (slowest first).
//
// $EPOCHREALTIME (zsh with `zmodload zsh/datetime`, bash 5+) yields
// floating-point seconds since epoch with microsecond resolution, so each
// unit's timing is accurate enough to matter for anything over ~10us.
render_phase_breakdown :: proc(shell_bin, core_file: string, shell: ShellType) {
	content, ok := safe_read_file(core_file)
	if !ok do return
	defer delete(content)

	phases := profile_core_units(string(content), shell)
	defer {
		for p in phases {
			delete(p.name)
			delete(p.body)
		}
		delete(phases)
	}
	if len(phases) == 0 do return

	// Build the instrumented script in memory; it becomes the rc file of an
	// interactive shell below.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)

	if shell == .ZSH {
		fmt.sbprintln(&sb, "zmodload zsh/datetime 2>/dev/null || true")
	}
	fmt.sbprintln(&sb, "[ -n \"${EPOCHREALTIME-}\" ] || { echo WAYU_NO_EPOCHREALTIME; exit 0; }")
	for p, i in phases {
		fmt.sbprintfln(&sb, "__wayu_t_%d_a=$EPOCHREALTIME", i)
		fmt.sbprint(&sb, p.body)
		fmt.sbprintln(&sb)
		fmt.sbprintfln(&sb, "__wayu_t_%d_b=$EPOCHREALTIME", i)
		// printf with %s keeps the floats as the shell printed them (locale
		// independent, no precision loss from another printf spec).
		fmt.sbprintfln(
			&sb,
			"printf 'PHASE=%%s|%%s|%%s\\n' %s \"$__wayu_t_%d_a\" \"$__wayu_t_%d_b\"",
			shell_single_quote(p.name, context.temp_allocator),
			i,
			i,
		)
	}

	// Run it as the rc file of an interactive shell (OKAMI-348), so the
	// interactive-only parts — compinit, the prompt, plugins — are timed.
	rc_dir, rc_ok := profile_rc_dir()
	if !rc_ok do return
	defer {
		_ = os.remove_all(rc_dir)
		delete(rc_dir)
	}
	cmd := profile_interactive_command(shell_bin, rc_dir, strings.to_string(sb), shell)
	if cmd == nil do return
	r := run_command_timeout(cmd, PROFILE_RUN_TIMEOUT_MS)
	defer command_result_destroy(&r)
	if !r.ok do return
	out := r.stdout
	if len(out) == 0 do return
	if strings.contains(out, "WAYU_NO_EPOCHREALTIME") {
		fmt.println()
		print_info(
			"Phase breakdown needs $EPOCHREALTIME (zsh, or bash 5+); %s has none.",
			shell_bin,
		)
		return
	}

	// Parse `PHASE=name|start|end` lines. Anything else is output from the
	// phase body itself (e.g. a plugin's banner) and is ignored here.
	PhaseTiming :: struct {
		name: string,
		ms:   f64,
	}
	timings := make([dynamic]PhaseTiming, context.temp_allocator)
	for line in strings.split_lines(out, context.temp_allocator) {
		if !strings.has_prefix(line, "PHASE=") do continue
		rest := line[len("PHASE="):]
		parts := strings.split(rest, "|", context.temp_allocator)
		if len(parts) != 3 do continue
		// Some locales print the decimal separator as ','.
		start_s, ok_a := strconv.parse_f64(epoch_decimal(parts[1]))
		end_s, ok_b := strconv.parse_f64(epoch_decimal(parts[2]))
		if !ok_a || !ok_b do continue
		append(&timings, PhaseTiming{name = parts[0], ms = (end_s - start_s) * 1000.0})
	}
	if len(timings) == 0 do return

	slice.sort_by(timings[:], proc(a, b: PhaseTiming) -> bool {return a.ms > b.ms})

	total_ms := 0.0
	for t in timings do total_ms += t.ms

	// Times and shares right-aligned: Odin's %N.1f zero-pads when N > natural
	// width, so pad with spaces by hand.
	ms_w := len(fmt.tprintf("%.1f ms", total_ms))
	table := new_table([]string{"📊 Phase", "Time", "Share"})
	defer table_destroy(&table)

	for t in timings {
		share := 0.0
		if total_ms > 0 do share = (t.ms / total_ms) * 100.0
		table_add_row(
			&table,
			{
				t.name,
				pad_left(fmt.tprintf("%.1f ms", t.ms), ms_w),
				pad_left(fmt.tprintf("%.1f%%", share), 6),
			},
		)
	}

	rendered := table_render(table, get_cli_terminal_width())
	defer delete(rendered)

	fmt.println()
	fmt.print(rendered)
	print_list_footer(fmt.tprintf("%.1f ms total", total_ms), "slowest first", "single run")
}

@(private = "file")
epoch_decimal :: proc(s: string) -> string {
	i := strings.index_byte(s, ',')
	if i < 0 do return s
	return fmt.tprintf("%s.%s", s[:i], s[i + 1:])
}

// Units to time in core.<ext>: one per `# === <name> ===` section (text
// before the first marker is "__prelude__"). The line that sources
// plugins.<ext> is replaced by that file's contents. Split further:
// `tool <name> (evalcache)` per `_wayu_evalcache` call, `tool <recipe>` per
// `# --- recipe: … ---` block, and `plugin <name>` per plugin block of the
// loader. Other `# --- … ---` markers (prompt features) name a sub-unit of
// their section. Units whose body has no code are dropped.
// Returned names/bodies are heap-allocated — caller owns them.
profile_core_units :: proc(content: string, shell: ShellType) -> [dynamic]InitCorePhase {
	ext := get_shell_extension(shell)
	plugins_q := shell_double_quote_literal(
		fmt.tprintf("%s/plugins.%s", wayu.data, ext),
		context.temp_allocator,
	)
	ctx := ProfileSplit {
		units        = make([dynamic]InitCorePhase),
		plugins_line = fmt.tprintf("if [ -f %s ]; then source %s; fi", plugins_q, plugins_q),
		plugins_file = fmt.tprintf("%s/plugins.%s", wayu.data, ext),
		sb           = strings.builder_make(context.temp_allocator),
	}
	profile_split(&ctx, content, "", "__prelude__", 0)
	return ctx.units
}

@(private = "file")
ProfileSplit :: struct {
	units:        [dynamic]InitCorePhase,
	plugins_line: string,
	plugins_file: string,
	sb:           strings.Builder, // body of the current unit
	name:         string, // name of the current unit (temp)
}

// Close the current unit; keep it when its body has code.
@(private = "file")
profile_flush :: proc(ctx: ^ProfileSplit) {
	body := strings.to_string(ctx.sb)
	has_code := false
	for l in strings.split_lines(body, context.temp_allocator) {
		t := strings.trim_space(l)
		if len(t) > 0 && !strings.has_prefix(t, "#") {
			has_code = true; break
		}
	}
	if has_code {
		append(
			&ctx.units,
			InitCorePhase{name = strings.clone(ctx.name), body = strings.clone(body)},
		)
	}
	strings.builder_reset(&ctx.sb)
}

@(private = "file")
profile_split :: proc(ctx: ^ProfileSplit, content, prefix, first_name: string, depth: int) {
	section := first_name
	ctx.name = section
	for line in strings.split_lines(content, context.temp_allocator) {
		trimmed := strings.trim_space(line)
		switch {
		case strings.has_prefix(trimmed, "# === ") && strings.has_suffix(trimmed, " ==="):
			profile_flush(ctx)
			section = fmt.tprintf(
				"%s%s",
				prefix,
				trimmed[len("# === "):len(trimmed) - len(" ===")],
			)
			ctx.name = section
			continue
		case strings.has_prefix(trimmed, "# --- ") && strings.has_suffix(trimmed, " ---"):
			profile_flush(ctx)
			// `recipe: nvm (lazy)` → `tool nvm (lazy)`; the generic
			// `recipe: lazy (<name>)` → `tool <name> (lazy)`.
			raw := trimmed[len("# --- "):len(trimmed) - len(" ---")]
			if !strings.has_prefix(raw, "recipe: ") {
				ctx.name = fmt.tprintf("%s › %s", section, raw)
				continue
			}
			inner := raw[len("recipe: "):]
			if strings.has_prefix(inner, "lazy (") && strings.has_suffix(inner, ")") {
				inner = fmt.tprintf("%s (lazy)", inner[len("lazy ("):len(inner) - 1])
			}
			ctx.name = fmt.tprintf("%stool %s", prefix, inner)
			continue
		case strings.has_prefix(line, "_wayu_evalcache "):
			profile_flush(ctx)
			fields := strings.fields(line, context.temp_allocator)
			ctx.name = fmt.tprintf("%stool %s (evalcache)", prefix, fields[1])
			strings.write_string(&ctx.sb, line)
			strings.write_byte(&ctx.sb, '\n')
			profile_flush(ctx)
			ctx.name = section
			continue
		case depth > 0 &&
		     strings.has_prefix(trimmed, "# ") &&
		     strings.contains(trimmed, " (priority: "):
			profile_flush(ctx)
			ctx.name = fmt.tprintf("plugin %s", trimmed[2:strings.index(trimmed, " (priority: ")])
			continue
		case depth == 0 && line == ctx.plugins_line:
			data, ok := read_entire_file_capped(ctx.plugins_file, context.temp_allocator)
			if ok != nil do continue // `[ -f ]` guard — nothing to load
			profile_flush(ctx)
			profile_split(ctx, string(data), "", "plugins (loader)", depth + 1)
			profile_flush(ctx)
			ctx.name = section
			continue
		}
		strings.write_string(&ctx.sb, line)
		strings.write_byte(&ctx.sb, '\n')
	}
	profile_flush(ctx)
}

pad_left :: proc(s: string, width: int) -> string {
	if len(s) >= width do return s
	return fmt.tprintf("%s%s", strings.repeat(" ", width - len(s), context.temp_allocator), s)
}

InitCorePhase :: struct {
	name, body: string,
}

// Compute min/mean/max from the populated times_ms and add the scenario's
// row (with the raw samples) to the table.
profile_sample_row :: proc(t: ^Table, s: ProfileSample) {
	if PROFILE_ITERATIONS == 0 do return

	min_ms := s.times_ms[0]
	max_ms := s.times_ms[0]
	sum_ms := 0.0
	for t in s.times_ms {
		if t < min_ms do min_ms = t
		if t > max_ms do max_ms = t
		sum_ms += t
	}
	mean_ms := sum_ms / f64(PROFILE_ITERATIONS)

	raw := strings.builder_make(context.temp_allocator)
	for ms, i in s.times_ms {
		if i > 0 do strings.write_byte(&raw, ' ')
		fmt.sbprintf(&raw, "%.1f", ms)
	}

	table_add_row(
		t,
		{
			s.label,
			fmt.tprintf("%.1f ms", min_ms),
			fmt.tprintf("%.1f ms", mean_ms),
			fmt.tprintf("%.1f ms", max_ms),
			strings.to_string(raw),
		},
	)
}

// Pick the shell binary to spawn. Tries `which <shell>` first so we respect
// $PATH, then falls back to $SHELL (which is what wayu used to detect the
// shell in the first place). Returned string is heap-allocated and owned
// by the caller.
resolve_profile_shell :: proc(shell: ShellType) -> (string, bool) {
	name := ""
	switch shell {
	case .ZSH:
		name = "zsh"
	case .BASH:
		name = "bash"
	case .FISH:
		name = "fish"
	case .UNKNOWN:
	// No explicit shell — skip the `which` probe and go straight to
	// the environment fallback below.
	}

	if len(name) > 0 {
		if path := capture_command([]string{"which", name}); len(path) > 0 {
			return path, true
		}
	}

	// Fallback: $SHELL — common on systems where the shell lives outside
	// $PATH (e.g. homebrew fish under /opt/homebrew/bin but $PATH not set
	// in the calling environment), or when DETECTED_SHELL was forced via
	// --shell but the binary isn't installed.
	env_shell := os.get_env("SHELL", context.temp_allocator)
	if len(env_shell) > 0 && os.exists(env_shell) {
		return strings.clone(env_shell), true
	}
	return "", false
}
