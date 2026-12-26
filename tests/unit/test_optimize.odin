// test_optimize.odin - `wayu optimize` (OKAMI-373/374): the rc-line
// classifier, the block-aware scan, the PATH/fpath merge order, the
// entries.json fpath/generators sections, and `config scan` block
// detection.

package test_wayu

import wayu "../../src"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
OptCase :: struct {
	line:   string,
	shell:  wayu.ShellType,
	kind:   wayu.RcKind,
	detail: string, // GENERATOR: "cmd|args"; PATH/FPATH: "pre|post" (comma-joined); ALIAS/ENV: "name=value"; KEEP: in the reason
}

@(private = "file")
opt_ctx :: proc(
	shell: wayu.ShellType,
	known: []string = nil,
	interactive := true,
) -> wayu.RcContext {
	return wayu.RcContext{shell = shell, interactive = interactive, known_vars = known}
}

@(private = "file")
opt_detail :: proc(c: wayu.RcClass) -> string {
	#partial switch c.kind {
	case .GENERATOR:
		return fmt.tprintf("%s|%s", c.cmd, c.args)
	case .PATH, .FPATH:
		return fmt.tprintf(
			"%s|%s",
			strings.join(c.prepend, ",", context.temp_allocator),
			strings.join(c.appends, ",", context.temp_allocator),
		)
	case .ALIAS, .ENV:
		return fmt.tprintf("%s=%s", c.name, c.value)
	}
	return ""
}

