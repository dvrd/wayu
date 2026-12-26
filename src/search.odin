// search.odin - Global fuzzy search across all configurations
//
// This module provides the search, find, and f commands that allow users
// to search across PATH entries, aliases, and constants simultaneously
// using fuzzy matching.

package wayu

import "core:fmt"
import "core:slice"
import "core:strings"

// SearchResult represents a single match from any config type
SearchResult :: struct {
	spec_type:  ConfigEntryType,
	name:       string,
	value:      string,
	score:      int,
	match_type: MatchType,
	secret:     bool, // encrypted constant: no value is ever shown
}

// Internal wrapper for sorting entries with scores
SearchEntry :: struct {
	entry:      ConfigEntry,
	score:      int,
	match_type: MatchType,
}

// handle_search_command - Main entry point for search/find/f commands
handle_search_command :: proc(args: []string) {
	if len(args) == 0 {
		print_search_usage()
		wayu_exit(EXIT_USAGE)
	}

	query := args[0]
	if query == "--help" || query == "-h" || query == "help" {
		print_search_usage()
		help_finish()
		wayu_exit(EXIT_SUCCESS)
	}
	if len(strings.trim_space(query)) == 0 {
		print_search_usage()
		wayu_exit(EXIT_USAGE)
	}

	if !check_entries_initialized() {
		wayu_exit(EXIT_CONFIG)
	}

	// Search across all config types
	all_results := make([dynamic]SearchResult)
	defer {
		for r in all_results {
			delete(r.name)
			if r.value != "" {
				delete(r.value)
			}
		}
		delete(all_results)
	}

	// Search PATH entries: by dir and by key (`wayu path add DIR --key K`).
	// One result per entry, dir shown, with the better of the two scores.
	path_store := path_entries_read()
	defer {
		for e in path_store {delete(e.key); delete(e.dir)}
		delete(path_store)
	}
	path_by_dir := make([]ConfigEntry, len(path_store), context.temp_allocator)
	path_by_key := make([]ConfigEntry, len(path_store), context.temp_allocator)
	for e, i in path_store {
		path_by_dir[i] = ConfigEntry {
			type = .PATH,
			name = e.dir,
		}
		path_by_key[i] = ConfigEntry {
			type  = .PATH,
			name  = e.key,
			value = e.dir,
		}
	}
	best := make(map[string]SearchEntry, context.temp_allocator)
	for list in ([2][]ConfigEntry{path_by_dir, path_by_key}) {
		found := search_toml_entries_by_name(list, query)
		defer {
			for se in found {cleanup_clone(se.entry)}
			delete(found)
		}
		for se in found {
			dir := se.entry.value if len(se.entry.value) > 0 else se.entry.name
			if prev, seen := best[dir]; seen && prev.score >= se.score {
				continue
			}
			best[strings.clone(dir, context.temp_allocator)] = SearchEntry {
				score      = se.score,
				match_type = se.match_type,
			}
		}
	}
	for e in path_store {
		se, ok := best[e.dir]
		if !ok {
			continue
		}
		append(
			&all_results,
			SearchResult {
				spec_type = .PATH,
				name = strings.clone(e.dir),
				value = "",
				score = se.score,
				match_type = se.match_type,
			},
		)
	}

	// Search aliases
	alias_entries_toml := read_alias_entries()
	defer {
		for entry in alias_entries_toml {
			delete(entry.name)
			delete(entry.value)
			delete(entry.line)
		}
		delete(alias_entries_toml)
	}
	// Names only, like constants: an alias command can hold a token
	// (`curl -H "Authorization: Bearer ..."`), and matching inside it made
	// search an oracle for it (OKAMI-337).
	alias_search_results := search_toml_entries_by_name(alias_entries_toml[:], query)
	defer {
		for se in alias_search_results {
			cleanup_clone(se.entry)
		}
		delete(alias_search_results)
	}
	for se in alias_search_results {
		value := strings.clone(se.entry.value) if se.entry.value != "" else ""
		append(
			&all_results,
			SearchResult {
				spec_type = .ALIAS,
				name = strings.clone(se.entry.name),
				value = value,
				score = se.score,
				match_type = se.match_type,
			},
		)
	}

	// Search constants
	const_entries_toml := read_env_entries()
	defer {
		for entry in const_entries_toml {
			delete(entry.name)
			delete(entry.value)
			delete(entry.line)
		}
		delete(const_entries_toml)
	}
	// Names only: matching inside constant values turns search into a
	// secret oracle (`wayu f sk-` finding API keys). (OKAMI-208)
	const_search_results := search_toml_entries_by_name(const_entries_toml[:], query)
	defer {
		for se in const_search_results {
			cleanup_clone(se.entry)
		}
		delete(const_search_results)
	}
	// Encrypted constants carry no value in entries.json; flag them so the
	// views show the mask / `"secret": true` instead of an empty value.
	secret_set := make(map[string]bool, context.temp_allocator)
	for n in secrets_names() {secret_set[n] = true}
	for se in const_search_results {
		value := strings.clone(se.entry.value) if se.entry.value != "" else ""
		append(
			&all_results,
			SearchResult {
				spec_type = .CONSTANT,
				name = strings.clone(se.entry.name),
				value = value,
				score = se.score,
				match_type = se.match_type,
				secret = se.entry.name in secret_set,
			},
		)
	}

	// Sort all results by score (highest first)
	slice.sort_by(all_results[:], proc(a, b: SearchResult) -> bool {
		return a.score > b.score
	})

	if wayu.json_output {
		print_search_results_json(query, all_results[:])
		return
	}

	// Display results grouped by type
	print_search_results(query, all_results[:])
}

