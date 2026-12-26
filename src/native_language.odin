package wayu

import "core:fmt"
import "core:mem/virtual"

// Keep source offsets for function definitions. Their bodies outlive the
// command arena and are parsed with the aliases in effect when invoked.
Native_Parser :: struct {
	input:      ^Native_Stdin,
	session:    ^Native_Session,
	source:     string,
	tokens:     []ShellToken,
	i, depth:   int,
	err:        string,
	incomplete: bool,
	error_line: int,
}

Native_Node_Kind :: enum {
	Simple,
	Function,
	If,
	While,
	Until,
	For_Words,
	For_Positional,
}

Native_Node :: struct {
	kind:                    Native_Node_Kind,
	negate:                  bool,
	line, body_line:         int,
	condition, name, source: string,
	test, body, otherwise:   []Native_Node,
	words:                   []ShellToken,
	pipelines:               []Native_Pipeline,
}

native_parser :: proc(
	s: ^Native_Session,
	source: string,
	stmts: []ShellStatement,
) -> Native_Parser {
	tokens := make([dynamic]ShellToken, context.temp_allocator)
	base := 0
	if s != nil {
		base = max(0, s.location.line - 1)
	}

	for stmt in stmts {
		if stmt.error != "" {
			return {err = stmt.error, error_line = base + stmt.first_line}
		}

		if len(tokens) > 0 && !native_continues(tokens[:]) {
			last := tokens[len(tokens) - 1]
			if last.kind != .Op || (last.op != ";" && last.op != "&") {
				append(
					&tokens,
					ShellToken {
						line = last.line,
						kind = .Op,
						op = ";",
						start = last.end,
						end = last.end,
					},
				)
			}
		}

		for token in stmt.tokens {
			t := token
			t.line += base
			append(&tokens, t)
		}
	}

	return {session = s, source = source, tokens = tokens[:]}
}

native_keyword :: proc(p: ^Native_Parser, delta := 0) -> string {
	if p.i + delta >= len(p.tokens) {
		return ""
	}

	t := p.tokens[p.i + delta]
	if t.kind == .Op {
		return t.op
	}

	if p.source[t.start:t.end] != t.word.text {
		return ""
	}

	return t.word.text
}

native_expect :: proc(p: ^Native_Parser, key: string) -> bool {
	if p.err != "" {
		return false
	}

	// In the stdin completeness pass, a logical line break separates a
	// for header from do. Other required delimiters may be on the next line.
	if p.input != nil && p.i == len(p.tokens) {
		if key == ";" {
			return true
		}

		native_stdin_next(p)
	}

	if native_keyword(p) == key {
		p.i += 1
		return true
	}

	p.err = fmt.tprintf("expected %s", key)
	p.incomplete = p.i == len(p.tokens)
	return false
}

native_required_list :: proc(p: ^Native_Parser) -> []Native_Node {
	body := native_list(p)
	if p.err == "" && len(body) == 0 {
		p.err = "expected a command in shell block"
		p.incomplete = p.i == len(p.tokens)
	}

	return body
}

native_if_body :: proc(p: ^Native_Parser) -> Native_Node {
	node := Native_Node {
		kind = .If,
	}

	node.test = native_required_list(p)
	if !native_expect(p, "then") {
		return node
	}

	node.body = native_required_list(p)
	switch native_keyword(p) {
	case "elif":
		p.i += 1
		next := make([]Native_Node, 1, context.temp_allocator)
		if p.depth >= 128 {
			p.err = "shell blocks nested too deeply"
			return node
		}

		p.depth += 1
		next[0] = native_if_body(p)
		p.depth -= 1
		node.otherwise = next
		return node
	case "else":
		p.i += 1
		node.otherwise = native_required_list(p)
	}

	_ = native_expect(p, "fi")
	return node
}