@(test)
test_optimize_classifier_table :: proc(t: ^testing.T) {
	cases := []OptCase {
		// Generators (zsh/bash): installer completion / init lines.
		{"source <(ng completion script)", .ZSH, .GENERATOR, "ng|completion script"},
		{"source <(grok completion zsh)", .ZSH, .GENERATOR, "grok|completion zsh"},
		{". <(opencode completion)", .ZSH, .GENERATOR, "opencode|completion"},
		{
			"  source <(kubectl completion zsh)   # kubectl",
			.ZSH,
			.GENERATOR,
			"kubectl|completion zsh",
		},
		{`eval "$(starship init zsh)"`, .ZSH, .GENERATOR, "starship|init zsh"},
		{`eval "$(zoxide init zsh --cmd cd)"`, .ZSH, .GENERATOR, "zoxide|init zsh --cmd cd"},
		{`eval "$(brew shellenv)"`, .ZSH, .GENERATOR, "brew|shellenv"},
		{`eval "$(pyenv init -)"`, .ZSH, .GENERATOR, "pyenv|init -"},
		{`eval "$(pyenv virtualenv-init -)"`, .ZSH, .GENERATOR, "pyenv|virtualenv-init -"},
		{`eval "$(conda shell.zsh hook 2>/dev/null)"`, .ZSH, .GENERATOR, "conda|shell.zsh hook"},
		{`eval "$(direnv hook zsh)"`, .ZSH, .GENERATOR, "direnv|hook zsh"},
		{`eval "$(mise activate zsh)"`, .ZSH, .GENERATOR, "mise|activate zsh"},
		{"source <(kubectl completion bash)", .BASH, .GENERATOR, "kubectl|completion bash"},
		{`eval "$(/opt/homebrew/bin/brew shellenv)"`, .ZSH, .KEEP, ""},
		{"eval $(thefuck --alias)", .ZSH, .KEEP, ""},
		{`eval "$(fnm env --use-on-cd)"`, .ZSH, .KEEP, ""},
		{`eval "$(wayu export --eval)"`, .ZSH, .KEEP, ""},
		{"source <(cmd init $(other))", .ZSH, .KEEP, ""},
		{"source <(tool completion zsh | sed s/a/b/)", .ZSH, .KEEP, ""},
		{"# source <(kubectl completion zsh)", .ZSH, .KEEP, ""},
		{"source ~/.nvm/nvm.sh", .ZSH, .KEEP, ""},
		{`[ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"`, .ZSH, .KEEP, ""},
		{`[[ -x /usr/bin/zoxide ]] && eval "$(zoxide init zsh)"`, .ZSH, .KEEP, ""},
		{`source "${WAYU_DATA_DIR:-$HOME/.local/share/wayu}/init.zsh"`, .ZSH, .KEEP, ""},
		// fpath (zsh only)
		{"fpath=(~/.grok/completions/zsh $fpath)", .ZSH, .FPATH, "$HOME/.grok/completions/zsh|"},
		{
			`fpath=($HOME/.docker/completions "${fpath[@]}")`,
			.ZSH,
			.FPATH,
			"$HOME/.docker/completions|",
		},
		{"fpath=($fpath /opt/x/share/zsh)", .ZSH, .KEEP, "appends"},
		// A dir with glob characters stays in the rc (the store refuses it).
		{"fpath=(/opt/*/zsh $fpath)", .ZSH, .KEEP, ""},
		{"fpath+=(/opt/x/completions)", .ZSH, .KEEP, "appends"},
		{"fpath+=/opt/y/completions", .ZSH, .KEEP, "appends"},
		{"fpath=(/only/this)", .ZSH, .KEEP, ""},
		{"fpath=(~/.x $fpath)", .BASH, .KEEP, ""},
		// compinit (zsh only)
		{"autoload -Uz compinit && compinit", .ZSH, .COMPINIT, ""},
		{"autoload -U compinit; compinit -C", .ZSH, .COMPINIT, ""},
		{"compinit -i -d ~/.zcompdump", .ZSH, .COMPINIT, ""},
		{"autoload -Uz compinit", .ZSH, .COMPINIT, ""},
		{"autoload -U +X bashcompinit && bashcompinit", .ZSH, .KEEP, ""},
		{"autoload -Uz compinit && compinit && echo done", .ZSH, .KEEP, ""},
		{"compinit", .BASH, .KEEP, ""},
		// PATH
		{`export PATH="$HOME/.grok/bin:$PATH"`, .ZSH, .PATH, "$HOME/.grok/bin|"},
		{"export PATH=$PATH:$HOME/.lmstudio/bin", .ZSH, .KEEP, "appends"},
		{`PATH="/opt/a/bin:/opt/b/bin:$PATH"`, .BASH, .PATH, "/opt/a/bin,/opt/b/bin|"},
		{`export PATH="${PATH}:/opt/c"`, .BASH, .KEEP, "appends"},
		{"path=(~/bin $path)", .ZSH, .PATH, "$HOME/bin|"},
		{"export PATH=/usr/bin:/bin", .ZSH, .KEEP, ""},
		{`export PATH="$(go env GOPATH)/bin:$PATH"`, .ZSH, .KEEP, ""},
		{`export PATH="$BUN_INSTALL/bin:$PATH"`, .ZSH, .KEEP, ""},
		{`export PATH=":$PATH"`, .ZSH, .KEEP, ""},
		// Aliases
		{"alias ll='ls -la'", .ZSH, .ALIAS, "ll=ls -la"},
		{`alias gs="git status"`, .BASH, .ALIAS, "gs=git status"},
		{`alias h=htop`, .ZSH, .ALIAS, "h=htop"},
		{`alias x="cd $HOME"`, .ZSH, .KEEP, ""},
		{"alias -g G='| grep'", .ZSH, .KEEP, ""},
		{"alias a=b c=d", .ZSH, .KEEP, ""},
		{"alias", .ZSH, .KEEP, ""},
		// Constants
		{"export EDITOR=nvim", .ZSH, .ENV, "EDITOR=nvim"},
		{"export GOPATH=~/go", .ZSH, .ENV, "GOPATH=$HOME/go"},
		{`export NVM_DIR="$HOME/.nvm"`, .ZSH, .ENV, "NVM_DIR=$HOME/.nvm"},
		{`export X='$HOME'`, .ZSH, .KEEP, ""},
		{`export X="$(date)"`, .ZSH, .KEEP, ""},
		{"export WAYU_DATA_DIR=/x", .ZSH, .KEEP, ""},
		{"export ZDOTDIR=$HOME/.config/zsh", .ZSH, .KEEP, ""},
		{"export A=1 B=2", .ZSH, .KEEP, ""},
		{"export EDITOR", .ZSH, .KEEP, ""},
		{"EDITOR=vim", .ZSH, .KEEP, ""},
		{"if true; then export X=1; fi", .ZSH, .KEEP, ""},
		// fish
		{"zoxide init fish | source", .FISH, .GENERATOR, "zoxide|init fish"},
		{"starship init fish | source", .FISH, .GENERATOR, "starship|init fish"},
		{"set -gx EDITOR nvim", .FISH, .ENV, "EDITOR=nvim"},
		{"set -Ux EDITOR nvim", .FISH, .KEEP, ""},
		{"set -g fish_greeting", .FISH, .KEEP, ""},
		{"set -gx PATH $HOME/.cargo/bin $PATH", .FISH, .PATH, "$HOME/.cargo/bin|"},
		{"fish_add_path ~/.local/bin", .FISH, .PATH, "$HOME/.local/bin|"},
		{"fish_add_path -a /opt/x/bin", .FISH, .KEEP, "appends"},
		{"alias ll 'ls -la'", .FISH, .ALIAS, "ll=ls -la"},
		{"alias ll='ls -la'", .FISH, .ALIAS, "ll=ls -la"},
		{"if status is-interactive; zoxide init fish | source; end", .FISH, .KEEP, ""},
	}
	for c in cases {
		got := wayu.rc_classify_line(c.line, opt_ctx(c.shell))
		if !testing.expectf(
			t,
			got.kind == c.kind,
			"%q (%v): kind %v, want %v (reason: %s)",
			c.line,
			c.shell,
			got.kind,
			c.kind,
			got.reason,
		) {
			continue
		}
		if c.kind == .KEEP {
			testing.expectf(
				t,
				strings.contains(got.reason, c.detail),
				"%q: reason %q, want %q in it",
				c.line,
				got.reason,
				c.detail,
			)
		} else if len(c.detail) > 0 {
			testing.expectf(
				t,
				opt_detail(got) == c.detail,
				"%q: %q, want %q",
				c.line,
				opt_detail(got),
				c.detail,
			)
		}
	}
	free_all(context.temp_allocator)
}

