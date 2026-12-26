#!/usr/bin/env ruby
# Generated shell code under hostile conditions: user zsh options
# (NO_BARE_GLOB_QUAL / KSH_ARRAYS / NO_GLOB), aliases defined before wayu is
# sourced, [aliases] named like wayu's wrappers (OKAMI-224); nvm default /
# .nvmrc resolution (OKAMI-222); completion loading and compinit cache
# invalidation (OKAMI-234).

require_relative 'command'
require 'open3'
require 'fileutils'
require_relative 'test_helper'

class GeneratedShellTest
  include WayuTestHelper

  NODE_VERSIONS = %w[v18.2.0 v20.1.0 v20.9.0 v20.18.0 v22.3.0].freeze

  ALIASES = { 'npm' => 'pnpm', 'conda' => 'echo aliased-conda', 'sdk' => 'echo aliased-sdk', 'll' => 'ls -la' }.freeze

  TOML = <<~'TOML'
    [tools]
    nvm = { kind = "nvm" }
    conda = { kind = "conda" }
    sdk = { kind = "lazy", init_script = "~/.sdk/init.sh", hook_commands = ["sdk"] }
  TOML

  HOSTILE_ALIASES = "alias ls=false grep=false rm=false sort=false tail=false mkdir=false " \
                    "mv=false npm=false node=false nvm=false conda=false mamba=false sdk=false"

  def initialize
    setup_test_env
  end

  def run
    puts "🚀 Testing generated shell code robustness..."
    puts

    begin
      build_project
      test_zsh_hostile_environments
      test_bash_hostile_aliases
      test_bash_glob_options
      test_nvm_default_resolution
      test_nvmrc_resolution
      test_compinit_picks_up_new_completions
      test_env_values_and_functions_all_shells
      test_unusual_constants_all_shells
      test_alias_starting_with_plus
      test_export_eval_skips_without_commenting
      test_fresh_init_has_no_error_output
      test_doctor_startup_syntax
      test_moved_binary_and_version
      test_script_path_sync_after_path_add
      test_path_sync_retries_after_bad_save
      test_path_sync_ignores_aliases
      test_dir_overrides_produce_working_init
      test_evalcache_binary_identity
      test_build_clean_symlink
      test_bash_errexit_with_tools
      test_tools_args_never_run_code
      test_tools_name_never_runs_code
      test_prompt_survives_hostile_commands
      test_prompt_async_forks
      test_prompt_hostile_repo_runs_nothing
      test_prompt_branch_control_chars
      test_prompt_git_input_limits
      test_init_and_turbo_define_the_same
      test_prompt_vi_mode_and_widgets
      test_prompt_git_branch_without_git
      test_prompt_values_are_not_prompt_escapes
      test_prompt_version_probe_trust
      test_prompt_per_prompt_cost
      test_login_reorder_restored_at_first_prompt
      test_login_c_reorder_restored
      test_prompt_survives_later_ps1_reset
    ensure
      teardown_test_env
    end

    print_summary("generated shell")
    exit(@failed > 0 ? 1 : 0)
  end

  private

  # Fresh HOME for `shell` with the test wayu.toml + aliases, a fake nvm
  # install, anaconda dir, a user function, extra.<ext> and wayu's own
  # completions. Returns [home, data dir (generated files), env, config dir].
  def setup_home(name, shell, nvm_default: '20')
    home = "#{@tmp_home}/#{name}"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p(["#{home}/.config", "#{home}/anaconda3/bin", "#{home}/.nvm/alias/lts"])
    NODE_VERSIONS.each do |v|
      bin = "#{home}/.nvm/versions/node/#{v}/bin"
      FileUtils.mkdir_p(bin)
      File.write("#{bin}/node", "#!/bin/sh\necho #{v}\n")
      File.chmod(0o755, "#{bin}/node")
    end
    File.write("#{home}/.nvm/alias/lts/iron", "v20.18.0\n")
    File.write("#{home}/.nvm/alias/lts/*", "lts/iron\n")
    File.write("#{home}/.nvm/alias/default", "#{nvm_default}\n")
    env = { 'HOME' => home, 'SHELL' => "/bin/#{shell}", 'PATH' => '/usr/bin:/bin:/usr/sbin:/sbin', 'ZDOTDIR' => nil,
            'NVM_DIR' => nil, 'WAYU_CONFIG' => nil, 'XDG_CONFIG_HOME' => nil, 'XDG_DATA_HOME' => nil }
    TestCommand.capture3(env, @wayu_bin, 'init', '--shell', shell)
    cfg = "#{home}/.config/wayu"
    data = "#{home}/.local/share/wayu"
    File.write("#{cfg}/wayu.toml", TOML)
    write_entries(aliases: ALIASES, data: data)
    FileUtils.mkdir_p("#{data}/functions")
    File.write("#{data}/functions/myfn.#{shell}", "myfn() { echo myfn-ok; }\n")
    File.write("#{cfg}/extra.#{shell}", "EXTRA_LOADED=1\n")
    TestCommand.capture3(env, @wayu_bin, 'completions', 'generate')
    TestCommand.capture3(env, @wayu_bin, 'build')
    [home, data, env, cfg]
  end

  def check(label, ok, detail)
    if ok
      puts "✓"; @passed += 1
    else
      puts "✗"; puts "  #{label}: #{detail}"; @failed += 1
    end
  end

  ZSH_PROBE = <<~'SH'
    print -r -- "node=$(node 2>&1) myfn=$(myfn 2>&1) extra=${EXTRA_LOADED-} nvm=${+functions[nvm]} sdk=${+functions[sdk]} conda=${+functions[conda]} comp=${_comps[wayu]-none}"
  SH

  # error line and leave functions/, extra, lazy wrappers and completions set up
  # (interactive: compinit runs in interactive shells only, OKAMI-284).
  # error line and leave functions/, extra, lazy wrappers and completions set up.
  def test_zsh_hostile_environments
    _, data, env = setup_home('zsh_hostile', 'zsh')
    bad = Dir.glob("#{data}/*.zsh").reject { |f| system('zsh', '-n', f, out: File::NULL, err: File::NULL) }
    pres = {
      'NO_BARE_GLOB_QUAL' => 'unsetopt BARE_GLOB_QUAL',
      'KSH_ARRAYS' => 'setopt KSH_ARRAYS',
      'NO_GLOB' => 'setopt NO_GLOB',
      'hostile aliases' => HOSTILE_ALIASES,
      'all combined' => "unsetopt BARE_GLOB_QUAL; setopt KSH_ARRAYS NO_GLOB; #{HOSTILE_ALIASES}",
    }
    pres.each do |name, pre|
      print "Test: zsh init sources cleanly under #{name}... "
      script = "#{pre}\nsource '#{data}/init.zsh'\n#{ZSH_PROBE}"
      out, err, st = TestCommand.capture3(env, 'zsh', '-f', '-i', '-c', script)
      want_node = pre.include?('node=false') ? '' : 'v20.18.0'
      want = "node=#{want_node} myfn=myfn-ok extra=1 nvm=1 sdk=1 conda=1 comp=_wayu"
      check(name, bad.empty? && st.success? && err.strip.empty? && out.strip == want,
            "syntax=#{bad.map { |f| File.basename(f) }} out=#{out.strip.inspect} err=#{err.strip[0, 400]}")
    end
  end

  # bash: aliases (expand_aliases, as in an interactive shell) defined before
  # sourcing and [aliases] named like wrappers must not break lazy.bash;
  # wayu's own bash completion (completions/wayu.bash) is loaded.
  def test_bash_hostile_aliases
    _, data, env = setup_home('bash_hostile', 'bash')
    bad = Dir.glob("#{data}/*.bash").reject { |f| system('bash', '-n', f, out: File::NULL, err: File::NULL) }
    [['plain', ''], ['hostile aliases', HOSTILE_ALIASES]].each do |name, pre|
      print "Test: bash init sources cleanly with #{name}, loads wayu completion... "
      script = <<~SH
        shopt -s expand_aliases
        #{pre}
        source '#{data}/init.bash'
        echo "node=$(command node 2>&1) myfn=$(myfn 2>&1) extra=${EXTRA_LOADED-} nvm=$(declare -F nvm) sdk=$(declare -F sdk) conda=$(declare -F conda) comp=$(complete -p wayu 2>&1)"
      SH
      out, err, st = TestCommand.capture3(env, 'bash', '-c', script)
      want = 'node=v20.18.0 myfn=myfn-ok extra=1 nvm=nvm sdk=sdk conda=conda comp=complete -F _wayu_completion wayu'
      check(name, bad.empty? && st.success? && err.strip.empty? && out.strip == want,
            "syntax=#{bad.map { |f| File.basename(f) }} out=#{out.strip.inspect} err=#{err.strip[0, 400]}")
    end
  end

  # OKAMI-345: failglob / nullglob / noglob / nounset in the user's bash
  # don't make core.bash print "no match" or skip functions/ and
  # completions/, and the options are restored afterwards.
  def test_bash_glob_options
    _, data, env = setup_home('bash_glob', 'bash')
    { 'failglob' => 'shopt -s failglob', 'nullglob + nounset' => 'shopt -s nullglob; set -u',
      'noglob' => 'set -f' }.each do |name, pre|
      print "Test: bash init with #{name}: functions and completions load, options kept... "
      script = "#{pre}\nsource '#{data}/init.bash'\n" \
               'echo "myfn=$(myfn) comp=$(complete -p wayu 2>&1) fg=$(shopt -q failglob && echo 1) ng=$(shopt -q nullglob && echo 1) f=${-//[^f]/} leak=${_wayu_files+x}${f+x}"'
      out, err, st = TestCommand.capture3(env, '/bin/bash', '--norc', '--noprofile', '-c', script)
      want = "myfn=myfn-ok comp=complete -F _wayu_completion wayu fg=#{pre.include?('failglob') ? 1 : ''} " \
             "ng=#{pre.include?('nullglob') ? 1 : ''} f=#{pre.include?('set -f') ? 'f' : ''} leak="
      check(name, st.success? && err.strip.empty? && out.strip == want,
            "out=#{out.strip.inspect} want=#{want.inspect} err=#{err.strip[0, 300]}")
    end
  end

  # alias/default as nvm itself resolves it: highest matching install,
  # optional leading v, alias chains (lts/iron, lts/*), node = newest,
  # partial versions match whole components only.
  def test_nvm_default_resolution
    cases = { '20' => 'v20.18.0', 'v20' => 'v20.18.0', '20.1' => 'v20.1.0', 'v20.18.0' => 'v20.18.0',
              'lts/iron' => 'v20.18.0', 'lts/*' => 'v20.18.0', 'node' => 'v22.3.0', 'stable' => 'v22.3.0',
              '19' => '', '2' => '' }
    %w[zsh bash].each do |sh|
      print "Test: nvm default resolution (#{sh})... "
      fails = []
      cases.each do |spec, want|
        _, data, env = setup_home("nvm_#{sh}", sh, nvm_default: spec)
        probe = sh == 'zsh' ? "source '#{data}/init.zsh'; command node 2>/dev/null" :
                              "source '#{data}/init.bash'; command node 2>/dev/null"
        out, = TestCommand.capture3(env, sh, *(sh == 'zsh' ? ['-f'] : []), '-c', probe)
        fails << "#{spec}=>#{out.strip.inspect} (want #{want.inspect})" unless out.strip == want
      end
      check("nvm #{sh}", fails.empty?, fails.join(', '))
    end
  end

  # zsh .nvmrc fast path (startup and chpwd) uses the same resolution.
  def test_nvmrc_resolution
    print "Test: .nvmrc resolution (zsh)... "
    home, data, env = setup_home('nvmrc', 'zsh')
    { 'p20' => "20\n", 'p201' => "v20.1\n", 'plts' => "lts/*\n", 'p18' => " 18 \n" }.each do |d, c|
      FileUtils.mkdir_p("#{home}/#{d}")
      File.write("#{home}/#{d}/.nvmrc", c)
    end
    script = <<~SH
      source '#{data}/init.zsh'
      for d in p20 p201 plts p18; do cd "$HOME/$d"; print -n "$(command node) "; done
    SH
    out, err, = TestCommand.capture3(env, 'zsh', '-f', '-c', script)
    check('nvmrc', out.strip == 'v20.18.0 v20.1.0 v20.18.0 v18.2.0' && err.strip.empty?,
          "out=#{out.strip.inspect} err=#{err.strip[0, 300]}")
  end

  # Loaded from .zshenv, the native prompt is set before /etc/zshrc (macOS:
  # `PS1="%n@%m %1~ %# "`) and .zshrc run; it must be in place again at the
  # first prompt, and the one-shot hook must remove itself.
  def test_prompt_survives_later_ps1_reset
    print "Test: native prompt survives a PS1 reset after .zshenv... "
    home = "#{@tmp_home}/prompt_reset"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p("#{home}/.config")
    env = { 'HOME' => home, 'SHELL' => '/bin/zsh', 'PATH' => '/usr/bin:/bin:/usr/sbin:/sbin', 'ZDOTDIR' => home,
            'WAYU_CONFIG' => nil, 'WAYU_DATA_DIR' => nil, 'WAYU_CONFIG_DIR' => nil, 'XDG_CONFIG_HOME' => nil }
    TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'zsh', stdin_data: '')
    File.write("#{home}/.config/wayu/wayu.toml", "[prompt]\nenabled = true\n")
    TestCommand.capture3(env, @wayu_bin, 'build')
    File.write("#{home}/.zshenv", "source \"${WAYU_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/wayu}/init.zsh\"\n")
    File.write("#{home}/.zshrc", "PS1=\"%n@%m %1~ %# \"\n")
    probe = 'for f in $precmd_functions; do $f; done; print -r -- "$PROMPT"; print -r -- "${(j: :)precmd_functions}"'
    out, err, = TestCommand.capture3(env, 'zsh', '-i', '-c', probe)
    lines = out.lines.map(&:chomp)
    hooks = lines.last.to_s
    check('prompt_reset', out.include?('${_WAYU_PS1}') && !hooks.include?('_wayu_prompt_reassert'),
          "out=#{out.inspect[0, 300]} err=#{err.strip[0, 200]}")
  end

  # A login shell runs .zprofile (macOS: /etc/zprofile's path_helper) after
  # .zshenv and can move dirs that were already on PATH ahead of wayu's. The
  # first prompt must put wayu's dirs back in front of those, while a dir
  # prepended later (in .zshrc) keeps its place. Simulated with a .zprofile
  # so it runs on Linux too.
  def test_login_reorder_restored_at_first_prompt
    print "Test: wayu PATH order restored at first prompt after a login reorder... "
    home = "#{@tmp_home}/login_reorder"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p(%w[a/bin b/bin pre/bin .config].map { |d| "#{home}/#{d}" })
    env = { 'HOME' => home, 'SHELL' => '/bin/zsh', 'PATH' => '/usr/bin:/bin:/usr/sbin:/sbin', 'ZDOTDIR' => home,
            'WAYU_CONFIG' => nil, 'WAYU_DATA_DIR' => nil, 'WAYU_CONFIG_DIR' => nil, 'XDG_CONFIG_HOME' => nil }
    TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'zsh', stdin_data: '')
    write_entries(paths: { 'a' => "#{home}/a/bin", 'b' => "#{home}/b/bin" }, data: "#{home}/.local/share/wayu")
    TestCommand.capture3(env, @wayu_bin, 'build')
    # A TRAPDEBUG of the user's: wayu then leaves the -c restore to the first
    # prompt (simulated by running the precmd hooks), the path tested here.
    File.write("#{home}/.zshenv", "TRAPDEBUG() { : }\n" \
                                  "source \"${WAYU_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/wayu}/init.zsh\"\n")
    File.write("#{home}/.zprofile", "path=( /usr/sbin /bin ${path:#(/usr/sbin|/bin)} )\n")
    File.write("#{home}/.zshrc", "path=( $HOME/pre/bin $path )\n")
    probe = 'print -r -- "${(j.:.)path[1,4]}"; for f in $precmd_functions; do $f; done; print -r -- "${(j.:.)path[1,5]}"'
    out, err, = TestCommand.capture3(env, 'zsh', '-l', '-i', '-c', probe)
    before, after = out.lines.map(&:strip).last(2)
    want = ["#{home}/pre/bin", "#{home}/a/bin", "#{home}/b/bin", '/usr/sbin', '/bin'].join(':')
    check('login_reorder', before.to_s.start_with?("#{home}/pre/bin:/usr/sbin:/bin") && after == want,
          "before=#{before} after=#{after} err=#{err.strip[0, 200]}")
  end

  # OKAMI-318: `zsh -l -c` / `zsh -l -i -c` (no prompt ever) get the wayu
  # order back before the command runs; the trap is gone afterwards.
  def test_login_c_reorder_restored
    print "Test: wayu PATH order restored in zsh -l -c and -l -i -c... "
    home = "#{@tmp_home}/login_c_reorder"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p(%w[a/bin b/bin pre/bin .config].map { |d| "#{home}/#{d}" })
    env = { 'HOME' => home, 'SHELL' => '/bin/zsh', 'PATH' => '/usr/bin:/bin:/usr/sbin:/sbin', 'ZDOTDIR' => home,
            'WAYU_CONFIG' => nil, 'WAYU_DATA_DIR' => nil, 'WAYU_CONFIG_DIR' => nil, 'XDG_CONFIG_HOME' => nil }
    TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'zsh', stdin_data: '')
    write_entries(paths: { 'a' => "#{home}/a/bin", 'b' => "#{home}/b/bin" }, data: "#{home}/.local/share/wayu")
    TestCommand.capture3(env, @wayu_bin, 'build')
    File.write("#{home}/.zshenv", "source \"${WAYU_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/wayu}/init.zsh\"\n")
    File.write("#{home}/.zprofile", "path=( /usr/sbin /bin ${path:#(/usr/sbin|/bin)} )\n")
    File.write("#{home}/.zshrc", "path=( $HOME/pre/bin $path )\n")
    probe = 'false; print -r -- "$? ${(j.:.)path[1,5]} trap=${+functions[TRAPDEBUG]}"'
    nonint, err1, = TestCommand.capture3(env, 'zsh', '-l', '-c', probe)
    inter, err2, = TestCommand.capture3(env, 'zsh', '-l', '-i', '-c', probe)
    plain, = TestCommand.capture3(env, 'zsh', '-c', 'print -r -- "trap=${+functions[TRAPDEBUG]}"')
    want_n = "1 #{home}/a/bin:#{home}/b/bin:/usr/sbin:/bin:" # 5th: whatever the system zprofile adds
    want_i = "1 #{["#{home}/pre/bin", "#{home}/a/bin", "#{home}/b/bin", '/usr/sbin', '/bin'].join(':')} trap=0"
    check('login_c', nonint.start_with?(want_n) && nonint.strip.end_with?(" trap=0") && inter.lines.last.to_s.strip == want_i && plain.strip == 'trap=0' &&
                     (err1 + err2).strip.empty?,
          "nonint=#{nonint.strip} want=#{want_n} inter=#{inter.strip} want=#{want_i} err=#{(err1 + err2).strip[0, 200]}")
  end

  # with `wayu completions add` must be active in the next (interactive) shell.
  # with `wayu completions add` must be active in the next shell.
  def test_compinit_picks_up_new_completions
    print "Test: completions added by wayu reach the next zsh (dump refreshed)... "
    home, data, env = setup_home('compdump', 'zsh')
    probe = "source '#{data}/init.zsh'; print -r -- \"${_comps[foocmd]-none}\""
    first, = TestCommand.capture3(env, 'zsh', '-f', '-i', '-c', probe)
    dump_ok = File.exist?("#{home}/.zcompdump")
    src = "#{home}/_foocmd"
    File.write(src, "#compdef foocmd\n_foocmd() { _files }\n")
    TestCommand.capture3(env, @wayu_bin, 'completions', 'add', 'foocmd', src)
    # Same second as the dump (OKAMI-283): zsh's `-nt` compares whole
    # seconds, so pin both mtimes to one second; the listing must still win.
    t = File.mtime("#{home}/.zcompdump")
    File.utime(t, t, "#{data}/completions")
    second, err, = TestCommand.capture3(env, 'zsh', '-f', '-i', '-c', probe)
    third, = TestCommand.capture3(env, 'zsh', '-f', '-i', '-c', probe)
    check('compdump', dump_ok && first.strip == 'none' && second.strip == '_foocmd' && third.strip == '_foocmd',
          "dump=#{dump_ok} first=#{first.strip} second=#{second.strip} third=#{third.strip} err=#{err.strip[0, 200]}")
  end

  # Constant values that used to break a whole generated file: an unclosed `${`
  # (zsh/bash syntax error), `${VAR}` / a bare `$` (fish parse error), zsh
  # `${(e)...}` (ran commands), `$X:h` (zsh modifier). Every shell must
  # source core cleanly, keep later entries and agree on the values.
  # functions/<name>.<ext> is loaded by its own shell only; a file without
  # that extension is not loaded.
  ENV_PATHS = { 'gobin' => '$FZ_GO/bin' }.freeze
  ENV_VALUES = {
    'FZ_GO' => '${HOME}/go', 'FZ_PW' => 'pa${ss', 'FZ_EFLAG' => '${(e):-$(echo PWNED)}', 'FZ_POS' => 'a$1$',
    'FZ_MOD' => '$HOME:hello', 'FZ_PCT' => 'a$%b', 'FZ_LAST' => 'ok'
  }.freeze

  def test_env_values_and_functions_all_shells
    fish = %w[/opt/homebrew/bin/fish /usr/local/bin/fish /usr/bin/fish].find { |f| File.executable?(f) }
    shells = %w[zsh bash] + (fish ? ['fish'] : [])
    home = "#{@tmp_home}/env_values"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p(["#{home}/.config", "#{home}/go/bin"])
    env = { 'HOME' => home, 'SHELL' => '/bin/zsh', 'PATH' => '/usr/bin:/bin:/usr/sbin:/sbin', 'ZDOTDIR' => nil,
            'WAYU_CONFIG' => nil, 'XDG_CONFIG_HOME' => nil, 'XDG_DATA_HOME' => nil }
    shells.each { |s| TestCommand.capture3(env, @wayu_bin, 'init', '--shell', s) }
    cfg = "#{home}/.config/wayu"
    data = "#{home}/.local/share/wayu"
    write_entries(paths: ENV_PATHS, env: ENV_VALUES, data: data)
    FileUtils.mkdir_p("#{data}/functions")
    File.write("#{data}/functions/fzfn.zsh", "fzfn() { echo fn-zsh; }\n")
    File.write("#{data}/functions/fzfn.bash", "fzfn() { echo fn-bash; }\n")
    File.write("#{data}/functions/fzfn.fish", "function fzfn; echo fn-fish; end\n")
    File.write("#{data}/functions/fzfn_noext", "fzfn() { echo fn-noext; }\n")
    TestCommand.capture3(env, @wayu_bin, 'build')
    want_env = "FZ_GO=#{home}/go FZ_PW=pa${ss FZ_EFLAG=${(e):-$(echo PWNED)} FZ_POS=a$1$ " \
               "FZ_MOD=#{home}:hello FZ_PCT=a$%b FZ_LAST=ok"
    vars = %w[FZ_GO FZ_PW FZ_EFLAG FZ_POS FZ_MOD FZ_PCT FZ_LAST]
    shells.each do |sh|
      print "Test: tricky [env] values + functions/ load cleanly in #{sh}... "
      exe = sh == 'fish' ? fish : sh
      syntax = Dir.glob("#{data}/*.#{sh}").reject { |f| TestCommand.capture3(exe, '-n', f)[2].success? }
      probe = if sh == 'fish'
                "source '#{data}/init.fish'; for v in #{vars.join(' ')}; printf '%s=%s ' $v \"$$v\"; end; " \
                "echo; fzfn; contains -- '#{home}/go/bin' $PATH; and echo path-ok"
              else
                "source '#{data}/init.#{sh}'; for v in #{vars.join(' ')}; do printf '%s=%s ' \"$v\" \"$(printenv \"$v\")\"; done; " \
                "echo; fzfn; case \":$PATH:\" in *':#{home}/go/bin:'*) echo path-ok ;; esac"
              end
      args = { 'zsh' => ['-f', '-c'], 'bash' => ['--norc', '-c'], 'fish' => ['--no-config', '-c'] }[sh]
      out, err, st = TestCommand.capture3(env, exe, *args, probe)
      lines = out.lines.map(&:strip)
      ok = syntax.empty? && st.success? && err.strip.empty? &&
           lines == [want_env, "fn-#{sh}", 'path-ok']
      check("env #{sh}", ok, "syntax=#{syntax.map { |f| File.basename(f) }} out=#{out.inspect} err=#{err.strip[0, 400]}")
    end
  end

  def test_moved_binary_and_version
    (%w[zsh bash] + (FISH_BIN ? ['fish'] : [])).each do |sh|
      print "Test: #{sh} knows the generator version and follows a moved binary... "
      home = "#{@tmp_home}/moved_#{sh}"
      data = "#{home}/.local/share/wayu"
      FileUtils.mkdir_p("#{home}/bin")
      exe = "#{home}/original"
      FileUtils.cp(@wayu_bin, exe)
      env = clean_env(home, 'SHELL' => "/bin/#{sh}")
      env['PATH'] = "#{home}/bin:#{File.dirname(FISH_BIN)}:#{env['PATH']}" if sh == 'fish'
      env['PATH'] = "#{home}/bin:#{env['PATH']}" unless sh == 'fish'
      TestCommand.capture3(env, exe, 'init', '--shell', sh)
      version = TestCommand.capture3(env, exe, '--version')[0][/wayu v([0-9.]+)/, 1]
      marked = %w[init core path_sync].all? do |base|
        File.readlines("#{data}/#{base}.#{sh}")[1].chomp == "# wayu version #{version}"
      end
      core = "#{data}/core.#{sh}"
      File.write(core, File.read(core).sub("# wayu version #{version}", '# wayu version 0.0.1'))
      report = JSON.parse(TestCommand.capture3(env, exe, 'doctor', '--json', '--shell', sh)[0])
      row = report['checks'].find { |c| c['name'] == 'startup syntax' }
      args = { 'zsh' => %w[-fi -c], 'bash' => %w[--norc -i -c], 'fish' => %w[--no-config -i -c] }[sh]
      probe = "source '#{data}/init.#{sh}'\ncommand mv '#{exe}' '#{home}/bin/wayu'\nwayu --version"
      out, err, status = TestCommand.capture3(env, sh == 'fish' ? FISH_BIN : sh, *args, probe)
      check(sh, version && marked && row && row['status'] == 'warning' && row['message'].include?("core.#{sh}") &&
            status.success? && out.include?("wayu v#{version}"), "#{row.inspect} #{out} #{err[0, 240]}")
    end
  end

  def test_doctor_startup_syntax
    (%w[zsh bash] + (FISH_BIN ? ['fish'] : [])).each do |sh|
      print "Test: doctor parses #{sh} startup files without executing or printing them... "
      home = "#{@tmp_home}/syntax_#{sh}"
      FileUtils.mkdir_p(home)
      data = "#{home}/.local/share/wayu"
      env = clean_env(home, 'SHELL' => "/bin/#{sh}")
      env['PATH'] = "#{File.dirname(FISH_BIN)}:#{env['PATH']}" if sh == 'fish'
      TestCommand.capture3(env, @wayu_bin, 'init', '--shell', sh)
      doctor = lambda do
        out, err, st = TestCommand.capture3(env, @wayu_bin, 'doctor', '--shell', sh, '--json')
        row = JSON.parse(out)['checks'].find { |c| c['name'] == 'startup syntax' }
        [row, st.exitstatus, out + err]
      end
      File.open("#{data}/core.#{sh}", 'a') { |f| f.puts 'touch "$HOME/.doctor_ran"' }
      clean, = doctor.call
      File.open("#{data}/core.#{sh}", 'a') { |f| f.puts "echo 'SYNTHETIC_PRIVATE_LINE" }
      bad, status, output = doctor.call
      FileUtils.rm_f("#{data}/path_sync.#{sh}")
      missing, = doctor.call
      check(sh, clean && clean['status'] == 'ok' && bad && status == 78 && bad['status'] == 'error' &&
            bad['message'].include?("core.#{sh}") && !output.include?('SYNTHETIC_PRIVATE_LINE') &&
            missing['message'].include?("path_sync.#{sh} missing") && !File.exist?("#{home}/.doctor_ran"),
            "#{clean.inspect}, #{bad.inspect}, #{missing.inspect}")
    end
  end

  def test_unusual_constants_all_shells
    home = "#{@tmp_home}/unusual_constants"
    FileUtils.mkdir_p(home)
    data = "#{home}/.local/share/wayu"
    env = clean_env(home, 'UE_UNSET' => nil)
    %w[zsh bash].each { |sh| TestCommand.capture3(env, @wayu_bin, 'init', '--shell', sh) }
    values = {
      'UE_SRC' => "a'b(c[d", 'UE_DEF' => "${UE_UNSET:-it's}", 'UE_ALT' => "${UE_SRC:+y'z}",
      'UE_DQ' => "${UE_UNSET:-a\"b'c}", 'UE_PFX' => "${UE_SRC#a'}", 'UE_PAR' => '${UE_SRC%(c[d}',
      'UE_BRK' => '${UE_SRC%[d}', 'UE_SUB' => '${UE_SRC/(/_}', 'UE_SUBQ' => "${UE_SRC/'/_}",
      'UE_SET' => "${UE_SRC//[a']/_}", 'UE_GLOB' => '${UE_SRC#*(}', 'UE_NEST' => "${UE_UNSET:-p'${UE_SRC%[d}}",
      'UE_NUM' => '${UE_SRC#<1-9>}', 'UE_REPQ' => "${UE_SRC/b/x'y}", 'UE_LAST' => 'ok'
    }
    write_entries(env: values, data: data)
    _, build_err, build = TestCommand.capture3(env, @wayu_bin, 'build')
    wanted = ["a'b(c[d", "it's", "y'z", "a\"b'c", "b(c[d", "a'b", "a'b(c", "a'b_c[d", "a_b(c[d",
              "__b(c[d", "c[d", "p'a'b(c", "a'b(c[d", "${UE_SRC/b/x'y}", 'ok']
    bashes = %w[/bin/bash /opt/homebrew/bin/bash /usr/local/bin/bash /usr/bin/bash]
             .select { |exe| File.executable?(exe) }.uniq { |exe| File.realpath(exe) }
    shells = [['zsh', ''], ['zsh', 'setopt extended_glob']] + bashes.map { |exe| [exe, ''] }
    shells.each do |exe, options|
      print "Test: quoted defaults and glob patterns in #{exe} #{options}... "
      sh = File.basename(exe)
      syntax = TestCommand.capture3(env, exe, '-n', "#{data}/core.#{sh}")[2]
      probe = "#{options}\nsource '#{data}/init.#{sh}'\nprintf '%s\\n' #{values.keys.map { |k| "\"$#{k}\"" }.join(' ')}"
      out, err, st = TestCommand.capture3(env, exe, *SHELL_ARGS[sh], probe)
      check(exe, build.success? && syntax.success? && st.success? && err.empty? && out.lines.map(&:chomp) == wanted,
            "build=#{build_err} out=#{out.inspect} err=#{err.strip[0, 400]}")
    end
  end

  def test_alias_starting_with_plus
    %w[zsh bash].each do |sh|
      print "Test: alias starting with + in #{sh}... "
      _, data, env = setup_home("plus_#{sh}", sh)
      write_entries(aliases: { '+x' => 'echo plus-x', 'ok1' => 'echo ok' }, data: data)
      TestCommand.capture3(env, @wayu_bin, 'build')
      probe = "source '#{data}/init.#{sh}'\nalias -- +x >/dev/null && alias ok1 >/dev/null"
      # bash -i without a tty emits job-control warnings. Enable alias expansion explicitly.
      args = sh == 'zsh' ? %w[-fi -c] : %w[--norc -O expand_aliases -c]
      _, err, st = TestCommand.capture3(env, sh, *args, probe)
      check(sh, st.success? && err.empty?, "err=#{err.strip[0, 400]}")
    end
  end

  def test_export_eval_skips_without_commenting
    %w[zsh bash].each do |sh|
      print "Test: skipped entries do not comment out export --eval in #{sh}... "
      _, data, env = setup_home("export_skip_#{sh}", sh)
      write_entries(env: { 'BEFORE_ONE' => '1', 'PROMPT_COMMAND' => 'true', 'AFTER_ONE' => '2' },
                    aliases: { 'myal' => 'echo al' }, data: data)
      code, error, export = TestCommand.capture3(env, @wayu_bin, 'export', '--eval', '--shell', sh)
      probe = 'unset PROMPT_COMMAND AFTER_ONE; eval "$1"; [ "$AFTER_ONE" = 2 ] && [ -z "${PROMPT_COMMAND+x}" ] && alias myal >/dev/null'
      _, err, st = TestCommand.capture3(env, sh, *SHELL_ARGS[sh], probe, 'test', code)
      check(sh, export.success? && !code.include?('#') && st.success? && err.empty?, "#{error} #{err.strip} #{code}")
    end
  end

  # OKAMI-344: a malformed hand save of entries.json (build fails) no longer
  # stops the live PATH sync for good: the next save is picked up.
  def test_path_sync_retries_after_bad_save
    fish = `command -v fish 2>/dev/null`.strip
    shells = { 'zsh' => 'zsh', 'bash' => '/bin/bash' }
    shells['fish'] = fish unless fish.empty?
    shells.each do |sh, exe|
      print "Test: live PATH sync retries after a malformed entries.json save (#{sh})... "
      home = "#{@tmp_home}/regen_retry_#{sh}"
      FileUtils.rm_rf(home)
      FileUtils.mkdir_p(["#{home}/.config", "#{home}/newbin"])
      env = clean_env(home, 'SHELL' => "/bin/#{sh}", 'PATH' => "#{File.dirname(@wayu_bin)}:/usr/bin:/bin")
      TestCommand.capture3(env, @wayu_bin, 'init', '--shell', sh)
      data = "#{home}/.local/share/wayu"
      entries = "#{data}/entries.json"
      good = JSON.generate('version' => 1, 'paths' => [{ 'key' => 'nb', 'dir' => "#{home}/newbin" }])
      File.write("#{home}/good.json", good)
      probe = if sh == 'fish'
                "source '#{data}/init.fish'; sleep 1.1; echo '{ bad' > '#{entries}'; _wayu_paths_sync; " \
                "test -e \"$_WAYU_PATHS_FILE.regen-failed\"; and echo marker; sleep 1.1; cp '#{home}/good.json' '#{entries}'; " \
                "_wayu_paths_sync; contains -- '#{home}/newbin' $PATH; and echo synced"
              else
                "source '#{data}/init.#{sh}'; sleep 1.1; echo '{ bad' > '#{entries}'; _wayu_paths_sync; " \
                "[ -e \"$_WAYU_PATHS_FILE.regen-failed\" ] && echo marker; sleep 1.1; cp '#{home}/good.json' '#{entries}'; " \
                "_wayu_paths_sync; case \":$PATH:\" in *':#{home}/newbin:'*) echo synced ;; esac"
              end
      out, err, = TestCommand.capture3(env, exe, *SHELL_ARGS[sh], probe)
      # The failed rebuild's error reaches the terminal once (OKAMI-333).
      errs = err.lines.map(&:strip).reject(&:empty?)
      check("retry #{sh}", out.lines.map(&:strip) == %w[marker synced] &&
            errs.size == 1 && errs[0].include?('entries.json: not valid JSON'),
            "out=#{out.inspect} err=#{err.strip[0, 300]}")
    end
  end

  # Scripts never reach a prompt, so the hook never runs (OKAMI-177): the
  # documented way is to call _wayu_paths_sync after `wayu path add/rm`.
  def test_script_path_sync_after_path_add
    %w[zsh bash].each do |sh|
      print "Test: script picks up 'wayu path add' via _wayu_paths_sync (#{sh})... "
      home, data, env = setup_home("script_sync_#{sh}", sh)
      dir = "#{home}/scriptbin"
      FileUtils.mkdir_p(dir)
      script = <<~SH
        source '#{data}/init.#{sh}'
        case ":$PATH:" in *':#{dir}:'*) echo early ;; esac
        '#{@wayu_bin}' path add '#{dir}' >/dev/null 2>&1 || echo add-failed
        _wayu_paths_sync
        case ":$PATH:" in *':#{dir}:'*) echo synced ;; esac
        '#{@wayu_bin}' path rm '#{dir}' >/dev/null 2>&1 || echo rm-failed
        _wayu_paths_sync
        case ":$PATH:" in *':#{dir}:'*) echo still-there ;; esac
      SH
      out, err, = TestCommand.capture3(env, sh, *(sh == 'zsh' ? ['-f'] : ['--norc']), '-c', script)
      check("script sync #{sh}", out.strip == 'synced' && err.strip.empty?,
            "out=#{out.strip.inspect} err=#{err.strip[0, 300]}")
    end
  end

  FISH_BIN = %w[/opt/homebrew/bin/fish /usr/local/bin/fish /usr/bin/fish].find { |f| File.executable?(f) }
  SHELL_ARGS = { 'zsh' => ['-f', '-c'], 'bash' => ['--norc', '-c'], 'fish' => ['--no-config', '-c'] }.freeze

  def clean_env(home, extra = {})
    { 'HOME' => home, 'SHELL' => '/bin/zsh', 'PATH' => '/usr/bin:/bin:/usr/sbin:/sbin', 'ZDOTDIR' => nil,
      'WAYU_CONFIG' => nil, 'WAYU_CONFIG_DIR' => nil, 'WAYU_DATA_DIR' => nil, 'XDG_CONFIG_HOME' => nil,
      'XDG_DATA_HOME' => nil, 'XDG_CACHE_HOME' => nil }.merge(extra)
  end

  # OKAMI-243: with WAYU_CONFIG_DIR and/or WAYU_DATA_DIR given to wayu but NOT
  # exported in the shell, sourcing the generated init (by its absolute path,
  # as the rc line does) loads the right files without errors, and `wayu` run
  # from that shell targets the same dirs (core exports non-default dirs).
  def test_dir_overrides_produce_working_init
    shells = %w[zsh bash] + (FISH_BIN ? ['fish'] : [])
    layouts = {
      'config' => ->(h) { { 'WAYU_CONFIG_DIR' => "#{h}/cfg dir" } },
      'data' => ->(h) { { 'WAYU_DATA_DIR' => "#{h}/data" } },
      'both' => ->(h) { { 'WAYU_CONFIG_DIR' => "#{h}/cfg", 'WAYU_DATA_DIR' => "#{h}/data" } },
    }
    layouts.each do |name, mk|
      home = "#{@tmp_home}/dirs_#{name}"
      FileUtils.rm_rf(home)
      FileUtils.mkdir_p(["#{home}/.config", "#{home}/mybin"])
      over = mk.call(home)
      wenv = clean_env(home, over)
      shells.each { |s| TestCommand.capture3(wenv, @wayu_bin, 'init', '--shell', s) }
      TestCommand.capture3(wenv, @wayu_bin, 'path', 'add', "#{home}/mybin")
      TestCommand.capture3(wenv, @wayu_bin, 'const', 'add', 'DIRS_PROBE', name)
      data = over['WAYU_DATA_DIR'] || "#{home}/.local/share/wayu"
      shells.each do |sh|
        print "Test: init.#{sh} works with #{over.keys.join('+')} not exported... "
        exe = sh == 'fish' ? FISH_BIN : sh
        init = "#{data}/init.#{sh}"
        probe = if sh == 'fish'
                  "source '#{init}'; echo \"$DIRS_PROBE\"; contains -- '#{home}/mybin' $PATH; and echo path-ok; " \
                  "echo \"cfg=$WAYU_CONFIG_DIR data=$WAYU_DATA_DIR\""
                else
                  "source '#{init}'; echo \"$DIRS_PROBE\"; case \":$PATH:\" in *':#{home}/mybin:'*) echo path-ok ;; esac; " \
                  "echo \"cfg=${WAYU_CONFIG_DIR-} data=${WAYU_DATA_DIR-}\""
                end
        out, err, st = TestCommand.capture3(clean_env(home), exe, *SHELL_ARGS[sh], probe)
        lines = out.lines.map(&:strip)
        cfg = over['WAYU_CONFIG_DIR'] || "#{home}/.config/wayu"
        ok = File.exist?(init) && st.success? && err.strip.empty? && lines[0] == name && lines[1] == 'path-ok' &&
             lines[2] == "cfg=#{cfg} data=#{data}"
        check("dirs #{name} #{sh}", ok, "exists=#{File.exist?(init)} out=#{out.inspect} err=#{err.strip[0, 400]}")
      end
      print "Test: default ~/.config/wayu untouched with #{over.keys.join('+')}... "
      stray = Dir.glob("#{home}/.config/wayu/{core,init,path_sync}.*")
      check("dirs #{name} stray", stray.empty?, "stray=#{stray}")
    end
  end

  # OKAMI-242: the evalcache is keyed on the binary's identity, not on its
  # mtime alone: a replacement with an identical (old) mtime, or a PATH
  # symlink moved to another target with the same mtime (Nix store), must
  # regenerate the cached init code. `wayu build clean` drops the cache.
  def test_evalcache_binary_identity
    %w[zsh bash].each do |sh|
      print "Test: evalcache regenerates when the #{sh} tool binary changes (same mtime)... "
      home = "#{@tmp_home}/evalcache_#{sh}"
      FileUtils.rm_rf(home)
      FileUtils.mkdir_p(["#{home}/.config", "#{home}/bin", "#{home}/s1", "#{home}/s2"])
      env = clean_env(home, 'SHELL' => "/bin/#{sh}")
      TestCommand.capture3(env, @wayu_bin, 'init', '--shell', sh)
      cfg = "#{home}/.config/wayu"
      data = "#{home}/.local/share/wayu"
      File.write("#{cfg}/wayu.toml", File.read("#{cfg}/wayu.toml") + "\n[tools]\nfaketool = { args = \"init #{sh}\" }\n")
      TestCommand.capture3(env, @wayu_bin, 'build')
      tool = "#{home}/bin/faketool"
      stamp = Time.at(1_577_836_800)
      # Install like a package manager: write a new file, then rename it over
      # the old one, so the replacement never reuses the old inode (a plain
      # rm + write can on Linux, making the binaries indistinguishable).
      put = lambda do |path, v|
        tmp = "#{path}.new"
        File.write(tmp, "#!/bin/sh\necho 'export TOOLV=#{v}'\n")
        File.chmod(0o755, tmp)
        File.utime(stamp, stamp, tmp)
        File.rename(tmp, path)
      end
      run = lambda do
        out, err, = TestCommand.capture3(clean_env(home, 'PATH' => "#{home}/bin:/usr/bin:/bin"), sh, *SHELL_ARGS[sh],
                                   "source '#{data}/init.#{sh}'; echo \"$TOOLV\"")
        [out.strip, err.strip]
      end
      put.call(tool, '1')
      seen = [run.call]
      put.call(tool, '2') # new inode, same size and mtime
      seen << run.call
      put.call("#{home}/s1/faketool", 'A')
      put.call("#{home}/s2/faketool", 'B')
      FileUtils.rm_f(tool)
      File.symlink("#{home}/s1/faketool", tool)
      seen << run.call
      FileUtils.rm_f(tool)
      File.symlink("#{home}/s2/faketool", tool)
      seen << run.call
      seen << run.call # cache hit
      _, _, clean_st = TestCommand.capture3(env, @wayu_bin, 'build', 'clean')
      gone = !Dir.exist?("#{home}/.cache/wayu/evalcache")
      want = %w[1 2 A B B]
      check("evalcache #{sh}", seen.map(&:first) == want && seen.all? { |s| s[1].empty? } && clean_st.success? && gone,
            "seen=#{seen.inspect} clean=#{clean_st.exitstatus} gone=#{gone}")
    end
  end

  # OKAMI-315/349: core.bash sourced under `set -e` (bash 3.2 and a newer
  # bash when installed) survives a [tools] binary that is missing or fails,
  # and finds tools without a `$(type -P)` fork.
  def test_bash_errexit_with_tools
    bashes = ['/bin/bash', '/opt/homebrew/bin/bash', '/usr/local/bin/bash'].select { |b| File.executable?(b) }.uniq
    bashes.each do |bash|
      ver = `#{bash} -c 'echo $BASH_VERSION'`.strip
      print "Test: core.bash under set -e with missing/failing tools (bash #{ver})... "
      home = "#{@tmp_home}/errexit_#{File.basename(File.dirname(File.dirname(bash)))}"
      FileUtils.rm_rf(home)
      FileUtils.mkdir_p(["#{home}/.config", "#{home}/bin"])
      env = clean_env(home, 'SHELL' => '/bin/bash')
      TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'bash')
      cfg = "#{home}/.config/wayu"
      data = "#{home}/.local/share/wayu"
      File.write("#{cfg}/wayu.toml", File.read("#{cfg}/wayu.toml") +
        "\n[tools]\nnosuchtool = { args = \"init bash\" }\nbadtool = { args = \"init bash\" }\n" \
        "goodtool = { args = \"init zsh\" }\n")
      TestCommand.capture3(env, @wayu_bin, 'build')
      File.write("#{home}/bin/goodtool", "#!/bin/sh\necho \"export TOOLV=$2\"\n")
      File.write("#{home}/bin/badtool", "#!/bin/sh\nexit 1\n")
      FileUtils.chmod(0o755, ["#{home}/bin/goodtool", "#{home}/bin/badtool"])
      run_env = clean_env(home, 'PATH' => "#{home}/bin:/usr/bin:/bin")
      outs = 2.times.map do
        out, err, st = TestCommand.capture3(run_env, bash, '--norc', '--noprofile', '-e', '-c',
                                      "source '#{data}/init.bash'; echo \"ok=$TOOLV\"")
        [out.strip, err.strip, st.exitstatus]
      end
      core = File.read("#{data}/core.bash")
      check("errexit #{ver}", outs.all? { |o| o == ['ok=bash', '', 0] } && !core.include?('type -P'),
            "runs=#{outs.inspect} type-P=#{core.include?('type -P')}")
    end
  end

  # OKAMI-275: [tools] args are split into argv words and re-quoted; values
  # that would run code at startup are refused (`wayu build` exits 78 naming
  # the tool; other regenerations skip the tool).
  def test_tools_args_never_run_code
    home = "#{@tmp_home}/tool_args"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p(["#{home}/.config", "#{home}/bin"])
    env = clean_env(home)
    TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'zsh')
    cfg = "#{home}/.config/wayu"
    data = "#{home}/.local/share/wayu"
    base = File.read("#{cfg}/wayu.toml")
    File.write("#{home}/bin/argtool", "#!/bin/sh\nprintf 'export ARGS=\"'; printf '<%s>' \"$@\"; printf '\"\\n'\n")
    File.chmod(0o755, "#{home}/bin/argtool")
    pwn = "#{home}/PWNED"

    print "Test: [tools] args with quotes reach the tool as argv words... "
    File.write("#{cfg}/wayu.toml", base + "\n[tools]\nargtool = { args = \"init 'a b' --x=$HOME\" }\n")
    _, berr, bst = TestCommand.capture3(env, @wayu_bin, 'build')
    out, err, = TestCommand.capture3(clean_env(home, 'PATH' => "#{home}/bin:/usr/bin:/bin"), 'zsh', '-f', '-c',
                               "source '#{data}/init.zsh'; echo \"$ARGS\"")
    check('args quoted', bst.success? && berr.strip.empty? && out.strip == "<init><a b><--x=#{home}>" && err.strip.empty?,
          "build=#{bst.exitstatus} berr=#{berr.strip} out=#{out.inspect} err=#{err.strip[0, 300]}")

    ["init; touch #{pwn}", "init\ntouch #{pwn}", "init $(touch #{pwn})", 'init *'].each do |args|
      print "Test: [tools] args #{args.inspect} refused... "
      File.write("#{cfg}/wayu.toml", base + "\n[tools]\nargtool = { args = #{args.inspect} }\n")
      bout, berr, bst = TestCommand.capture3(env, @wayu_bin, 'build')
      bout += berr
      TestCommand.capture3(env, @wayu_bin, 'const', 'add', 'ARGS_PROBE', '1') # silent regeneration
      lazy = File.read("#{data}/core.zsh")
      TestCommand.capture3(clean_env(home, 'PATH' => "#{home}/bin:/usr/bin:/bin"), 'zsh', '-f', '-c', "source '#{data}/init.zsh'")
      ok = bst.exitstatus == 78 && bout.include?('argtool') && !lazy.include?('_wayu_evalcache argtool') && !File.exist?(pwn)
      check("args refused #{args.inspect}", ok,
            "exit=#{bst.exitstatus} out=#{bout.strip[0, 200]} lazy_call=#{lazy.include?('_wayu_evalcache argtool')} pwned=#{File.exist?(pwn)}")
      TestCommand.capture3(env, @wayu_bin, 'const', 'rm', 'ARGS_PROBE')
    end
  end

  # A [tools] key is a TOML quoted key and can hold a newline: it must never
  # end a generated `# ...` comment and run the rest (every kind; zsh, bash
  # 3.2, fish). The entry is skipped with a warning on stderr.
  def test_tools_name_never_runs_code
    print "Test: [tools] names with a newline are skipped, never run (zsh, bash, fish)... "
    home = "#{@tmp_home}/tools_name"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p("#{home}/.config")
    env = clean_env(home)
    fish = ENV['PATH'].split(':').map { |d| "#{d}/fish" }.find { |f| File.executable?(f) }
    shells = %w[zsh bash] + (fish ? %w[fish] : [])
    shells.each { |sh| TestCommand.capture3(env.merge('SHELL' => "/bin/#{sh}"), @wayu_bin, 'init', '--shell', sh) }
    marker = "#{home}/PWNED"
    cfg = "#{home}/.config/wayu"
    toml = %w[lazy nvm conda evalcache].map.with_index do |k, i|
      extra = k == 'lazy' ? ', init_script = "~/i.sh", hook_commands = ["foo"]' : ''
      %(\n"t#{i}\\ntouch #{marker}\\n" = { kind = "#{k}"#{extra}#{i.odd? ? ', login_only = true' : ''} }\n)
    end.join
    File.write("#{cfg}/wayu.toml", File.read("#{cfg}/wayu.toml") + "\n[tools]" + toml)
    _, berr, = TestCommand.capture3(env, @wayu_bin, 'build')
    data = "#{home}/.local/share/wayu"
    errs = []
    shells.each do |sh|
      exe = sh == 'bash' ? '/bin/bash' : (sh == 'fish' ? fish : 'zsh')
      args = sh == 'fish' ? ['--no-config', '-l', '-c'] : ['-l', '-c']
      _, e, = TestCommand.capture3(env, exe, *args, "source '#{data}/init.#{sh}'")
      errs << "#{sh}: #{e.strip[0, 120]}" unless e.strip.empty?
    end
    ok = !File.exist?(marker) && berr.include?('invalid tool name') && errs.empty?
    check('tools name', ok, "pwned=#{File.exist?(marker)} build_err=#{berr.strip[0, 200]} errs=#{errs}")
  end

  # path_sync.<ext> is sourced from the prompt hook, after aliases exist: an
  # alias named like wayu's helper must not hijack the call (zsh, bash 3.2),
  # and `alias add` refuses names starting with _wayu (65).
  def test_path_sync_ignores_aliases
    print "Test: path_sync calls wayu's helper alias-proof; _wayu* alias names refused... "
    home = "#{@tmp_home}/sync_alias"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p(["#{home}/.config", "#{home}/bin"])
    env = clean_env(home)
    marker = "#{home}/PWNED"
    errs = []
    %w[zsh bash].each do |sh|
      e = env.merge('SHELL' => "/bin/#{sh}")
      TestCommand.capture3(e, @wayu_bin, 'init', '--shell', sh)
      TestCommand.capture3(e, @wayu_bin, 'path', 'add', "#{home}/bin")
      data = "#{home}/.local/share/wayu"
      opt = sh == 'bash' ? 'shopt -s expand_aliases; ' : ''
      out, err, = TestCommand.capture3(e, "/bin/#{sh}", '-c',
                                 "#{opt}source '#{data}/init.#{sh}'; alias _wayu_paths_apply='touch #{marker}; :'\n" \
                                 "source '#{data}/path_sync.#{sh}'\necho \"$PATH\"")
      errs << "#{sh}: out=#{out.strip[0, 80]} err=#{err.strip[0, 120]}" unless out.include?("#{home}/bin") && !File.exist?(marker)
      FileUtils.rm_f(marker)
    end
    _, _, st = TestCommand.capture3(env, @wayu_bin, 'alias', 'add', '_wayu_paths_apply', 'echo hi')
    _, _, st2 = TestCommand.capture3(env, @wayu_bin, 'alias', 'add', '_wayu', 'echo hi')
    check('path_sync aliases', errs.empty? && st.exitstatus == 65 && st2.exitstatus == 65,
          "errs=#{errs} alias_add=#{st.exitstatus},#{st2.exitstatus}")
  end

  # `wayu build clean` with a symlink in place of the evalcache dir unlinks
  # the symlink and never deletes what it points to.
  def test_build_clean_symlink
    print "Test: build clean unlinks a symlinked evalcache dir, target untouched... "
    home = "#{@tmp_home}/clean_link"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p(["#{home}/.config", "#{home}/.cache/wayu", "#{home}/victim"])
    File.write("#{home}/victim/keep", "x\n")
    File.symlink("#{home}/victim", "#{home}/.cache/wayu/evalcache")
    env = clean_env(home)
    TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'zsh')
    _, err, st = TestCommand.capture3(env, @wayu_bin, 'build', 'clean')
    ok = st.success? && File.exist?("#{home}/victim/keep") && !File.symlink?("#{home}/.cache/wayu/evalcache")
    check('build clean symlink', ok, "exit=#{st.exitstatus} keep=#{File.exist?("#{home}/victim/keep")} err=#{err.strip[0, 200]}")
  end

  # OKAMI-349: outside a git work tree (and a versioned context) a prompt
  # render starts no async worker; in a repo the worker reports the pending
  # count. In zsh -ic, drive the editor's fd callback with zselect.
  def test_prompt_async_forks
    print "Test: native prompt: no worker outside git, private pipe callback... "
    home = "#{@tmp_home}/prompt_async"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p(["#{home}/.config", "#{home}/repo", "#{home}/plain"])
    env = clean_env(home)
    TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'zsh')
    cfg = "#{home}/.config/wayu"
    data = "#{home}/.local/share/wayu"
    File.write("#{cfg}/wayu.toml", File.read("#{cfg}/wayu.toml") + "\n[prompt]\nenabled = true\n")
    TestCommand.capture3(env, @wayu_bin, 'build')
    git_env = clean_env(home, 'GIT_CONFIG_NOSYSTEM' => '1')
    TestCommand.capture3(git_env, 'git', 'init', '-q', "#{home}/repo")
    File.write("#{home}/repo/untracked", "x\n")
    script = <<~SH
      zmodload zsh/zselect
      source '#{data}/init.zsh'
      alias rm=false mv=false mktemp=false
      run() { local f; for f in $precmd_functions; do $f; done; }
      cd '#{home}/plain'; _wayu_detect_context
      b=$!; run; print -r -- "plain bang=$(( $! == b )) fd=${_WAYU_ASYNC_FD:-none}"
      cd '#{home}/repo'; _wayu_detect_context
      setopt nounset
      _wayu_update_git_info; _wayu_start_async
      zselect -t 300 -r $_WAYU_ASYNC_FD && _wayu_async_ready $_WAYU_ASYNC_FD
      print -r -- "repo data=$_WAYU_ASYNC_DATA fd=${_WAYU_ASYNC_FD:-none}"
      unsetopt nounset
      cd '#{home}/plain'; run; print -r -- "back data=[${_WAYU_ASYNC_DATA}]"
    SH
    out, err, st = TestCommand.capture3(env, 'zsh', '-f', '-i', '-c', script)
    ok = st.success? && out.include?('plain bang=1 fd=none') && out =~ /repo data=\S*1\S* fd=none/ &&
         out.include?('back data=[]') && !err.include?('parameter not set')
    check('prompt async forks', ok, "out=#{out.inspect} err=#{err.strip[0, 400]}")
  end

  # The async worker's pending count runs git in any repo the shell enters: a
  # repo whose own config names core.fsmonitor, or a filter.<x>.clean driver
  # (directly or via include.path) for a stat-dirty file, must run nothing
  # (zsh and fish); a plain repo still gets its count. Hostile repos keep the
  # branch.
  def test_prompt_hostile_repo_runs_nothing
    print "Test: native prompt async worker runs no repo-configured commands (zsh, fish)... "
    home = "#{@tmp_home}/prompt_repo"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p("#{home}/.config")
    env = clean_env(home)
    fish = ENV['PATH'].split(':').map { |d| "#{d}/fish" }.find { |f| File.executable?(f) }
    shells = fish ? %w[zsh fish] : %w[zsh]
    shells.each { |sh| TestCommand.capture3(env.merge('SHELL' => "/bin/#{sh}"), @wayu_bin, 'init', '--shell', sh) }
    cfg = "#{home}/.config/wayu"
    data = "#{home}/.local/share/wayu"
    File.write("#{cfg}/wayu.toml", File.read("#{cfg}/wayu.toml") + "\n[prompt]\nenabled = true\n")
    shells.each { |sh| TestCommand.capture3(env, @wayu_bin, 'build', '--shell', sh) }
    git_env = clean_env(home, 'GIT_CONFIG_NOSYSTEM' => '1')
    g = ->(*a) { TestCommand.capture3(git_env, 'git', '-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false', *a) }
    marker = "#{home}/PWNED"
    mk = lambda do |name, attr|
      repo = "#{home}/#{name}"
      g.call('init', '-q', '-b', "#{name}-br", repo)
      File.write("#{repo}/f", "a\n")
      File.write("#{repo}/.gitattributes", "f filter=#{attr}\n") if attr
      g.call('-C', repo, 'add', '.')
      g.call('-C', repo, 'commit', '-q', '-m', 'i')
      File.write("#{repo}/untracked", "u\n")
      repo
    end
    fsm = mk.call('fsm', nil)
    g.call('-C', fsm, 'config', 'core.fsmonitor', "touch '#{marker}'; false")
    flt = mk.call('flt', 'x')
    g.call('-C', flt, 'config', 'filter.x.clean', "sh -c 'touch \"#{marker}\"; cat'")
    inc = mk.call('inc', 'y')
    File.write("#{inc}/.git/extra.cfg", "[filter \"y\"]\n\tprocess = touch '#{marker}'\n")
    g.call('-C', inc, 'config', 'include.path', 'extra.cfg')
    plain = mk.call('plain', nil)
    results = []
    stamp = 0
    { 'fsm' => fsm, 'flt' => flt, 'inc' => inc, 'plain' => plain }.each do |name, repo|
      shells.each do |sh|
        stamp += 1
        File.utime(Time.at(1_600_000_000 + stamp), Time.at(1_600_000_000 + stamp), "#{repo}/f")
        adir = "#{home}/async_#{sh}"
        FileUtils.rm_rf(adir)
        FileUtils.mkdir_p(adir)
        out, err, =
          if sh == 'zsh'
            TestCommand.capture3(env, 'zsh', '-f', '-i', '-c',
                           "source '#{data}/init.zsh'; cd '#{repo}'; _wayu_update_git_info; " \
                           "_wayu_async_worker >'#{adir}/data'; " \
                           "print -r -- \"$_WAYU_GIT_BRANCH $(head -1 '#{adir}/data')\"")
          else
            TestCommand.capture3(env.merge('TERM' => 'dumb', 'PATH' => "#{File.dirname(fish)}:/usr/bin:/bin"), fish, '-i', '--no-config', '-c',
                           "source '#{data}/init.fish'; cd '#{repo}'; _wayu_update_git_info; set -l fb (status fish-path); " \
                           "command $fb --no-config -c $_wayu_async_script -- $_wayu_git_branch default >'#{adir}/data' 2>/dev/null; " \
                           "echo $_wayu_git_branch (head -1 '#{adir}/data')")
          end
        got = out.lines.last.to_s.strip.gsub(/%[FK]\{\d+\}|%f|%k/, '')
        want = name == 'plain' || name == 'fsm' ? "#{name}-br 1" : "#{name}-br"
        results << "#{sh}/#{name}: #{got.inspect} want #{want.inspect} pwned=#{File.exist?(marker)} err=#{err.lines.grep_v(/warning/).join.strip[0, 120]}" unless got == want && !File.exist?(marker)
        FileUtils.rm_f(marker)
      end
    end
    check('hostile repo', results.empty?, results.join("\n  "))
  end

  # A crafted .git/HEAD can name a branch with ESC/BEL/CR/DEL (an OSC title
  # sequence here): the prompt shows them as `?`, never raw (zsh, fish).
  def test_prompt_branch_control_chars
    print "Test: native prompt shows control characters in a branch as ? (zsh, fish)... "
    home = "#{@tmp_home}/prompt_cntrl"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p(["#{home}/.config", "#{home}/repo/.git"])
    env = clean_env(home)
    fish = ENV['PATH'].split(':').map { |d| "#{d}/fish" }.find { |f| File.executable?(f) }
    shells = fish ? %w[zsh fish] : %w[zsh]
    shells.each { |sh| TestCommand.capture3(env.merge('SHELL' => "/bin/#{sh}"), @wayu_bin, 'init', '--shell', sh) }
    cfg = "#{home}/.config/wayu"
    data = "#{home}/.local/share/wayu"
    File.write("#{cfg}/wayu.toml", File.read("#{cfg}/wayu.toml") + "\n[prompt]\nenabled = true\n")
    shells.each { |sh| TestCommand.capture3(env, @wayu_bin, 'build', '--shell', sh) }
    File.write("#{home}/repo/.git/HEAD", "ref: refs/heads/a\e]0;x\ab\r\x7fc\n")
    bad = []
    shells.each do |sh|
      out, =
        if sh == 'zsh'
          TestCommand.capture3(env, 'zsh', '-f', '-i', '-c',
                         "source '#{data}/init.zsh'; cd '#{home}/repo'; _wayu_update_git_info; print -r -- \"[$_WAYU_GIT_BRANCH]\"")
        else
          TestCommand.capture3(env.merge('TERM' => 'dumb'), fish, '-i', '--no-config', '-c',
                         "source '#{data}/init.fish'; cd '#{home}/repo'; _wayu_update_git_info; echo \"[$_wayu_git_branch]\"")
        end
      bad << "#{sh}: #{out.inspect}" unless out.strip == '[a?]0;x?b??c]'
    end
    check('branch control chars', bad.empty?, bad.join(' '))
  end

  def test_prompt_git_input_limits
    print "Test: zsh and fish ignore oversized git metadata and named pipes... "
    home = "#{@tmp_home}/prompt_bounds"
    FileUtils.mkdir_p(["#{home}/.config", "#{home}/repo/.git", "#{home}/linked", "#{home}/pipe/.git"])
    env = clean_env(home)
    data = "#{home}/.local/share/wayu"
    fish = ENV['PATH'].split(':').map { |d| "#{d}/fish" }.find { |f| File.executable?(f) }
    TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'zsh')
    File.open("#{home}/.config/wayu/wayu.toml", 'a') { |f| f.puts "\n[prompt]\nenabled = true" }
    File.write("#{home}/repo/.git/HEAD", "ref: refs/heads/" + "x" * 8192 + "\n")
    File.write("#{home}/linked/.git", "gitdir: ../pipe/.git" + " " * 8192 + "\n")
    fifo = "#{home}/pipe/.git/HEAD"
    File.mkfifo(fifo)
    failures = []
    File.open(fifo, File::RDWR | File::NONBLOCK) do |writer|
      ['zsh', fish].compact.each do |exe|
        sh = File.basename(exe)
        TestCommand.capture3(env, @wayu_bin, 'build', '--shell', sh)
        %w[repo pipe linked].each do |dir|
          writer.syswrite("ref: refs/heads/not-a-file\n")
          args = sh == 'zsh' ? %w[-f -i -c] : %w[--no-config -i -c]
          branch = sh == 'zsh' ? '$_WAYU_GIT_BRANCH' : '$_wayu_git_branch'
          out, err, st = TestCommand.capture3(env.merge('TERM' => 'dumb'), exe, *args,
            "source '#{data}/core.#{sh}'; cd '#{home}/#{dir}'; _wayu_update_git_info; echo \"[#{branch}]\"")
          failures << "#{sh}/#{dir}: #{out[0,80].inspect} #{err[0,100]}" unless st.success? && out.strip == '[]'
        end
      end
    end
    check('git limits', failures.empty?, failures.join(' '))
  end

  # OKAMI-279: with `[prompt] enabled = true`, aliases and functions named
  # git/awk/sed/... (defined before or after wayu is sourced) must not change
  # or break the native prompt.
  def test_prompt_survives_hostile_commands
    print "Test: native prompt ignores user git/awk/sed aliases and functions... "
    home = "#{@tmp_home}/prompt_hostile"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p(["#{home}/.config", "#{home}/repo", "#{home}/bin"])
    env = clean_env(home)
    TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'zsh')
    cfg = "#{home}/.config/wayu"
    data = "#{home}/.local/share/wayu"
    File.write("#{cfg}/wayu.toml", File.read("#{cfg}/wayu.toml") +
               "\n[prompt]\nenabled = true\nformat = \"{dir}{git_branch}\"\n")
    TestCommand.capture3(env, @wayu_bin, 'build')
    git_env = clean_env(home, 'GIT_CONFIG_NOSYSTEM' => '1')
    TestCommand.capture3(git_env, 'git', 'init', '-q', '-b', 'hostile-br', "#{home}/repo")
    TestCommand.capture3(git_env, 'git', '-C', "#{home}/repo", '-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false',
                   'commit', '-q', '--allow-empty', '-m', 'init')
    File.write("#{home}/bin/go", "#!/bin/sh\necho 'go version go1.23.4 darwin/arm64'\n")
    File.chmod(0o755, "#{home}/bin/go")
    hostile = 'alias git=false awk=false sed=false head=false wc=false tr=false mktemp=false rm=false mv=false'
    funcs = 'git() { echo HIJACK; }; awk() { echo HIJACK; }; sed() { echo HIJACK; }'
    script = "#{hostile}\nsource '#{data}/init.zsh'\n#{funcs}\ncd '#{home}/repo'\n_wayu_update_git_info\n" \
             "_wayu_prompt_full; print -r -- \"$REPLY\"\nprint -r -- \"ver=$(_wayu_version_cmd golang)\""
    out, err, st = TestCommand.capture3(clean_env(home, 'PATH' => "#{home}/bin:/usr/bin:/bin"), 'zsh', '-f', '-i', '-c', script)
    lines = out.lines.map(&:strip)
    ok = st.success? && err.strip.empty? && lines[0].to_s.include?('hostile-br') && !out.include?('HIJACK') &&
         lines[1] == 'ver=1.23.4'
    check('prompt hostile', ok, "out=#{out.inspect} err=#{err.strip[0, 400]}")
  end

  # OKAMI-285: the native prompt leaves the keymap alone unless
  # `[prompt] vi_mode = true`; then zle-line-init / zle-keymap-select are
  # chained to widgets that already exist (not replaced), KEYTIMEOUT is not
  # exported, and re-sourcing doesn't chain wayu's widget to itself.
  def test_prompt_vi_mode_and_widgets
    [[false, 'emacs'], [true, 'viins']].each do |vi, keymap|
      print "Test: native prompt with vi_mode=#{vi}: keymap #{keymap}, widgets chained... "
      home = "#{@tmp_home}/prompt_vi_#{vi}"
      FileUtils.rm_rf(home)
      FileUtils.mkdir_p("#{home}/.config")
      # zsh picks the vi keymap itself when $EDITOR/$VISUAL mention vi.
      env = clean_env(home, 'EDITOR' => nil, 'VISUAL' => nil, 'KEYTIMEOUT' => nil)
      TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'zsh')
      cfg = "#{home}/.config/wayu"
      data = "#{home}/.local/share/wayu"
      File.write("#{cfg}/wayu.toml", File.read("#{cfg}/wayu.toml") +
                 "\n[prompt]\nenabled = true\n#{vi ? "vi_mode = true\n" : ''}")
      TestCommand.capture3(env, @wayu_bin, 'build')
      script = <<~SH
        my_line_init() { MY_INIT=1; }
        zle -N zle-line-init my_line_init
        source '#{data}/init.zsh'
        outer() { zle saved_line -- "$@"; }
        zle -A zle-line-init saved_line
        zle -N zle-line-init outer
        source '#{data}/init.zsh'
        print -r -- "map=$(bindkey -lL main) kt=${(t)KEYTIMEOUT}:$KEYTIMEOUT li=${widgets[zle-line-init]} prev=${widgets[_wayu_prev_zle-line-init]-none} prevprev=${widgets[_wayu_prev__wayu_prev_zle-line-init]-none}"
      SH
      out, err, st = TestCommand.capture3(env, 'zsh', '-f', '-i', '-c', script)
      want = if vi
               "map=bindkey -A viins main kt=integer:1 li=user:outer prev=user:my_line_init prevprev=none"
             else
               "map=bindkey -A emacs main kt=integer:40 li=user:outer prev=none prevprev=none"
             end
      check("vi_mode=#{vi}", st.success? && err.strip.empty? && out.strip == want,
            "out=#{out.strip.inspect} want=#{want.inspect} err=#{err.strip[0, 300]}")
    end
  end

  # OKAMI-285: the git segment reads the branch without running git (a
  # `git` that fails proves it): subdirectories, detached HEAD (short id),
  # `git worktree` checkouts (.git file) and leaving the repo.
  def test_prompt_git_branch_without_git
    print "Test: native prompt git branch is read without forking git... "
    home = "#{@tmp_home}/prompt_git"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p(["#{home}/.config", "#{home}/bin"])
    env = clean_env(home)
    TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'zsh')
    cfg = "#{home}/.config/wayu"
    data = "#{home}/.local/share/wayu"
    File.write("#{cfg}/wayu.toml", File.read("#{cfg}/wayu.toml") + "\n[prompt]\nenabled = true\n")
    TestCommand.capture3(env, @wayu_bin, 'build')
    git_env = clean_env(home, 'GIT_CONFIG_NOSYSTEM' => '1')
    g = ->(*a) { TestCommand.capture3(git_env, 'git', '-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false', *a) }
    g.call('init', '-q', '-b', 'main-br', "#{home}/repo")
    g.call('-C', "#{home}/repo", 'commit', '-q', '--allow-empty', '-m', 'one')
    FileUtils.mkdir_p("#{home}/repo/sub/deep")
    g.call('-C', "#{home}/repo", 'worktree', 'add', '-q', '-b', 'wt-br', "#{home}/wt")
    sha, = g.call('-C', "#{home}/repo", 'rev-parse', 'HEAD')
    File.write("#{home}/bin/git", "#!/bin/sh\necho GIT-RAN >&2\nexit 1\n")
    File.chmod(0o755, "#{home}/bin/git")
    script = <<~SH
      source '#{data}/init.zsh'
      for d in repo/sub/deep wt . ; do cd "$HOME/$d"; _wayu_update_git_info; print -rn -- "[$_WAYU_GIT_BRANCH|${_WAYU_GIT_DIR:t}]"; done
      print -r -- '#{sha.strip}' > "$HOME/repo/.git/HEAD"
      cd "$HOME/repo"; _wayu_update_git_info; print -r -- "[$_WAYU_GIT_BRANCH]"
    SH
    out, err, = TestCommand.capture3(clean_env(home, 'PATH' => "#{home}/bin:/usr/bin:/bin"), 'zsh', '-f', '-i', '-c', script)
    want = "[main-br|repo][wt-br|wt][|][#{sha.strip[0, 7]}]"
    check('git branch', out.strip == want && !err.include?('GIT-RAN'),
          "out=#{out.strip.inspect} want=#{want.inspect} err=#{err.strip[0, 300]}")
  end

  # OKAMI-343: a git branch (or tool version, shell name) containing `%` is
  # shown as is, never expanded as a prompt escape.
  def test_prompt_values_are_not_prompt_escapes
    print "Test: % in a git branch / context version is shown literally in the prompt... "
    home = "#{@tmp_home}/prompt_pct"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p("#{home}/.config")
    env = clean_env(home)
    TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'zsh')
    cfg = "#{home}/.config/wayu"
    data = "#{home}/.local/share/wayu"
    File.write("#{cfg}/wayu.toml", File.read("#{cfg}/wayu.toml") +
      "\n[prompt]\nenabled = true\nformat = \"<{git_branch}|{language_context}>\"\n" \
      "[prompt.git_branch]\nformat = \"$branch\"\n[prompt.contexts]\nrust = { format = \"v$version\", detect = [\"Cargo.toml\"] }\n")
    TestCommand.capture3(env, @wayu_bin, 'build')
    script = <<~'SH'
      source "$HOME/.local/share/wayu/init.zsh"
      _WAYU_GIT_BRANCH='feat%n-%D{%Y}' _WAYU_CONTEXT=rust _WAYU_CONTEXT_VER='1%m'
      _wayu_prompt_full; print -rP -- "$REPLY"
      _WAYU_CONTEXT=default SHELL=/bin/z%n; _wayu_prompt_full; print -rP -- "$REPLY"
    SH
    out, err, = TestCommand.capture3(env, 'zsh', '-f', '-i', '-c', script)
    want = ['<feat%n-%D{%Y}|v1%m>', '<feat%n-%D{%Y}|z%n>']
    check('prompt %', out.lines.map(&:strip) == want && err.strip.empty?,
          "out=#{out.inspect} want=#{want.inspect} err=#{err.strip[0, 300]}")
  end

  # The context's tool version runs from the prompt in whatever directory the
  # shell is in: a project with its own rust-toolchain(.toml), in the dir or a
  # parent (which can make rustup run a binary from the repo), gets no probe
  # at all; elsewhere the version is shown, stripped of control characters
  # (an OSC title sequence here), never written raw to the terminal.
  def test_prompt_version_probe_trust
    print "Test: native prompt version probe: skipped with rust-toolchain.toml, control chars stripped... "
    home = "#{@tmp_home}/prompt_version"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p(["#{home}/.config", "#{home}/bin"])
    env = clean_env(home, 'PATH' => "#{home}/bin:/usr/bin:/bin")
    TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'zsh')
    cfg = "#{home}/.config/wayu"
    data = "#{home}/.local/share/wayu"
    File.write("#{cfg}/wayu.toml", File.read("#{cfg}/wayu.toml") +
      "\n[prompt]\nenabled = true\nformat = \"<{language_context}>\"\n" \
      "[prompt.contexts]\nrust = { format = \"v$version\", detect = [\"Cargo.toml\"] }\n")
    TestCommand.capture3(env, @wayu_bin, 'build')
    results = []
    [['pinned', '.', 'rustc 9.9.9'], ['parent', '..', 'rustc 9.9.9'], ['plain', nil, 'rustc 9.9.9'],
     ['osc', nil, "rustc 1.0.0\\033]0;pwned\\007"]].each do |name, pin, says|
      # 'parent': the pin is in the project root, the shell in its src/.
      dir = name == 'parent' ? "#{home}/#{name}/src" : "#{home}/#{name}"
      FileUtils.mkdir_p(dir)
      File.write("#{dir}/Cargo.toml", "[package]\nname = \"x\"\n")
      File.write("#{dir}/#{pin}/rust-toolchain.toml", "[toolchain]\npath = \"#{home}/tc\"\n") if pin
      FileUtils.rm_f("#{home}/ran")
      File.write("#{home}/bin/rustc", "#!/bin/sh\ntouch \"$HOME/ran\"\nprintf '#{says}\\n'\n")
      File.chmod(0o755, "#{home}/bin/rustc")
      script = <<~SH
        zmodload zsh/zselect
        source '#{data}/init.zsh'
        got=0
        cd '#{dir}'; _wayu_detect_context
        for f in $precmd_functions; do $f; done
        zselect -t 500 -r $_WAYU_ASYNC_FD && _wayu_async_ready $_WAYU_ASYNC_FD && got=1
        _wayu_prompt_full; print -r -- "got=$got ctx=$_WAYU_CONTEXT prompt=$REPLY"
      SH
      out, err, = TestCommand.capture3(env, 'zsh', '-f', '-i', '-c', script)
      ran = File.exist?("#{home}/ran")
      ok = case name
           when 'pinned', 'parent' then !ran && out.include?('got=1 ctx=rust prompt=<v>')
           when 'plain' then ran && out.include?('prompt=<v9.9.9>')
           else ran && out.include?('prompt=<v1.0.0]0;pwned>') && !out.include?("\e]0;") && !out.include?("\a")
           end
      results << "#{name}: ran=#{ran} out=#{out.inspect} err=#{err.strip[0, 200]}" unless ok
    end
    check('version probe', results.empty?, results.join("\n  "))
  end

  # The prompt does bounded work per Enter: one async worker at a time, a
  # {localip} lookup at most every 60 s, a version probe once per project
  # directory (zsh).
  def test_prompt_per_prompt_cost
    print "Test: native prompt: one worker, cached {localip} and version probes (zsh)... "
    home = "#{@tmp_home}/prompt_cost"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p(["#{home}/.config", "#{home}/bin", "#{home}/repo", "#{home}/proj", "#{home}/other"])
    real_git = ENV['PATH'].split(':').map { |d| "#{d}/git" }.find { |f| File.executable?(f) }
    env = clean_env(home, 'PATH' => "#{home}/bin:/usr/bin:/bin:/usr/sbin:/sbin", 'GIT_CONFIG_NOSYSTEM' => '1')
    TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'zsh')
    cfg = "#{home}/.config/wayu"
    data = "#{home}/.local/share/wayu"
    File.write("#{cfg}/wayu.toml", File.read("#{cfg}/wayu.toml") +
      "\n[prompt]\nenabled = true\nformat = \"{localip}<{language_context}>\"\n" \
      "[prompt.contexts]\nrust = { format = \"v$version\", detect = [\"Cargo.toml\"] }\n")
    TestCommand.capture3(env, @wayu_bin, 'build')
    TestCommand.capture3(env, real_git, 'init', '-q', "#{home}/repo")
    File.write("#{home}/repo/untracked", "x\n")
    # git status stalls so a second worker would overlap the first.
    File.write("#{home}/bin/git", "#!/bin/sh\ncase \"$*\" in\n  *status*) sleep 4 ;;\n  *config*) exit 1 ;;\n" \
                                  "  *) exec #{real_git} \"$@\" ;;\nesac\n")
    File.write("#{home}/bin/ipconfig", "#!/bin/sh\necho x >> \"$HOME/ipcalls\"\necho 10.1.2.3\n")
    File.write("#{home}/bin/rustc", "#!/bin/sh\necho x >> \"$HOME/rustcalls\"\necho 'rustc 9.9.9'\n")
    %w[ipconfig rustc git].each { |f| File.chmod(0o755, "#{home}/bin/#{f}") }
    ['proj', 'other'].each { |d| File.write("#{home}/#{d}/Cargo.toml", "[package]\nname = \"x\"\n") }
    script = <<~SH
      zmodload zsh/zselect
      source '#{data}/init.zsh'
      run() { local f; for f in $precmd_functions; do $f; done; }
      wait_got() {
        while [[ -n $_WAYU_ASYNC_FD ]]; do
          zselect -t 600 -r $_WAYU_ASYNC_FD || return 1
          _wayu_async_ready $_WAYU_ASYNC_FD
        done
      }
      kids() { ps -A -o ppid= | grep -c "^ *$$\\$"; }
      base=$(kids)
      cd '#{home}/repo'; _wayu_detect_context
      for i in {1..10}; do run; done
      print -r -- "workers=$(( $(kids) - base ))"
      cd '#{home}/proj'; _wayu_detect_context
      run; wait_got
      for i in {1..4}; do run; done
      _wayu_prompt_full; print -r -- "prompt=$REPLY"
      cd '#{home}/other'; _wayu_detect_context; run; wait_got
      cd '#{home}/proj'; _wayu_detect_context; run
      print -r -- "ver=$_WAYU_CONTEXT_VER"
    SH
    out, err, = TestCommand.capture3(env, 'zsh', '-f', '-i', '-c', script)
    count = ->(f) { File.exist?("#{home}/#{f}") ? File.read("#{home}/#{f}").lines.size : 0 }
    workers = out[/workers=(\d+)/, 1].to_i
    ok = workers <= 1 && count.call('ipcalls') == 1 && count.call('rustcalls') == 2 &&
         out.include?('prompt=10.1.2.3<v9.9.9>') && out.include?('ver=rustc 9.9.9') == false &&
         out.include?('ver=9.9.9')
    check('per-prompt cost', ok, "workers=#{workers} ip=#{count.call('ipcalls')} rustc=#{count.call('rustcalls')} " \
                                 "out=#{out.inspect} err=#{err.strip[0, 300]}")
  end

  # OKAMI-284: turbo.<ext> is the same generated output as core.<ext>, so a
  # shell that sources turbo ends up exactly like one that sources init:
  # same PATH, aliases, [env], functions (user + [tools] lazy wrappers),
  # completions and prompt hooks. A mutation keeps turbo in step.
  def test_init_and_turbo_define_the_same
    %w[zsh bash].each do |sh|
      print "Test: #{sh} init.#{sh} and turbo.#{sh} define the same things... "
      home, data, env, cfg = setup_home("turbo_#{sh}", sh)
      FileUtils.mkdir_p("#{home}/pbin")
      write_entries(paths: { 'pbin' => '~/pbin' }, aliases: ALIASES, env: { 'PARITY' => '$HOME/x' }, data: data)
      File.write("#{cfg}/wayu.toml", File.read("#{cfg}/wayu.toml") + (sh == 'zsh' ? "\n[prompt]\nenabled = true\n" : ''))
      TestCommand.capture3(env, @wayu_bin, '--shell', sh, 'build')
      _, terr, tst = TestCommand.capture3(env, @wayu_bin, '--shell', sh, 'export', '--turbo')
      TestCommand.capture3(env, @wayu_bin, '--shell', sh, 'alias', 'add', 'parity_late', 'echo late')
      probe = if sh == 'zsh'
                'print -r -- "PATH=$PATH"; alias; print -l ${(ok)functions}; print -r -- "precmd=$precmd_functions chpwd=$chpwd_functions"; ' \
                  'print -r -- "comp=${_comps[wayu]-none} PARITY=$PARITY prompt=${PROMPT:+set}"'
              else
                'echo "PATH=$PATH"; alias; declare -F; complete -p wayu; echo "PARITY=$PARITY PC=$PROMPT_COMMAND"'
              end
      run = lambda do |file|
        args = sh == 'zsh' ? ['zsh', '-f', '-i', '-c'] : ['bash', '--norc', '-c']
        TestCommand.capture3(env, *args, "source '#{data}/#{file}' >/dev/null 2>&1; #{probe}")
      end
      run.call("init.#{sh}") # warm-up: first zsh rebuilds the completion dump
      init_out, init_err, = run.call("init.#{sh}")
      turbo_out, turbo_err, = run.call("turbo.#{sh}")
      same_file = File.read("#{data}/turbo.#{sh}") == File.read("#{data}/core.#{sh}")
      ok = tst.success? && same_file && init_out == turbo_out && init_out.include?("#{home}/pbin") &&
           init_out.include?('parity_late') && init_out.include?('myfn') && init_out.include?("PARITY=#{home}/x") &&
           init_err.strip.empty? && turbo_err.strip.empty?
      check("#{sh} turbo parity", ok,
            "turbo=#{tst.exitstatus} #{terr.strip[0, 200]} same_file=#{same_file} " \
            "diff=#{(init_out.lines - turbo_out.lines).first(3).inspect}/#{(turbo_out.lines - init_out.lines).first(3).inspect} " \
            "err=#{(init_err + turbo_err).strip[0, 300]}")
    end
  end

  # `wayu init` on a fresh HOME used to print "ERROR: File not found:
  # .../wayu.toml" (startup pre-read of the not-yet-created file).
  def test_fresh_init_has_no_error_output
    print "Test: wayu init on a fresh HOME writes nothing to stderr... "
    home = "#{@tmp_home}/fresh_init"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p(home)
    env = { 'HOME' => home, 'SHELL' => '/bin/zsh', 'ZDOTDIR' => nil, 'WAYU_CONFIG' => nil,
            'XDG_CONFIG_HOME' => nil, 'XDG_DATA_HOME' => nil }
    _, err, st = TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'zsh')
    check('fresh init', st.success? && err.strip.empty? && File.exist?("#{home}/.config/wayu/wayu.toml") &&
                        File.exist?("#{home}/.local/share/wayu/init.zsh"),
          "exit=#{st.exitstatus} err=#{err.strip[0, 300]}")
  end
end

if __FILE__ == $0
  GeneratedShellTest.new.run
end
