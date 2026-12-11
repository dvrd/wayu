package test_wayu

import wayu "../../src"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

@(test)
test_history_search_match_tiers :: proc(t: ^testing.T) {
	tier, ok := wayu.native_search_match("git push origin develop", {"push", "dev"})
	testing.expect(t, ok)
	testing.expect_value(t, tier, 0)

	tier, ok = wayu.native_search_match("git push origin develop", {"gpod"})
	testing.expect(t, ok)
	testing.expect_value(t, tier, 1)

	_, ok = wayu.native_search_match("git push", {"push", "missing"})
	testing.expect(t, !ok)

	// Lowercase terms ignore case; a term with an uppercase letter does not.
	_, ok = wayu.native_search_match("kubectl get Pods", {"pods"})
	testing.expect(t, ok)
	_, ok = wayu.native_search_match("kubectl get pods", {"Pods"})
	testing.expect(t, !ok)

	_, ok = wayu.native_search_match("ls", {})
	testing.expect(t, ok)

	marks := make([]bool, len("a-b-c"), context.temp_allocator)
	wayu.native_search_match("a-b-c", {"b-"}, marks)
	testing.expect_value(t, marks[2], true)
	testing.expect_value(t, marks[3], true)
	testing.expect_value(t, marks[0], false)
	testing.expect_value(t, marks[4], false)
}

@(test)
test_history_search_filter_order :: proc(t: ^testing.T) {
	// Newest first, as the picker lists them.
	candidates := []wayu.Native_Search_Item {
		{cmd = "go install"},
		{cmd = "git status"},
		{cmd = "make it"},
		{cmd = "git push"},
	}
	results := make([dynamic]int)
	defer delete(results)

	// Substring matches keep their recency order ahead of fuzzy ones.
	wayu.native_search_filter(&results, candidates, "it")
	testing.expect_value(t, len(results), 4)
	testing.expect_value(t, results[0], 1)
	testing.expect_value(t, results[1], 2)
	testing.expect_value(t, results[2], 3)
	testing.expect_value(t, results[3], 0)

	wayu.native_search_filter(&results, candidates, "")
	testing.expect_value(t, len(results), 4)
	testing.expect_value(t, results[0], 0)
}

// Narrowing the last results gives what filtering every candidate gives.
@(test)
test_history_search_filter_incremental :: proc(t: ^testing.T) {
	commands := []string {
		"git commit -m fix",
		"go test ./...",
		"git checkout develop",
		"grep -rn TODO src",
		"git Commit --amend",
		"make",
		"gitk --all",
		"git status",
		"ls -la",
		"git push origin develop",
		"cargo build",
		"git log --oneline",
		"gi tc",
		"docker compose up",
		"git cherry-pick abc",
		"vim .gitconfig",
		"git diff --cached",
		"echo git C",
		"git clone repo",
		"g i t c",
		"npm install",
		"git rebase -i HEAD~3",
		"GIT_TRACE=1 git fetch",
		"git config --global user.name",
		"brew upgrade",
		"git stash push -m wip",
		"kubectl get pods",
		"git Checkout main",
		"cd ~/git/projects",
		"git add -p",
		"tig",
		"git c",
	}
	candidates := make([]wayu.Native_Search_Item, len(commands), context.temp_allocator)
	for cmd, i in commands {
		candidates[i] = {
			cmd = cmd,
		}
	}

	incremental := make([dynamic]int)
	defer delete(incremental)

	full := make([dynamic]int)
	defer delete(full)

	// As the picker does: narrow when the query extends the last one ("git C"
	// does not extend "git c" and filters every candidate).
	last := ""
	for query in ([]string{"g", "gi", "git", "git c", "git C"}) {
		narrowing := last != "" && strings.has_prefix(query, last)
		last = query
		wayu.native_search_filter(
			&incremental,
			candidates,
			query,
			incremental[:] if narrowing else nil,
		)
		wayu.native_search_filter(&full, candidates, query)
		testing.expectf(t, len(full) > 0, "%q matches nothing", query)
		testing.expectf(
			t,
			slice.equal(incremental[:], full[:]),
			"%q: incremental %v, full %v",
			query,
			incremental[:],
			full[:],
		)
	}
}