@(test)
test_optimize_classifier_context :: proc(t: ^testing.T) {
	// Generators only move from the interactive rc file.
	c := wayu.rc_classify_line(
		"source <(ng completion script)",
		opt_ctx(.ZSH, interactive = false),
	)
	testing.expect_value(t, c.kind, wayu.RcKind.KEEP)
	// A variable wayu defines may be referenced.
	known := []string{"BUN_INSTALL"}
	c = wayu.rc_classify_line(`export PATH="$BUN_INSTALL/bin:$PATH"`, opt_ctx(.ZSH, known))
	testing.expect_value(t, c.kind, wayu.RcKind.PATH)
	testing.expect_value(t, opt_detail(c), "$BUN_INSTALL/bin|")
	// Secret-looking constants are marked secret; with variables they stay.
	c = wayu.rc_classify_line(
		"export OPENAI_API_KEY=sk-abcdefghijklmnopqrstuvwxyz0123456789",
		opt_ctx(.ZSH),
	)
	testing.expect_value(t, c.kind, wayu.RcKind.ENV)
	testing.expect(t, c.secret, "API key is secret")
	c = wayu.rc_classify_line(`export GITHUB_TOKEN="$HOME/x"`, opt_ctx(.ZSH))
	testing.expect_value(t, c.kind, wayu.RcKind.KEEP)
	free_all(context.temp_allocator)
}

@(test)
test_optimize_scan_blocks_and_loader :: proc(t: ^testing.T) {
	content := `export EARLY=1
source "${WAYU_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/wayu}/init.zsh"
export BUN_INSTALL="$HOME/.bun"
export PATH="$BUN_INSTALL/bin:$PATH"
if [[ -f ~/.x ]]; then
  export INSIDE=1
  alias inside=yes
fi
foo() {
  export IN_FUNC=1
}
case $OSTYPE in
  darwin*) alias open1=open ;;
  linux*)
    alias open2=xdg-open
    ;;
esac
for f in a b; do
  export LOOPED=1
done
# >>> conda initialize >>>
__conda_setup="$('/opt/conda/bin/conda' 'shell.zsh' 'hook' 2> /dev/null)"
if [ $? -eq 0 ]; then
    eval "$__conda_setup"
fi
unset __conda_setup
# <<< conda initialize <<<
export PATH="$HOME/a:\
$PATH"
alias after=yes
`
	ctx := opt_ctx(.ZSH)
	scan := wayu.rc_scan_content(content, &ctx, false)
	testing.expect(t, scan.loaded, "loader found")
	testing.expect_value(t, scan.loader_line, 2)
	names := make([dynamic]string, context.temp_allocator)
	for f in scan.findings {
		append(
			&names,
			fmt.tprintf(
				"%d-%d:%v:%s",
				f.first_line,
				f.last_line,
				f.class.kind,
				opt_detail(f.class),
			),
		)
	}
	want := []string {
		"3-3:ENV:BUN_INSTALL=$HOME/.bun",
		"4-4:PATH:$BUN_INSTALL/bin|",
		"28-29:PATH:$HOME/a|",
		"30-30:ALIAS:after=yes",
	}
	testing.expectf(t, len(names) == len(want), "findings %v, want %v", names[:], want)
	for w, i in want {
		if i < len(names) {
			testing.expect_value(t, names[i], w)
		}
	}

	// Nothing before the loader moves; without a loader nothing moves.
	ctx2 := opt_ctx(.ZSH)
	s2 := wayu.rc_scan_content("export EDITOR=nvim\nalias ll=ls\n", &ctx2, false)
	testing.expect(t, !s2.loaded, "no loader")
	testing.expect_value(t, len(s2.findings), 0)
	// A file after the loader's file: everything top-level is a candidate.
	s3 := wayu.rc_scan_content("export EDITOR=nvim\n", &ctx2, true)
	testing.expect_value(t, len(s3.findings), 1)
	// An unreadable statement (here-document) stops the scan.
	s4 := wayu.rc_scan_content("alias a=b\ncat <<EOF\nalias x=y\nEOF\nalias c=d\n", &ctx2, true)
	testing.expect_value(t, len(s4.findings), 1)
	free_all(context.temp_allocator)
}

// The findings of `lines` scanned after a loader line, as
// "first-last:KIND:detail" joined by spaces (the loader is line 1).
@(private = "file")
opt_scan :: proc(shell: wayu.ShellType, lines: ..string) -> string {
	loader := `source "${WAYU_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/wayu}/init.zsh"`
	if shell == .FISH {
		loader = "source ~/.local/share/wayu/init.fish"
	}

	body := strings.join(lines, "\n", context.temp_allocator)
	content := fmt.tprintf("%s\n%s\n", loader, body)
	ctx := opt_ctx(shell)
	return opt_findings(wayu.rc_scan_content(content, &ctx, false))
}

// A scan's findings, as "first-last:KIND:detail" joined by spaces.
@(private = "file")
opt_findings :: proc(scan: wayu.RcScan) -> string {
	out := make([dynamic]string, context.temp_allocator)
	for f in scan.findings {
		append(
			&out,
			fmt.tprintf(
				"%d-%d:%v:%s",
				f.first_line,
				f.last_line,
				f.class.kind,
				opt_detail(f.class),
			),
		)
	}

	return strings.join(out[:], " ", context.temp_allocator)
}