native_list :: proc(p: ^Native_Parser) -> []Native_Node {
	nodes := make([dynamic]Native_Node, context.temp_allocator)
	p.depth += 1
	defer p.depth -= 1

	if p.depth > 128 {
		p.err = "shell blocks nested too deeply"
		return nil
	}

	condition := ""
	for p.err == "" {
		if p.i == len(p.tokens) && (p.depth == 1 || !native_stdin_next(p)) {
			break
		}

		key := native_keyword(p)
		if key == ";" && p.tokens[p.i].start == p.tokens[p.i].end {
			p.i += 1
			continue
		}

		line := p.tokens[p.i].line
		n: Native_Node
		negate := key == "!"
		if negate {
			p.i += 1
			key = native_keyword(p)
			invalid :=
				p.i == len(p.tokens) || is_shell_var_name(key) && native_keyword(p, 1) == "("
			switch key {
			case ";", "&&", "||", "&", "|", "then", "elif", "else", "fi", "do", "done", "}", "!":
				invalid = true
			}

			if invalid {
				p.err = "expected a command after !"
				break
			}
		}

		switch key {
		case "then", "elif", "else", "fi", "do", "done", "}":
			if condition == "&&" || condition == "||" {
				p.err = "expected a command after conditional operator"
			}

			return nodes[:]
		case "if":
			p.i += 1
			n = native_if_body(p)
		case "while", "until":
			n.kind = .While if key == "while" else .Until
			p.i += 1
			n.test = native_required_list(p)
			if !native_expect(p, "do") {
				break
			}

			n.body = native_required_list(p)
			_ = native_expect(p, "done")
		case "for":
			n.kind = .For_Words
			p.i += 1
			n.name = native_keyword(p)
			if !is_shell_var_name(n.name) {
				p.err = "expected a loop variable"
				p.incomplete = p.i == len(p.tokens)
				break
			}

			p.i += 1
			if native_keyword(p) == "in" {
				p.i += 1
				start := p.i
				for p.i < len(p.tokens) && p.tokens[p.i].kind == .Word {p.i += 1}

				n.words = p.tokens[start:p.i]
			} else {
				n.kind = .For_Positional
			}

			if !native_expect(p, ";") || !native_expect(p, "do") {
				break
			}

			n.body = native_required_list(p)
			_ = native_expect(p, "done")
		case:
			if is_shell_var_name(key) && native_keyword(p, 1) == "(" {
				n.kind = .Function
				n.name = key
				p.i += 2
				if !native_expect(p, ")") {
					break
				}

				if native_keyword(p) == ";" {
					p.i += 1
				}

				if !native_expect(p, "{") {
					break
				}

				n.body_line = p.tokens[p.i - 1].line
				start := p.tokens[p.i - 1].end
				_ = native_required_list(p)
				if !native_expect(p, "}") {
					break
				}

				n.source = p.source[start:p.tokens[p.i - 1].start]
			} else {
				start := p.i
				for p.i < len(p.tokens) {
					t := p.tokens[p.i]
					if t.kind == .Op &&
					   (t.op == ";" || t.op == "&&" || t.op == "||" || t.op == "&") {
						break
					}

					p.i += 1
				}

				if p.i == start {
					p.err = "expected a command"
					break
				}

				raw := p.tokens[start:p.i]
				stmt: ShellStatement
				stmt.tokens = make([dynamic]ShellToken, context.temp_allocator)
				if p.session != nil {
					active := make(map[string]bool, context.temp_allocator)
					head, target := true, false
					if !native_alias_tokens(
						p.session,
						raw,
						&stmt.tokens,
						&active,
						&head,
						&target,
					) {
						p.err = fmt.tprintf(
							"aliases expand to more than %d words or %d levels",
							NATIVE_ALIAS_TOKENS_MAX,
							NATIVE_ALIAS_DEPTH_MAX,
						)
						break
					}
				} else {
					append(&stmt.tokens, ..raw)
				}

				n.kind = .Simple
				n.pipelines, p.err = native_parse([]ShellStatement{stmt})
				if len(n.pipelines) > 0 && native_keyword(p) == "&" {
					if condition == "&&" || condition == "||" {
						p.err = "background conditional lists are unsupported"
					}

					n.pipelines[len(n.pipelines) - 1].background = true
				}
			}
		}

		if p.err != "" {
			break
		}

		if negate {
			if native_keyword(p) == "&" || len(n.pipelines) > 0 && n.pipelines[0].background {
				p.err = "a negated command cannot run in the background"
				break
			}

			if n.kind == .Simple && len(n.pipelines) > 0 {
				// Alias expansion can produce a list. Only its first pipeline is negated.
				n.pipelines[0].negate = true
			} else {
				n.negate = true
			}
		}

		n.line = line
		n.condition = condition
		append(&nodes, n)
		if p.i == len(p.tokens) {
			condition = ""
			continue
		}

		condition = native_keyword(p)
		if condition != ";" && condition != "||" && condition != "&&" && condition != "&" {
			p.err = "expected a command separator"
			break
		}

		if condition == "&" && n.kind != .Simple {
			p.err = "background compound commands are unsupported"
			break
		}

		p.i += 1
		if (condition == "&&" || condition == "||") && p.i == len(p.tokens) {
			p.err = "expected a command"
			p.incomplete = true
		}
	}

	return nodes[:]
}

// scratch: run each node with a temporary allocator of its own, released
// after the node. The outermost list of a script or command line uses it, so
// a long script keeps the memory of one command at a time instead of all of
// them. Whatever outlives a node (variables, definitions, jobs, deferred
// commands) is copied to the heap when stored.
native_run_list :: proc(
	s: ^Native_Session,
	nodes: []Native_Node,
	test_result := false,
	scratch := false,
) {
	arena: virtual.Arena
	scoped := scratch && virtual.arena_init_growing(&arena) == nil
	defer if scoped {
		virtual.arena_destroy(&arena)
	}

	// Set at this scope, not inside an if: a context change lasts only until
	// the end of the block that makes it.
	arena_stop: Fail_Stop
	context.temp_allocator =
		fail_stop_arena(&arena_stop, &arena) if scoped else context.temp_allocator
	for n, index in nodes {
		if scoped {
			virtual.arena_free_all(&arena)
		}
		if native_stop_list(s) {
			return
		}

		if n.condition == "&&" && s.status != 0 || n.condition == "||" && s.status == 0 {
			continue
		}

		s.location.line = n.line
		tested := test_result && index + 1 == len(nodes)
		if index + 1 < len(nodes) {
			next := nodes[index + 1].condition
			tested = next == "&&" || next == "||"
		}

		tested = tested || n.negate
		quiet := s.quiet_failure
		s.quiet_failure = quiet || tested
		native_run_node(s, n, tested, &arena if scoped else nil)
		s.quiet_failure = quiet
		if tested {
			s.unhandled = false
		}

		if n.negate && !native_stop_list(s) {
			s.status = int(s.status == 0)
		}
	}
}