// print_search_results_json - `wayu search QUERY --json` (OKAMI-239).
// Shape: {"query": "...", "results": [{"type": "path|alias|constant",
// "name": ..., "value": ..., "match": "exact|prefix|...", "field":
// "name", "score": N}, ...], "count": N}; an encrypted constant adds
// `"secret": true` with value "". Results are in score order; values are
// masked like the text view. Only names match, so "field" is always "name".
print_search_results_json :: proc(query: string, results: []SearchResult) {
	query_j := json_escape(query); defer delete(query_j)
	fmt.println("{")
	fmt.printfln("  \"query\": \"%s\",", query_j)
	fmt.println(`  "results": [`)
	for r, i in results {
		if i > 0 {
			fmt.println(",")
		}
		type_str := "path"
		switch r.spec_type {
		case .PATH:
			type_str = "path"
		case .ALIAS:
			type_str = "alias"
		case .CONSTANT:
			type_str = "constant"
		}
		name_j := json_escape(r.name); defer delete(name_j)
		value_j := json_escape(mask_secret_value(r.name, r.value)); defer delete(value_j)
		// `{` is a struct-verb opener in Odin's fmt — emit via %c.
		fmt.printf(
			"    %c\"type\": \"%s\", \"name\": \"%s\", \"value\": \"%s\", %s\"match\": \"%s\", \"field\": \"name\", \"score\": %d%c",
			'{',
			type_str,
			name_j,
			value_j,
			"\"secret\": true, " if r.secret else "",
			match_type_to_string_short(r.match_type),
			r.score,
			'}',
		)
	}
	if len(results) > 0 {
		fmt.println()
	}
	fmt.println("  ],")
	fmt.printfln("  \"count\": %d", len(results))
	fmt.println("}")
}

// search_toml_entries_by_name - Fuzzy search through TOML config entries
// Matches on the name only (never values, OKAMI-208/337). Returns
// scored entries for sorting and display.
search_toml_entries_by_name :: proc(
	entries: []ConfigEntry,
	query: string,
) -> [dynamic]SearchEntry {
	results := make([dynamic]SearchEntry)

	if len(query) == 0 {
		return results
	}

	query_lower := strings.to_lower(query)
	defer delete(query_lower)

	for entry in entries {
		name_score := 0
		name_match_type := MatchType.Fuzzy

		// Lower-case once (strings.to_lower allocates).
		name_lower := strings.to_lower(entry.name)
		defer delete(name_lower)

		// Score name field
		if strings.equal_fold(entry.name, query) {
			name_score = 10000
			name_match_type = .Exact
		} else if strings.has_prefix(name_lower, query_lower) {
			// Prefix match
			name_score = 5000 + fuzzy_score(entry.name, query)
			name_match_type = .Prefix
		} else if strings.contains(name_lower, query_lower) {
			// Substring match
			name_score = 3000 + fuzzy_score(entry.name, query)
			name_match_type = .Substring
		} else if is_acronym_match(entry.name, query) {
			// Acronym match (e.g., frwrks → FIREWORKS)
			name_score = 2000 + fuzzy_score(entry.name, query)
			name_match_type = .Acronym
		} else {
			// General fuzzy match
			name_score = fuzzy_score(entry.name, query)
			name_match_type = .Fuzzy
		}

		score := name_score
		match_type := name_match_type

		if score > 0 {
			append(
				&results,
				SearchEntry{entry = clone_entry(entry), score = score, match_type = match_type},
			)
		}
	}

	if len(results) == 0 {
		return results
	}

	// Sort by score descending
	slice.sort_by(results[:], proc(a, b: SearchEntry) -> bool {
		return a.score > b.score
	})

	// Limit to top 20 results if needed
	if len(results) > 20 {
		// Clean up unused results
		for i in 20 ..< len(results) {
			cleanup_clone(results[i].entry)
		}
		// Create new dynamic with only first 20
		limited := make([dynamic]SearchEntry)
		for i in 0 ..< 20 {
			append(&limited, results[i])
		}
		delete(results)
		return limited
	}

	return results
}