// Only whole top-level statements move: not a line that continues the
// previous one, nor a line of a function or loop body.
@(test)
test_optimize_scan_keeps_partial_statements :: proc(t: ^testing.T) {
	expect :: proc(
		t: ^testing.T,
		want: string,
		shell: wayu.ShellType,
		lines: ..string,
		loc := #caller_location,
	) {
		got := opt_scan(shell, ..lines)
		testing.expectf(t, got == want, "%v %q: %q, want %q", shell, lines, got, want, loc = loc)
	}

	// 1, 2: the previous line's `&&`, `||` or `|` is still open.
	expect(
		t,
		"4-4:ALIAS:after1=ls",
		.ZSH,
		"[[ -d /x ]] &&",
		"  export ONLY_IF_DIR=yes",
		"alias after1=ls",
	)
	expect(t, "", .ZSH, "true ||", "export A=1")
	expect(t, "", .ZSH, "echo x |", "alias y=z")
	expect(t, "", .ZSH, "echo x |&", "alias y=z")
	expect(t, "", .ZSH, "a &&", "b &&", "export C=1")
	expect(t, "", .ZSH, "a && # why", "", "  # note", "export C=1")
	// The line that opens the chain is part of it too.
	expect(t, "4-4:ALIAS:z=ls", .ZSH, "autoload -Uz compinit &&", "  compinit -C", "alias z=ls")

	// 3: a quoted brace is text.
	expect(
		t,
		"6-6:ALIAS:after2=ls",
		.ZSH,
		"f() {",
		`  echo "}"`,
		"  export INSIDE=1",
		"}",
		"alias after2=ls",
	)
	expect(t, "", .ZSH, "f() {", `  echo \}`, "  export INSIDE=1", "}")
	expect(t, "3-3:ENV:TOP=1", .ZSH, "echo '{'", "export TOP=1")

	// 4: the function's body is the next statement.
	expect(t, "4-4:ALIAS:after3=ls", .ZSH, "g()", "  export BODY=1", "alias after3=ls")
	expect(t, "", .ZSH, "function h", "  export BODY2=1")
	expect(t, "", .BASH, "function h ()", "  export BODY2=1")
	expect(t, "6-6:ENV:B=1", .BASH, "g()", "{", "  export A=1", "}", "export B=1")
	// An empty array is not a function header.
	expect(t, "3-3:ALIAS:after4=ls", .ZSH, "plugins=()", "alias after4=ls")

	// 5: zsh `foreach ... end`; ordinary words in bash.
	loop := []string{"foreach d (a b)", "  export IN_LOOP=1", "end", "export AFTER=1"}

	expect(t, "5-5:ENV:AFTER=1", .ZSH, ..loop)
	expect(t, "3-3:ENV:IN_LOOP=1 5-5:ENV:AFTER=1", .BASH, ..loop)
	// `end` closes nothing but a `foreach`.
	expect(t, "", .ZSH, "case $1 in", "  end)", "    export IN_CASE=1", "    ;;", "esac")

	// 6: fish blocks.
	expect(t, "5-5:ENV:TOP=1", .FISH, "if true", "  set -gx IN_IF 1", "end", "set -gx TOP 1")

	// 7: bash reads `}` as a closing brace only where a command starts; zsh
	// reads a lone one as a closing brace anywhere.
	brace := []string{"f() {", "  echo }", "  export INSIDE=1", "}", "alias after=ls"}

	expect(t, "6-6:ALIAS:after=ls", .BASH, ..brace)
	expect(t, "4-4:ENV:INSIDE=1 6-6:ALIAS:after=ls", .ZSH, ..brace)
	expect(t, "3-3:ALIAS:after=ls", .BASH, "f() { echo hi; }", "alias after=ls")
	expect(t, "3-3:ALIAS:after=ls", .BASH, "{ export A=1; }", "alias after=ls")

	// 8: bash closes the block here too (checked with 3.2.57 and 5.3.9).
	closed := []string {
		"f() { if true; then echo hi; fi }",
		"f() { for i in 1; do echo $i; done }",
		"f() { case x in x) echo c;; esac }",
		"f() { { echo in; } }",
		"function f { { echo in; } }",
		"f() { (echo sub) }",
		"f() { echo a & }",
		// bash 3.2 rejects these two texts; 5.3 closes the function.
		"f() { [[ -n x ]] }",
		"f() { (( 1 )) }",
	}

	for line in closed {
		expect(t, "3-3:ALIAS:after=ls", .BASH, line, "alias after=ls")
	}

	// 9: here both read `}` as an ordinary word (`a=(1) }`: they run it as a
	// command), so the line after it is still in the function.
	word := []string {
		"a=(1) }",
		"cat <(echo p) }",
		"echo x > }",
		"echo x > done",
		"case x in }) echo brace ;; esac",
		"x=1 }",
		"echo [[ a ]] }",
		"echo fi }",
		"[[ a == } || } == } ]]",
	}

	for line in word {
		first := strings.concatenate({"f() { ", line}, context.temp_allocator)
		expect(t, "5-5:ALIAS:after=ls", .BASH, first, "export INSIDE=1", "}", "alias after=ls")
	}

	// The same over several lines: array elements, and words of `[[ ... ]]`.
	expect(
		t,
		"8-8:ALIAS:after=ls",
		.BASH,
		"f() {",
		"a=(",
		"}",
		")",
		"export INSIDE=1",
		"}",
		"alias after=ls",
	)
	expect(
		t,
		"7-7:ALIAS:after=ls",
		.BASH,
		"f() {",
		"[[ -n a &&",
		"} ]]",
		"export INSIDE=1",
		"}",
		"alias after=ls",
	)
	// Both print `{ } }`. The scan counts every `{`, so the function never
	// ends for it: the block stays open.
	expect(t, "", .BASH, "f() { echo { } }", "export INSIDE=1", "}", "alias after=ls")
	// Both close the function at `) }`, but the scan can't tell that `)` from
	// the one of a `<(` opened on an earlier line: the block stays open.
	expect(t, "", .BASH, "f() {", "(", "echo a", ") }", "alias after=ls")
	free_all(context.temp_allocator)
}