// scratch: the outermost list's arena, freed before each pipeline of a simple
// node (consecutive commands of a script are one node).
native_run_node :: proc(
	s: ^Native_Session,
	n: Native_Node,
	tested: bool,
	scratch: ^virtual.Arena = nil,
) {
	switch n.kind {
	case .Function:
		native_define(s, n.name, n.source, n.body_line)
		s.status = 0
	case .If:
		native_run_list(s, n.test, true)
		if native_stop_list(s) {
			return
		}

		if s.status == 0 {
			native_run_list(s, n.body, tested)
		} else {
			if len(n.otherwise) == 0 {
				s.status = 0
			}
			native_run_list(s, n.otherwise, tested)
		}
	case .While, .Until:
		s.loop_depth += 1
		defer s.loop_depth -= 1

		defer s.loop_action = .None

		arena: virtual.Arena
		if virtual.arena_init_growing(&arena) != nil {
			s.status = 1
			return
		}

		defer virtual.arena_destroy(&arena)

		arena_stop: Fail_Stop
		context.temp_allocator = fail_stop_arena(&arena_stop, &arena)
		status := 0
		for !s.exiting && !s.returning && !s.unhandled {
			virtual.arena_free_all(&arena)
			native_run_list(s, n.test, true)
			if s.loop_action == .Break {
				break
			}

			if s.loop_action == .Continue {
				s.loop_action = .None
				continue
			}

			if native_stop_list(s) {
				return
			}

			if (s.status == 0) != (n.kind == .While) {
				break
			}

			native_run_list(s, n.body)
			status = s.status
			if s.loop_action == .Break {
				break
			}

			s.loop_action = .None
		}

		s.status = status
	case .For_Words, .For_Positional:
		s.loop_depth += 1
		defer s.loop_depth -= 1

		defer s.loop_action = .None

		args := make([dynamic]string, context.temp_allocator)
		if n.kind == .For_Positional {
			append(&args, ..s.positional)
		} else {
			for t in n.words {
				s.expansion_failure = 0
				if !native_arguments(t.word, s, &args) {
					s.status = max(1, s.expansion_failure)
					if !tested {
						s.unhandled = true
						if !s.quiet_failure {
							native_report_failure(s, "loop word expansion")
						}
					}

					return
				}
			}
		}

		// Each iteration's temporary memory is released before the next, as
		// in while loops: a for over 200,000 words kept 48 MB until the loop
		// ended. The words themselves stay in the caller's memory.
		arena: virtual.Arena
		if virtual.arena_init_growing(&arena) != nil {
			s.status = 1
			return
		}

		defer virtual.arena_destroy(&arena)

		arena_stop: Fail_Stop
		context.temp_allocator = fail_stop_arena(&arena_stop, &arena)
		s.status = 0
		for v in args {
			virtual.arena_free_all(&arena)
			native_assign(s, n.name, v)
			native_run_list(s, n.body)
			if s.loop_action == .Break {
				break
			}

			s.loop_action = .None
			if native_stop_list(s) {
				return
			}
		}
	case .Simple:
		for p, i in n.pipelines {
			if native_stop_list(s) {
				return
			}

			if scratch != nil {
				virtual.arena_free_all(scratch)
			}

			if p.condition == "&&" && s.status != 0 || p.condition == "||" && s.status == 0 {
				continue
			}

			checked := tested
			if i + 1 < len(n.pipelines) {
				next := n.pipelines[i + 1].condition
				checked = next == "&&" || next == "||"
			}

			checked = checked || p.negate
			previous, quiet := s.tested_status, s.quiet_failure
			s.tested_status = checked
			s.quiet_failure = quiet || p.negate
			s.status = native_pipeline(s, p)
			s.tested_status, s.quiet_failure = previous, quiet
			if p.negate && !native_stop_list(s) {
				s.status = int(s.status == 0)
			}

			if s.status != 0 && !checked && !native_stop_list(s) {
				s.unhandled = true
				if !s.quiet_failure {
					stage := clamp(s.failed_stage, 0, len(p.commands) - 1)
					s.location.line = p.commands[stage].line
					name := "assignment"
					for word in p.commands[stage].words {
						if !native_assignment(word) {
							name = word.text
							break
						}
					}

					if s.expansion_failure != 0 {
						name = "command substitution"
					}

					native_report_failure(s, name)
				}

				return
			}
		}
	}
}