// print_search_results - One table of the matches, best first: name, kind
// (path, alias, const), how it matched, value. ★ marks a strong match, ◆ a
// good one (not under --plain).
print_search_results :: proc(query: string, results: []SearchResult) {
	if len(results) == 0 {
		if !wayu.plain_output {
			fmt.printfln("%sNo matches found for '%s'%s", get_warning(), term_safe(query), RESET)
		}
		return
	}

	table := new_table([]string{"🔍 Name", "Kind", "Match", "Value"})
	defer table_destroy(&table)

	for r in results {
		kind := "path"
		switch r.spec_type {
		case .PATH:
			kind = "path"
		case .ALIAS:
			kind = "alias"
		case .CONSTANT:
			kind = "const"
		}

		match := match_type_to_string_short(r.match_type)
		if !wayu.plain_output {
			if r.score > 1000 {
				match = fmt.tprintf("%s ★", match)
			} else if r.score > 500 {
				match = fmt.tprintf("%s ◆", match)
			}
		}

		// Secret-looking values are masked (OKAMI-208); `wayu const get NAME`
		// prints the real one. A PATH match has no value of its own.
		value := ""
		if r.secret {
			value = SECRET_MASK
		} else if r.value != "" {
			value = mask_secret_value(r.name, r.value)
		}

		table_add_row(&table, []string{r.name, kind, match, value})
	}

	output := table_render(table, get_cli_terminal_width())
	defer delete(output)
	fmt.print(output)
	print_list_footer(
		count_noun(len(results), "match", "matches"),
		"details: wayu <kind> get <name>",
	)
}

// match_type_to_string_short - Short string representation of match type
match_type_to_string_short :: proc(mt: MatchType) -> string {
	switch mt {
	case .Exact:
		return "exact"
	case .Prefix:
		return "prefix"
	case .Substring:
		return "substring"
	case .Acronym:
		return "acronym"
	case .Fuzzy:
		return "fuzzy"
	}
	return ""
}

// print_search_usage - Print usage help for search command
print_search_usage :: proc() {
	spec := find_command_spec_by_name("search")
	help_usage("wayu search <query>", "wayu find <query>", "wayu f <query>")
	help_description(
		"Global fuzzy search across all configurations. Searches across PATH entries, aliases, and environment constants simultaneously using fuzzy matching. Only names match (PATH entries by directory), never values; encrypted and secret-looking values are shown as ********.",
	)
	help_options_panel(spec)
	help_panel(
		"Match types",
		{
			{"exact", "", "Exact name match"},
			{"prefix", "", "Name starts with query"},
			{"substring", "", "Name contains query"},
			{
				"acronym",
				"",
				"Query is in the first letters of the name's words (e.g., 'faak' → 'FIREWORKS_AI_API_KEY')",
			},
			{"fuzzy", "", "General fuzzy character matching"},
		},
	)
	help_panel(
		"Score indicators",
		{
			{"★", "", "High confidence match (score > 1000)"},
			{"◆", "", "Medium confidence match (score > 500)"},
		},
	)
	help_examples(
		"Examples",
		{
			{"Find all entries containing 'git'", "wayu search git"},
			{"Find FIREWORKS_AI_API_KEY by acronym", "wayu find faak"},
			{"Short alias for search", "wayu f api"},
		},
	)
	help_notes("See also", {"'wayu <command> get <name>' for specific value lookup"})
}