// Lines move only when the statement that loads wayu runs in every shell
// that reads the file: at the top level, with no condition but that the
// file exists.
@(test)
test_optimize_loader_must_be_plain :: proc(t: ^testing.T) {
	I :: `"${WAYU_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/wayu}/init.zsh"`
	Case :: struct {
		loader: string,
		shell:  wayu.ShellType,
		plain:  bool,
	}

	cases := []Case {
		{"source " + I, .ZSH, true},
		{". ~/.local/share/wayu/init.zsh", .ZSH, true},
		{"builtin source " + I, .ZSH, true},
		{`eval "$(wayu export --eval)"`, .ZSH, true},
		{"[ -f ~/.local/share/wayu/init.zsh ] && source ~/.local/share/wayu/init.zsh", .ZSH, true},
		{"[[ -r ~/.local/share/wayu/init.bash ]] && . ~/.local/share/wayu/init.bash", .BASH, true},
		{
			"test -e ~/.local/share/wayu/init.zsh && source ~/.local/share/wayu/init.zsh",
			.ZSH,
			true,
		},
		{wayu.bootstrap_source_line("fish"), .FISH, true},
		{"source ~/.local/share/wayu/init.fish", .FISH, true},
		{`eval $(wayu export --eval)`, .ZSH, true},
		{"eval \"`wayu export --eval`\"", .ZSH, true},
		{`eval 'source ~/.local/share/wayu/init.zsh'`, .ZSH, false},
		{`eval "[[ -n $X ]] && source ~/.local/share/wayu/init.zsh"`, .ZSH, false},
		{`eval "$([[ -n $X ]] && wayu export --eval)"`, .ZSH, false},
		{`eval '$(wayu export --eval)'`, .ZSH, false},
		{`[[ -n "$LOAD_WAYU" ]] && source ` + I, .ZSH, false},
		{"[ -f ~/.other ] && source " + I, .ZSH, false},
		// The quoted `~` is not expanded: the test is never true.
		{
			`[ -f "~/.local/share/wayu/init.zsh" ] && source ~/.local/share/wayu/init.zsh`,
			.ZSH,
			false,
		},
		{"zsh-defer source " + I, .ZSH, false},
		{"if [[ -o interactive ]]; then source " + I + "; fi", .ZSH, false},
		{"if true; then\n  source " + I + "\nfi", .ZSH, false},
		{"true &&\n  source " + I, .ZSH, false},
		{"source " + I + "; alias same=1", .ZSH, false},
		{"if status is-interactive; source ~/.local/share/wayu/init.fish; end", .FISH, false},
	}

	for c in cases {
		ctx := opt_ctx(c.shell)
		content := fmt.tprintf("%s\nalias a=1\n", c.loader)
		scan := wayu.rc_scan_content(content, &ctx, false)
		testing.expectf(t, scan.loaded, "%q: loads wayu", c.loader)
		testing.expectf(t, scan.plain == c.plain, "%q: plain %v", c.loader, scan.plain)
		line := strings.count(c.loader, "\n") + 2
		want := fmt.tprintf("%d-%d:ALIAS:a=1", line, line) if c.plain else ""
		got := opt_findings(scan)
		testing.expectf(t, got == want, "%q: %q, want %q", c.loader, got, want)
	}

	free_all(context.temp_allocator)
}