@(test)
test_history_search_candidates :: proc(t: ^testing.T) {
	path := test_tmp("native-history-search.jsonl")
	defer os.remove(path)

	h := wayu.Native_History {
		path        = path,
		entry_limit = 1,
	}
	defer {
		for cmd in wayu.native_history_window(&h) {delete(cmd)}

		delete(h.ring)
	}

	for cmd in ([]string{"old", "same", "new"}) {
		testing.expect(t, wayu.native_history_sync(&h, cmd))
	}

	testing.expect(
		t,
		wayu.native_history_sync(&h, "same", {time = 1700000000, duration_ms = 42, exit = 2}),
	)
	testing.expect(t, wayu.native_history_sync(&h, " hidden", {time = 1700000001}))

	h.shell_commands = []string{"from shell", "new"}
	s: wayu.Native_Session
	// The window keeps one command; the search still sees the whole file.
	list := wayu.native_search_candidates(&h, &s, context.temp_allocator)
	testing.expect_value(t, len(list), 4)
	if len(list) == 4 {
		testing.expect_value(t, list[0].cmd, "same")
		testing.expect_value(t, list[0].time, 1700000000)
		testing.expect_value(t, list[0].duration_ms, 42)
		testing.expect_value(t, list[0].exit, 2)
		testing.expect_value(t, list[1].cmd, "new")
		testing.expect_value(t, list[1].time, 0)
		testing.expect_value(t, list[1].duration_ms, -1)
		testing.expect_value(t, list[2].cmd, "old")
		testing.expect_value(t, list[3].cmd, "from shell")
	}
}

@(test)
test_history_record_forms :: proc(t: ^testing.T) {
	path := test_tmp("native-history-forms.jsonl")
	defer os.remove(path)

	h := wayu.Native_History {
		path = path,
	}
	defer {
		for cmd in wayu.native_history_window(&h) {delete(cmd)}

		delete(h.ring)
	}

	// No metadata keeps the bare-string form; metadata writes an object.
	testing.expect(t, wayu.native_history_sync(&h, "plain"))
	testing.expect(
		t,
		wayu.native_history_sync(&h, "a\nb", {time = 1700000000, duration_ms = 5, exit = 1}),
	)
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	testing.expect(t, err == nil)
	testing.expect_value(
		t,
		string(data),
		"\"plain\"\n{\"cmd\":\"a\\nb\",\"time\":1700000000,\"duration_ms\":5,\"exit\":1}\n",
	)
	testing.expect_value(t, len(wayu.native_history_window(&h)), 2)

	entry, ok := wayu.native_history_decode(
		transmute([]u8)string(`{"cmd":"x","extra":true}`),
		context.temp_allocator,
	)
	testing.expect(t, ok)
	testing.expect_value(t, entry.cmd, "x")
	_, ok = wayu.native_history_decode(transmute([]u8)string(`{"time":1}`), context.temp_allocator)
	testing.expect(t, !ok)
	_, ok = wayu.native_history_decode(transmute([]u8)string(`"x`), context.temp_allocator)
	testing.expect(t, !ok)
}

@(test)
test_history_search_atuin_fields :: proc(t: ^testing.T) {
	ms, ok := wayu.native_parse_atuin_duration("2s")
	testing.expect(t, ok)
	testing.expect_value(t, ms, 2000)
	ms, ok = wayu.native_parse_atuin_duration("1m 3s")
	testing.expect_value(t, ms, 63_000)
	ms, ok = wayu.native_parse_atuin_duration("150ms")
	testing.expect_value(t, ms, 150)
	_, ok = wayu.native_parse_atuin_duration("soon")
	testing.expect(t, !ok)
	_, ok = wayu.native_parse_atuin_duration("")
	testing.expect(t, !ok)

	testing.expect_value(t, wayu.native_parse_utc_time("2023-11-14 22:13:20"), 1700000000)
	testing.expect_value(t, wayu.native_parse_utc_time("2023-11-14"), 0)

	testing.expect_value(t, wayu.native_format_duration(999), "999ms")
	testing.expect_value(t, wayu.native_format_duration(2500), "2s")
	testing.expect_value(t, wayu.native_format_duration(120_000), "2m")
	testing.expect_value(t, wayu.native_format_ago(30), "30s ago")
	testing.expect_value(t, wayu.native_format_ago(7200), "2h ago")
	testing.expect_value(t, wayu.native_format_ago(14 * 86_400), "2w ago")
	testing.expect_value(t, wayu.native_format_ago(-5), "0s ago")
}

@(test)
test_history_search_atuin_records :: proc(t: ^testing.T) {
	m :: "\x1eM~"
	output :=
		m +
		"2023-11-14 22:13:20\x1f2s\x1f1\x1fold" +
		m +
		"\n" +
		m +
		"\x1f\x1f\x1fmulti\nline" +
		m +
		"\n" +
		m +
		"2023-11-14 22:13:21\x1f1s\x1f0\x1frm -rf build/cache"
	items := wayu.native_parse_atuin_records(output, m, context.temp_allocator)
	// The last record lost its closing marker (capture limit): it is dropped.
	testing.expect_value(t, len(items), 2)
	if len(items) == 2 {
		testing.expect_value(t, items[0].cmd, "multi\nline")
		testing.expect_value(t, items[0].time, 0)
		testing.expect_value(t, items[0].exit, -1)
		testing.expect_value(t, items[1].cmd, "old")
		testing.expect_value(t, items[1].time, 1700000000)
		testing.expect_value(t, items[1].duration_ms, 2000)
		testing.expect_value(t, items[1].exit, 1)
	}
}