// wayu puts its directories in front of the shell's, so a line that appends
// one stays in the rc file.
@(test)
test_optimize_appended_dirs_stay :: proc(t: ^testing.T) {
	cases := []OptCase {
		{`export PATH="$HOME/a/bin:$PATH"`, .ZSH, .PATH, ""},
		{`export PATH="$PATH:$HOME/a/bin"`, .ZSH, .KEEP, ""},
		{`export PATH="/a:$PATH:/b"`, .ZSH, .KEEP, ""},
		{"path+=(/a)", .ZSH, .KEEP, ""},
		{"path=(/a $path)", .ZSH, .PATH, ""},
		{"fpath=(~/c $fpath)", .ZSH, .FPATH, ""},
		{"fpath+=(~/c)", .ZSH, .KEEP, ""},
		{"fpath=($fpath ~/c)", .ZSH, .KEEP, ""},
		{"FPATH=$FPATH:$HOME/c", .ZSH, .KEEP, ""},
		{"fish_add_path /a", .FISH, .PATH, ""},
		{"fish_add_path --append /a", .FISH, .KEEP, ""},
		{"set -gx PATH $PATH /a", .FISH, .KEEP, ""},
		{"set -gx PATH /a $PATH", .FISH, .PATH, ""},
	}

	for c in cases {
		got := wayu.rc_classify_line(c.line, opt_ctx(c.shell))
		testing.expectf(t, got.kind == c.kind, "%q: kind %v, want %v", c.line, got.kind, c.kind)
		if c.kind == .KEEP {
			testing.expectf(
				t,
				strings.contains(got.reason, "appends"),
				"%q: reason %q",
				c.line,
				got.reason,
			)
		}
	}

	free_all(context.temp_allocator)
}

// A line moves only from a file whose readers all loaded wayu before it.
@(test)
test_optimize_file_covered :: proc(t: ^testing.T) {
	Case :: struct {
		shell:        wayu.ShellType,
		loader, file: string,
		covered:      bool,
	}

	cases := []Case {
		// The loader's own file.
		{.ZSH, "/h/.zshrc", "/h/.zshrc", true},
		{.ZSH, "/h/.zlogin", "/h/.zlogin", true},
		{.BASH, "/h/.bashrc", "/h/.bashrc", true},
		{.BASH, "/h/.bash_profile", "/h/.bash_profile", true},
		// Every zsh reads .zshenv first.
		{.ZSH, "/h/.zshenv", "/h/.zprofile", true},
		{.ZSH, "/h/.zshenv", "/h/.zshrc", true},
		{.ZSH, "/h/.zshenv", "/h/.zlogin", true},
		{.ZSH, "/h/.zshenv", "/h/zdot/.zshenv", true},
		{.ZSH, "/h/.zshenv", "/h/zdot/.zshrc", true},
		{.ZSH, "/h/zdot/.zshenv", "/h/zdot/.zshrc", true},
		// Login shells read both.
		{.ZSH, "/h/.zprofile", "/h/.zlogin", true},
		{.ZSH, "/h/.zprofile", "/h/.zshrc", false},
		{.ZSH, "/h/.zshrc", "/h/.zlogin", false},
		// No two bash files are read by the same shells.
		{.BASH, "/h/.bash_profile", "/h/.bashrc", false},
		{.BASH, "/h/.bash_login", "/h/.bashrc", false},
		{.BASH, "/h/.profile", "/h/.bashrc", false},
		{.BASH, "/h/.bash_profile", "/h/.profile", false},
		// Every fish reads every file.
		{.FISH, "/h/conf.d/a.fish", "/h/conf.d/b.fish", true},
		{.FISH, "/h/conf.d/a.fish", "/h/config.fish", true},
	}

	for c in cases {
		testing.expectf(
			t,
			wayu.optimize_file_covered(c.shell, c.loader, c.file) == c.covered,
			"%v: loader %s, file %s: want %v",
			c.shell,
			c.loader,
			c.file,
			c.covered,
		)
	}
}

// A line whose entry entries.json would refuse stays in the rc file.
@(test)
test_optimize_keeps_what_the_store_refuses :: proc(t: ^testing.T) {
	c := wayu.rc_classify_line(`alias time="command time -p"`, opt_ctx(.ZSH))
	testing.expect_value(t, c.kind, wayu.RcKind.KEEP)
	testing.expectf(t, strings.contains(c.reason, "reserved word"), "reason: %s", c.reason)

	c = wayu.rc_classify_line("alias ok1=ls", opt_ctx(.ZSH))
	testing.expect_value(t, c.kind, wayu.RcKind.ALIAS)

	c = wayu.rc_classify_line(`export PATH="/a:b/c:$PATH"`, opt_ctx(.ZSH))
	testing.expect_value(t, c.kind, wayu.RcKind.PATH)
	testing.expect_value(t, opt_detail(c), "/a,b/c|")

	c = wayu.rc_classify_line(`export PATH=$'/a\nb':$PATH`, opt_ctx(.ZSH))
	testing.expect_value(t, c.kind, wayu.RcKind.KEEP)

	// A dir named twice on one line is one entry, not a refused duplicate.
	c = wayu.rc_classify_line("fpath=(/a /a $fpath)", opt_ctx(.ZSH))
	testing.expect_value(t, c.kind, wayu.RcKind.FPATH)
	c = wayu.rc_classify_line("export PATH=/a:/a:$PATH", opt_ctx(.ZSH))
	testing.expect_value(t, c.kind, wayu.RcKind.PATH)
	free_all(context.temp_allocator)
}

@(test)
test_optimize_scan_fish_blocks :: proc(t: ^testing.T) {
	content := `if status is-interactive
    starship init fish | source
else if test -n "$X"
    set -gx IN_ELSE 1
end
function f
    set -gx IN_FUNC 1
end
zoxide init fish | source
set -gx EDITOR nvim
`
	ctx := opt_ctx(.FISH)
	findings := wayu.rc_scan_content(content, &ctx, true).findings
	testing.expect_value(t, len(findings), 2)
	if len(findings) == 2 {
		testing.expect_value(t, findings[0].first_line, 9)
		testing.expect_value(t, findings[1].class.kind, wayu.RcKind.ENV)
	}
	free_all(context.temp_allocator)
}

@(test)
test_optimize_merge_dirs_order :: proc(t: ^testing.T) {
	keep :: proc(d: []string) -> []string {
		out := make([]string, len(d), context.temp_allocator)
		copy(out, d)
		return out
	}
	pre :: proc(d: ..string) -> wayu.RcClass {return wayu.RcClass{kind = .PATH, prepend = keep(d)}}
	join :: proc(l: []string) -> string {return strings.join(l, ",", context.temp_allocator)}

	// Later prepends end up further in front, ahead of wayu's own dirs.
	out, ch := wayu.optimize_merge_dirs({"/w1", "/w2"}, {pre("/a"), pre("/b")})
	testing.expect(t, ch, "changed")
	testing.expect_value(t, join(out), "/b,/a,/w1,/w2")
	// One line's dirs keep their order.
	out, _ = wayu.optimize_merge_dirs({"/w1"}, {pre("/a", "/b")})
	testing.expect_value(t, join(out), "/a,/b,/w1")
	// Prepending a wayu dir moves it to the front.
	out, _ = wayu.optimize_merge_dirs({"/w1", "/w2"}, {pre("/w2")})
	testing.expect_value(t, join(out), "/w2,/w1")
	// `~/x` and `$HOME/x` are the same entry.
	out, ch = wayu.optimize_merge_dirs({"~/bin"}, {pre("$HOME/bin")})
	testing.expect(t, !ch, "same dir")
	free_all(context.temp_allocator)
}

@(test)
test_entries_fpath_generators_round_trip :: proc(t: ^testing.T) {
	store := wayu.EntryStore {
		version = wayu.ENTRIES_FORMAT_VERSION,
	}
	defer wayu.entries_store_destroy(&store)
	append(&store.fpath, strings.clone("$HOME/.grok/completions/zsh"))
	append(
		&store.generators,
		wayu.StoreGenerator {
			strings.clone("zsh"),
			strings.clone("ng"),
			strings.clone("completion script"),
		},
	)
	text := wayu.entries_serialize(&store)
	defer delete(text)
	back, err, ok := wayu.entries_parse(text)
	defer wayu.entries_store_destroy(&back)
	testing.expectf(t, ok, "parse: %s\n%s", err, text)
	testing.expect_value(t, len(back.fpath), 1)
	testing.expect_value(t, len(back.generators), 1)
	if len(back.generators) == 1 {
		testing.expect_value(t, back.generators[0].args, "completion script")
	}

	// Empty sections are not written (unchanged files for existing stores).
	empty := wayu.EntryStore {
		version = wayu.ENTRIES_FORMAT_VERSION,
	}
	et := wayu.entries_serialize(&empty)
	defer delete(et)
	testing.expect(
		t,
		!strings.contains(et, "fpath") && !strings.contains(et, "generators"),
		"no empty sections",
	)

	// Strict: a bad shell or duplicate is a config error.
	_, e1, ok1 := wayu.entries_parse(
		`{"version": 1, "generators": [{"shell": "tcsh", "cmd": "x", "args": "init"}]}`,
	)
	testing.expectf(t, !ok1, "bad shell rejected (%s)", e1)
	_, _, ok2 := wayu.entries_parse(`{"version": 1, "fpath": ["/a", "/a"]}`)
	testing.expect(t, !ok2, "duplicate fpath rejected")
	_, _, ok3 := wayu.entries_parse(
		`{"version": 1, "generators": [{"shell": "zsh", "cmd": "a b", "args": ""}]}`,
	)
	testing.expect(t, !ok3, "bad cmd rejected")
	free_all(context.temp_allocator)
}

@(test)
test_optimize_new_content_and_diff :: proc(t: ^testing.T) {
	content := "a\nb\nalias x=y\nc\n"
	f := wayu.OptimizeFile {
		path     = "/tmp/rc",
		content  = content,
		findings = []wayu.RcFinding{{3, 3, wayu.RcClass{kind = .ALIAS, name = "x", value = "y"}}},
	}
	testing.expect_value(t, wayu.optimize_new_content(f), "a\nb\nc\n")
	d := wayu.optimize_file_diff(f)
	testing.expectf(
		t,
		strings.contains(d, "@@ -3,1 +2,0 @@") &&
		!strings.contains(d, "-alias x=y") &&
		!strings.contains(d, "\n c") &&
		strings.contains(d, wayu.SECRET_MASK),
		"diff:\n%s",
		d,
	)
	free_all(context.temp_allocator)
}

@(test)
test_config_scan_detects_marked_blocks :: proc(t: ^testing.T) {
	content := `# >>> conda initialize >>>
# !! Contents within this block are managed by 'conda init' !!
__conda_setup="$('/opt/conda/bin/conda' 'shell.zsh' 'hook' 2> /dev/null)"

unset __conda_setup
# <<< conda initialize <<<

alias ll='ls -la'
`
	blocks := wayu.detect_rc_script_blocks_in(content)
	defer {
		for b in blocks {delete(b)}
		delete(blocks)
	}
	testing.expect_value(t, len(blocks), 2)
	if len(blocks) == 2 {
		testing.expect_value(t, len(blocks[0]), 6)
		testing.expect_value(t, blocks[1][0], "alias ll='ls -la'")
	}
}

@(test)
test_backup_name_resolves_startup_files :: proc(t: ^testing.T) {
	home := os.get_env("HOME", context.temp_allocator)
	p := wayu.startup_file_for_backup_name(".bashrc")
	defer if len(p) > 0 {
		delete(p)
	}
	testing.expect_value(t, p, fmt.tprintf("%s/.bashrc", home))
	r := wayu.startup_file_for_backup_name(fmt.tprintf("%s/.profile", home))
	defer if len(r) > 0 {
		delete(r)
	}
	testing.expect_value(t, r, fmt.tprintf("%s/.profile", home))
	q := wayu.startup_file_for_backup_name("wayu.toml")
	testing.expect_value(t, q, "")
	free_all(context.temp_allocator)
}

// A quoted `)` / `}` inside $(...) / ${...} does not end the expansion, so
// string content spanning lines is never read as rc statements; constructs
// whose end needs a full shell parser stop the scan instead of guessing.
@(test)
test_optimize_scan_quoted_expansions :: proc(t: ^testing.T) {
	Case :: struct {
		content: string,
		lines:   []int, // first_line of each finding
	}
	deep := strings.concatenate(
		{
			"X=",
			strings.repeat("$(", 200, context.temp_allocator),
			strings.repeat(")", 200, context.temp_allocator),
			"\nalias a=b\n",
		},
		context.temp_allocator,
	)
	cases := []Case {
		{
			"X=$(echo \")\" ; echo \"\nexport INJECTED=yes\nalias rmx='rm -rf /tmp/nothing'\n\")\nalias after=yes\n",
			{5},
		},
		{"Y=${X:-\"}\nexport INJECTED=yes\n\"}\nalias after=yes\n", {4}},
		{"X=\"$(echo \")\")\"\nalias after=yes\n", {2}},
		{"X=$(echo ')' \"$(printf '%s' \"(\")\")\nalias after=yes\n", {2}},
		{"X=$(echo `echo \")\"`)\nalias after=yes\n", {2}},
		{"X=\"${Y:-\"}\"}\"\nalias after=yes\n", {2}},
		{"X=$(( 1 + (2) ))\nalias after=yes\n", {2}},
		{"X=$(echo $# ${#Y})\nalias after=yes\n", {2}},
		// Unsure: the rest of the file stays in the rc.
		{"X=$(echo a # )\nexport INJECTED=yes\n)\nalias after=yes\n", {}},
		{"X=$(case a in a) echo;; esac)\nalias after=yes\n", {}},
		{"X=$(cat <<E\n)\nE\n)\nalias after=yes\n", {}},
		{"X=\"${Y:-'}'}\"\nalias after=yes\n", {}},
		{deep, {}},
	}
	for c in cases {
		ctx := opt_ctx(.ZSH)
		findings := wayu.rc_scan_content(c.content, &ctx, true).findings
		got := make([dynamic]int, context.temp_allocator)
		for f in findings {append(&got, f.first_line)}
		testing.expectf(
			t,
			len(got) == len(c.lines),
			"%q: findings at %v, want %v",
			c.content,
			got[:],
			c.lines,
		)
		for l, i in c.lines {
			if i < len(got) {
				testing.expectf(
					t,
					got[i] == l,
					"%q: findings at %v, want %v",
					c.content,
					got[:],
					c.lines,
				)
			}
		}
	}
	free_all(context.temp_allocator)
}

@(test)
test_config_scan_complete_statements :: proc(t: ^testing.T) {
	Case :: struct {
		shell:    wayu.ShellType,
		text:     string,
		complete: bool,
	}

	cases := []Case {
		{.ZSH, "if true; then\n\n  export PATH=$HOME/bin:$PATH\n# body\nfi", true},
		{.BASH, "f() {\n  case x in\n  }) echo brace ;;\n  esac\n  alias inside=1\n}", true},
		{.FISH, "if status is-interactive\n  alias inside ls\nend", true},
		{.BASH, "test -d /tool &&\n# installer\n  export PATH=/tool:$PATH", true},
		{.ZSH, "alias ll='ls\n\n-l'", true},
		{.ZSH, "if true; then\n  alias unfinished=1", false},
		{.BASH, "# >>> installer >>>\nalias unfinished=1", false},
		{.BASH, "cat <<EOF\nalias text=1\nEOF", false},
		{.FISH, "if true\n alias missing ls", false},
	}

	for c in cases {
		blocks := wayu.detect_rc_script_blocks_in(c.text, c.shell)
		defer {
			for block in blocks {delete(block)}

			delete(blocks)
		}

		testing.expect_value(t, len(blocks), 1 if c.complete else 0)
		if len(blocks) == 1 {
			testing.expect_value(
				t,
				strings.join(blocks[0][:], "\n", context.temp_allocator),
				c.text,
			)
		}
	}
}
