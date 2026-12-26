#!/usr/bin/env ruby
# Integration tests for `wayu optimize` (OKAMI-373) and the startup-file
# notice / auto_optimize / doctor check (OKAMI-374).
#
# Each test builds its own HOME (ZDOTDIR = HOME) with wayu loaded from
# .zshenv and installer lines appended to .zshrc, like a real machine. A fake
# `fakegen` binary stands in for tools whose completion/init output gets
# sourced; `~/.grok/completions/zsh/_grok` for a completion dir.

require_relative 'command'
require 'open3'
require 'fileutils'
require_relative 'test_helper'

class OptimizeIntegrationTest
  include WayuTestHelper

  LOADER = "source \"${WAYU_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/wayu}/init.zsh\"\n"

  INSTALLER_START = <<~'RC'
    # installers appended these
    fpath=(~/.grok/completions/zsh $fpath)
    autoload -Uz compinit && compinit
    export PATH="$HOME/.grok/bin:$PATH"
  RC
  INSTALLER_EXPORTS = <<~'RC'
    export EDITOR=nvim
    export NVM_DIR="$HOME/.nvm"
    export OPENAI_API_KEY=sk-testabcdefghijklmnopqrstuvwxyz012345
  RC
  INSTALLER_GENERATORS = <<~'RC'
    source <(fakegen completion zsh)
    eval "$(fakegen init zsh)"
    alias ll='ls -la'
  RC
  INSTALLER_REST = <<~'RC'
    [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
    if [[ -n $ZSH_VERSION ]]; then
      alias inside_if=yes
    fi
  RC

  ZSHRC = INSTALLER_START + INSTALLER_EXPORTS + INSTALLER_GENERATORS + INSTALLER_REST

  # Shell state compared before/after: PATH, fpath, aliases, the constants
  # and the generators' effects, the grok completion.
  ZSH_PROBE = 'print -r -- "PATH=$PATH"; print -r -- "FPATH=${(j.:.)fpath}"; alias | sort; ' \
              'for v in EDITOR NVM_DIR OPENAI_API_KEY FAKEGEN_INIT fakegen_comp; do print -r -- "$v=${(P)v-unset}"; done; ' \
              'print -r -- "comp_grok=${_comps[grok]-none}"; whence -w fg_fn'

  def initialize
    setup_test_env
  end

  def run
    puts "🧹 Testing wayu optimize..."
    puts

    begin
      build_project
      test_preview_requires_yes
      test_scope_and_masking
      test_apply_equivalent_and_idempotent
      test_order_after_refused_entry
      test_partial_statements_stay
      test_conditional_loader_moves_nothing
      test_kept_statement_preserves_order
      test_lines_stay_in_files_other_shells_read
      test_constants_that_stay_are_unknown_later
      test_appended_dirs_stay
      test_bash_function_body_stays
      test_backup_restore_undoes
      test_fish_apply_equivalent_and_restore
      test_bash_generator_and_alias
      test_prompt_notice_once
      test_notify_read_only
      test_auto_optimize
      test_doctor_check_and_fix
      test_config_scan_zdotdir_and_markers
      test_config_scan_whole_block
      test_scan_concurrent_edit
      test_eval_loader_limits
      test_constant_reassignment
      test_generator_precedence
      test_optimize_concurrent_update
    ensure
      teardown_test_env
    end

    print_summary("optimize")
    exit(@failed > 0 ? 1 : 0)
  end

  private

  def check(label, ok, detail = '')
    print "#{label}... "
    if ok
      puts "✓"
      @passed += 1
    else
      puts "✗"
      puts "  #{detail}"
      @failed += 1
    end
  end

  def make_home(name, shell: 'zsh')
    home = "#{@tmp_home}/#{name}"
    FileUtils.rm_rf(home)
    FileUtils.mkdir_p(["#{home}/.config", "#{home}/fbin", "#{home}/.grok/completions/zsh", "#{home}/.grok/bin", "#{home}/.nvm"])
    File.write("#{home}/fbin/fakegen", <<~'SH')
      #!/bin/sh
      : > "$HOME/.fakegen_ran"
      case "$1" in
        completion) echo 'fakegen_comp=1'; echo "alias fgc='echo comp'" ;;
        init) echo 'export FAKEGEN_INIT=1'; echo 'fg_fn() { echo fn; }' ;;
      esac
    SH
    File.chmod(0o755, "#{home}/fbin/fakegen")
    File.write("#{home}/.grok/completions/zsh/_grok", "#compdef grok\n_arguments '*:file:_files'\n")
    env = { 'HOME' => home, 'SHELL' => "/bin/#{shell}", 'PATH' => "#{home}/fbin:/usr/bin:/bin:/usr/sbin:/sbin",
            'ZDOTDIR' => (shell == 'zsh' ? home : nil), 'WAYU_CONFIG' => nil, 'WAYU_CONFIG_DIR' => nil,
            'WAYU_DATA_DIR' => nil, 'XDG_CONFIG_HOME' => nil, 'XDG_DATA_HOME' => nil, 'XDG_CACHE_HOME' => nil }
    TestCommand.capture3(env, @wayu_bin, 'init', '--shell', shell, stdin_data: '')
    File.open("#{home}/.config/wayu/wayu.toml", 'a') { |f| f.puts "\n[secrets]\nbackend = \"file\"" }
    if shell == 'zsh'
      File.write("#{home}/.zshenv", LOADER)
      File.write("#{home}/.zshrc", ZSHRC)
    end
    [home, env]
  end

  def wayu(env, *args)
    out, err, st = TestCommand.capture3(env, @wayu_bin, *args, stdin_data: '')
    [out + err, st]
  end

  def zsh_probe(env, probe = ZSH_PROBE)
    out, err, = TestCommand.capture3(env, 'zsh', '-i', '-c', probe, stdin_data: '')
    [out, err]
  end

  def test_preview_requires_yes
    home, env = make_home('preview')
    out, st = wayu(env, 'optimize')
    check('Test 1: optimize without --yes shows the diff and exits 64',
          st.exitstatus == 64 && out.include?('@@ -5,1 +1,0 @@') && out.include?('--yes') &&
            File.read("#{home}/.zshrc") == ZSHRC, "exit=#{st.exitstatus} out=#{out[0, 600]}")
    entries = "#{home}/.local/share/wayu/entries.json"
    before = File.binread(entries) if File.exist?(entries)
    out, st = wayu(env, 'optimize', '--dry-run')
    after = File.binread(entries) if File.exist?(entries)
    check('Test 2: --dry-run prints the plan, exits 0, writes nothing',
          st.success? && out.match?(/generator\s*│\s*fakegen/) && out.match?(/compinit\s*│\s*removed/) &&
            File.read("#{home}/.zshrc") == ZSHRC && before == after,
          "exit=#{st.exitstatus} out=#{out[0, 600]}")
    check('Test 2b: the diff and the plan never show a secret value',
          !out.include?('sk-test') && out.include?('(line of secret OPENAI_API_KEY, value hidden)'),
          out[0, 1500])
    out, st = wayu(env, 'optimize', '--check')
    check('Test 3: --check lists the lines and exits 1', st.exitstatus == 1 && out.include?('9 lines can be optimized'),
          "exit=#{st.exitstatus} out=#{out}")
  end

  def test_scope_and_masking
    home, env = make_home('scope')
    _, added = wayu(env, 'const', 'add', 'ONLY_RUN', 'test-before', '--run-only')
    File.write("#{home}/.zshrc", <<~'RC')
      export ONLY_RUN=marker_after
      alias deploy='echo marker_alias'
      export PLAIN=marker_plain
      eval "$(fakegen init marker_arg)"
      # marker_context
      echo marker_kept
    RC
    previews = [%w[optimize --dry-run], %w[optimize --check], %w[doctor], %w[doctor --json]]
               .map { |args| wayu(env, *args).first }
    out, applied = wayu(env, 'optimize', '--yes')
    check('Test: startup line values and diff context are private',
          previews.all? { |s| s.include?('ONLY_RUN') && !s.include?('marker_') } && !out.include?('marker_'))
    data = "#{home}/.local/share/wayu"
    secret = JSON.parse(File.read("#{data}/secrets.json"))
    entry = JSON.parse(File.read("#{data}/entries.json"))['env'].find { |e| e['name'] == 'ONLY_RUN' }
    run, st = wayu(env, 'secrets', 'run', 'ONLY_RUN', '--', 'printenv', 'ONLY_RUN')
    shell, = zsh_probe(env, 'echo "scope=${ONLY_RUN-unset}"')
    check('Test: optimize retains run-only in both stores and only injects it for secrets run',
          added.success? && applied.success? && secret['run_only'] == ['ONLY_RUN'] && entry['run_only'] &&
            st.success? && run.strip == 'marker_after' && shell.include?('scope=unset'), "status=#{applied.exitstatus} run=#{st.exitstatus}")
  end

  def test_apply_equivalent_and_idempotent
    home, env = make_home('apply')
    before, berr = zsh_probe(env)
    out, st = wayu(env, 'optimize', '--yes')
    rc = File.read("#{home}/.zshrc")
    check('Test 4: --yes moves 9 lines and keeps the rest',
          st.success? && out.include?('Moved 9 lines') && out.include?('backup still holds the secret value in plaintext') &&
            rc.include?('[ -s "$NVM_DIR/nvm.sh" ]') &&
            rc.include?('alias inside_if=yes') && !rc.include?('fakegen') && !rc.include?('compinit'),
          "exit=#{st.exitstatus} out=#{out[0, 500]} rc=#{rc}")
    store = JSON.parse(File.read("#{home}/.local/share/wayu/entries.json"))
    env_names = store['env'].map { |e| e['name'] }
    secret = store['env'].find { |e| e['name'] == 'OPENAI_API_KEY' }
    check('Test 5: entries.json gets paths, fpath, generators, alias, constants (API key encrypted)',
          store['paths'].map { |p| p['dir'] } == ['$HOME/.grok/bin'] && store['fpath'] == ['$HOME/.grok/completions/zsh'] &&
            store['generators'].map { |g| g['args'] } == ['completion zsh', 'init zsh'] &&
            store['aliases'] == [{ 'name' => 'll', 'value' => 'ls -la' }] && env_names == %w[EDITOR NVM_DIR OPENAI_API_KEY] &&
            secret && secret['secret'] == true && !secret.key?('value') &&
            !File.read("#{home}/.local/share/wayu/entries.json").include?('sk-test'),
          JSON.pretty_generate(store))
    after, aerr = zsh_probe(env)
    check('Test 6: startup state is identical (PATH, fpath, aliases, env, generators, completions)',
          before == after && before.include?('comp_grok=_grok') && before.include?('FAKEGEN_INIT=1') &&
            before.include?('OPENAI_API_KEY=sk-test') && before.include?('fg_fn: function'),
          "before=#{before}\nafter=#{after}\nberr=#{berr[0, 300]}\naerr=#{aerr[0, 300]}")
    out, st = wayu(env, 'optimize', '--yes')
    out2, st2 = wayu(env, 'optimize', '--check')
    check('Test 7: second run changes nothing (exit 0); --check exits 0',
          st.success? && out.include?('Nothing to optimize') && File.read("#{home}/.zshrc") == rc && st2.exitstatus == 0,
          "exit=#{st.exitstatus}/#{st2.exitstatus} out=#{out} #{out2}")
  end

  # A line whose entry the store refuses (`time` is a reserved word) stays;
  # it used to fail the whole run.
  def test_order_after_refused_entry
    home, env = make_home('refused')
    refused = "alias time=\"command time -p\"\n"
    kept = "#{refused}alias ok1=ls\n"
    File.write("#{home}/.zshrc", "alias first=ls\n\n# installer\n#{kept}")
    out, st = wayu(env, 'optimize', '--shell', 'zsh', '--yes')
    check('Test 7b: a refused line protects the following lines',
          st.exitstatus == 0 && File.read("#{home}/.zshrc") == "\n# installer\n#{kept}" &&
            out.include?('.zshrc:4 stays in place'),
          "exit=#{st.exitstatus} out=#{out[0, 500]} rc=#{File.read("#{home}/.zshrc")}")
    list, lst = wayu(env, 'alias', 'list')
    out, st = wayu(env, 'optimize', '--shell', 'zsh', '--check')
    check('Test 7c: the store is readable, has the moved alias, and nothing is left to move',
          lst.exitstatus == 0 && list.include?('first') && !list.include?('ok1') && st.exitstatus == 0,
          "list exit=#{lst.exitstatus} #{list[0, 400]}\ncheck exit=#{st.exitstatus} #{out[0, 400]}")
  end

  # Lines that are only a part of a statement stay where they are.
  def test_partial_statements_stay
    home, env = make_home('partial')
    partial = <<~'RC'
      [[ -d /nonexistent-dir-zz ]] &&
        export ONLY_IF_DIR=yes
      f() {
        echo "}"
        export INSIDE_FUNCTION=1
      }
      g()
        export BODY_OF_G=1
    RC
    kept = "#{partial}alias keepme2=ls\n"
    File.write("#{home}/.zshrc", kept)
    out, st = wayu(env, 'optimize', '--shell', 'zsh', '--yes')
    ef = "#{home}/.local/share/wayu/entries.json"
    store = File.exist?(ef) ? File.read(ef) : ''
    check('Test 7d: continued lines and function bodies stay byte for byte with following lines',
          st.exitstatus == 0 && File.read("#{home}/.zshrc") == kept && !store.include?('keepme2') &&
            %w[ONLY_IF_DIR INSIDE_FUNCTION BODY_OF_G].none? { |n| store.include?(n) },
          "exit=#{st.exitstatus} out=#{out[0, 500]} rc=#{File.read("#{home}/.zshrc")} store=#{store}")
  end

  def test_kept_statement_preserves_order
    home, env = make_home('barrier')
    rc = <<~'RC'
      export FIRST_MOVES=1
      if [[ -d "$HOME/fbin" ]]; then
        export PATH="$HOME/fbin:$PATH"
      fi
      eval "$(fakegen init zsh)"
    RC
    File.write("#{home}/.zshrc", rc)
    File.write("#{home}/.zlogin", "alias after=ls\n")
    env['PATH'] = '/usr/bin:/bin'
    preview, = wayu(env, 'optimize', '--dry-run')
    out, st = wayu(env, 'optimize', '--yes')
    shell, = zsh_probe(env, 'echo "$FAKEGEN_INIT $FIRST_MOVES"')
    check('Test: no generator jumps over a kept PATH setup, including across files',
          preview.include?('.zshrc:2 stays') && st.success? && shell.strip == '1 1' &&
            File.read("#{home}/.zshrc") == rc.lines.drop(1).join &&
            File.read("#{home}/.zlogin") == "alias after=ls\n", "#{out} #{shell}")
  end

  # A new shell's output, started with nothing of this process's environment.
  def shell_probe(env, *cmd)
    clean = { 'HOME' => env['HOME'], 'TERM' => 'xterm', 'PATH' => '/usr/bin:/bin' }
    out, = TestCommand.capture3(clean, *cmd, stdin_data: '', unsetenv_others: true)
    out
  end

  # Writes `files` (name => content) in a new HOME, runs --check and --yes,
  # and checks that nothing moved: exit codes, the files' bytes, and what
  # `probes` print in new shells (`expected`) before and after. Returns the
  # output of --check.
  def expect_nothing_moves(label, name, shell, files, probes, expected)
    home, env = make_home(name, shell: shell)
    yield home if block_given?
    %w[.zshenv .zshrc .zlogin .bash_profile .bashrc].each { |f| FileUtils.rm_f("#{home}/#{f}") }
    files.each { |f, content| File.write("#{home}/#{f}", content) }
    before = probes.map { |p| shell_probe(env, *p) }
    list, lst = wayu(env, 'optimize', '--shell', shell, '--check')
    out, st = wayu(env, 'optimize', '--shell', shell, '--yes')
    after = probes.map { |p| shell_probe(env, *p) }
    same = files.all? { |f, content| File.binread("#{home}/#{f}") == content.b }
    check(label, lst.exitstatus == 0 && st.exitstatus == 0 && same && before == expected && after == expected,
          "check exit=#{lst.exitstatus} #{list[0, 400]}\n  yes exit=#{st.exitstatus} #{out[0, 400]}\n  " \
          "files unchanged=#{same} before=#{before} after=#{after} expected=#{expected}")
    list
  end

  def bash?
    found = ENV['PATH'].split(':').any? { |d| File.executable?("#{d}/bash") }
    puts 'skipped: no bash' unless found
    found
  end

  BASH_LOADER = LOADER.sub('init.zsh', 'init.bash')

  # The lines after a loader that runs only under a condition also run when
  # wayu is not loaded.
  def test_conditional_loader_moves_nothing
    list = expect_nothing_moves(
      'Test 7e: the lines after a conditional loader stay', 'conditional', 'zsh',
      { '.zshrc' => "[[ -n \"$LOAD_WAYU\" ]] && #{LOADER}export AFTER_LOADER=1\n" },
      [['zsh', '-i', '-c', 'echo ${AFTER_LOADER-unset}']], ["1\n"]
    )
    check('Test 7f: --check names the loader line and says why',
          list.include?(".zshrc:1 loads wayu, but not as a plain 'source' line"), list)
  end

  # A line stays in a file that is also read by shells that don't load wayu.
  def test_lines_stay_in_files_other_shells_read
    list = expect_nothing_moves(
      'Test 7g: zsh: .zlogin lines stay when .zshrc loads wayu', 'zlogin', 'zsh',
      { '.zshrc' => LOADER, '.zlogin' => "export FROM_ZLOGIN=1\n" },
      [['zsh', '-i', '-c', 'echo ${FROM_ZLOGIN-unset}'], ['zsh', '-l', '-c', 'echo ${FROM_ZLOGIN-unset}']],
      ["unset\n", "1\n"]
    )
    check('Test 7h: --check names the file whose line stays and the one that loads wayu',
          list.include?('.zlogin: 1 line') && list.include?('wayu is loaded from ~/.zshrc'), list)
    return unless bash?

    list = expect_nothing_moves(
      'Test 7i: bash: .bashrc lines stay when .bash_profile loads wayu', 'bashrc', 'bash',
      { '.bash_profile' => BASH_LOADER, '.bashrc' => "export FROM_BASHRC=1\n" },
      [['bash', '-i', '-c', 'echo ${FROM_BASHRC-unset}']], ["1\n"]
    )
    check('Test 7j: --check names both bash files',
          list.include?('.bashrc: 1 line') && list.include?('wayu is loaded from ~/.bash_profile'), list)
  end

  # A constant that stays in its file is not one wayu has: a line of a later
  # file that uses it stays too.
  def test_constants_that_stay_are_unknown_later
    list = expect_nothing_moves(
      'Test 7n: zsh: a .zlogin line stays when it uses a constant that stays in .zshrc', 'known', 'zsh',
      { '.zprofile' => LOADER, '.zshrc' => "export BASE=/opt/x\n", '.zlogin' => "export PATH=\"$BASE/bin:$PATH\"\n" },
      [['zsh', '-l', '-i', '-c', 'print -r -- $path[1]']], ["/opt/x/bin\n"]
    )
    check('Test 7o: --check names .zshrc only', list.include?('.zshrc: 1 line stays') && !list.include?('.zlogin'), list)
  end

  # An appended directory stays behind the ones the shell already had.
  def test_appended_dirs_stay
    expect_nothing_moves(
      'Test 7k: a directory appended to PATH stays last', 'append_path', 'zsh',
      { '.zshrc' => "#{LOADER}export PATH=\"$PATH:$HOME/fallback/bin\"\n" },
      [['zsh', '-i', '-c', 'uname']], [`/usr/bin/uname`]
    ) do |home|
      FileUtils.mkdir_p("#{home}/fallback/bin")
      File.write("#{home}/fallback/bin/uname", "#!/bin/sh\necho fallback\n")
      File.chmod(0o755, "#{home}/fallback/bin/uname")
    end
    expect_nothing_moves(
      'Test 7l: a directory appended to fpath stays last', 'append_fpath', 'zsh',
      { '.zshrc' => "#{LOADER}fpath+=(~/fallback)\n" },
      [['zsh', '-i', '-c', '[[ $fpath[-1] == ~/fallback && $fpath[1] != ~/fallback ]] && echo last']], ["last\n"]
    ) { |home| FileUtils.mkdir_p("#{home}/fallback") }
  end

  # bash: the `}` of `echo }` does not end the function.
  def test_bash_function_body_stays
    return unless bash?

    expect_nothing_moves(
      'Test 7m: bash: a function body with an unquoted } argument stays', 'bash_brace', 'bash',
      { '.bashrc' => "#{BASH_LOADER}f() {\n  echo }\n  export INSIDE_BASH_FN=1\n}\n" },
      [['bash', '-i', '-c', 'echo ${INSIDE_BASH_FN-unset}; f >/dev/null; echo ${INSIDE_BASH_FN-unset}']], ["unset\n1\n"]
    )
  end

  def test_backup_restore_undoes
    home, env = make_home('restore')
    wayu(env, 'optimize', '--yes')
    out, st = wayu(env, 'backup', 'restore', '.zshrc', '--yes')
    check('Test 8: wayu backup restore .zshrc brings the original file back',
          st.success? && File.read("#{home}/.zshrc") == ZSHRC, "exit=#{st.exitstatus} out=#{out}")
  end

  FISH_LOADER = "if test -n \"$WAYU_DATA_DIR\"; source $WAYU_DATA_DIR/init.fish; else if test -n \"$XDG_DATA_HOME\"; " \
                "source $XDG_DATA_HOME/wayu/init.fish; else; source ~/.local/share/wayu/init.fish; end\n"

  FISH_RC = <<~'RC'
    alias ll 'ls -la'
    set -gx EDITOR vim
    fish_add_path $HOME/.grok/bin
    if status is-interactive
        set -g kept_in_block yes
    end
  RC

  def test_fish_apply_equivalent_and_restore
    fish = ENV['PATH'].split(':').map { |d| "#{d}/fish" }.find { |f| File.executable?(f) }
    unless fish
      puts 'Test 8b: fish optimize... SKIP (fish not installed)'
      return
    end
    home, env = make_home('fish', shell: 'fish')
    conf = "#{home}/.config/fish/config.fish"
    FileUtils.mkdir_p(File.dirname(conf))
    original = FISH_LOADER + FISH_RC
    File.write(conf, original)
    probe = 'echo PATH=$PATH; functions -q ll; echo LL=$status; echo (ll -d / | wc -l); echo EDITOR=$EDITOR; echo KEPT=$kept_in_block'
    fenv = env.merge('PATH' => "#{File.dirname(fish)}:#{env['PATH']}")
    before, = TestCommand.capture3(fenv, fish, '-i', '-c', probe, stdin_data: '')
    out, st = wayu(fenv, 'optimize', '--yes', '--shell', 'fish')
    after, aerr = TestCommand.capture3(fenv, fish, '-i', '-c', probe, stdin_data: '')
    rc = File.read(conf)
    check('Test 8c: fish: optimize moves alias, constant and PATH dir, keeps the interactive block',
          st.success? && out.include?('Moved 3 lines') && rc.include?('if status is-interactive') &&
            rc.include?('set -g kept_in_block yes') && !rc.include?('alias ll') && !rc.include?('EDITOR') &&
            !rc.include?('fish_add_path'),
          "exit=#{st.exitstatus} out=#{out[0, 500]} rc=#{rc}")
    check('Test 8d: fish: startup state is identical after optimize',
          before == after && before.include?('LL=0') && before.include?('EDITOR=vim') && before.include?("#{home}/.grok/bin") &&
            before.include?('KEPT=yes'),
          "before=#{before}\nafter=#{after}\naerr=#{aerr[0, 300]}")
    out, st = wayu(fenv, 'backup', 'restore', conf, '--yes')
    check('Test 8e: fish: backup restore of config.fish brings the original bytes back',
          st.success? && File.read(conf) == original, "exit=#{st.exitstatus} out=#{out[0, 400]}")
  end

  def test_bash_generator_and_alias
    home, env = make_home('bash', shell: 'bash')
    rc = "#{LOADER.sub('init.zsh', 'init.bash')}source <(fakegen completion bash)\nalias ll='ls -la'\nexport PATH=\"$PATH:$HOME/.grok/bin\"\n"
    File.write("#{home}/.bashrc", rc)
    probe = 'echo "PATH=$PATH"; alias; echo "fakegen_comp=${fakegen_comp-unset}"'
    before, = TestCommand.capture3(env, 'bash', '-i', '-c', probe, stdin_data: '')
    out, st = wayu(env, 'optimize', '--yes', '--shell', 'bash')
    after, = TestCommand.capture3(env, 'bash', '-i', '-c', probe, stdin_data: '')
    left = File.read("#{home}/.bashrc")
    # bash 3.2 (macOS /bin/bash) can't `source <(...)`, so `before` may lack
    # the generator's effects; after the move it works in every bash.
    check('Test 9: bash: generator and alias move into wayu, an appended PATH dir stays',
          st.success? && left == "#{BASH_LOADER}export PATH=\"$PATH:$HOME/.grok/bin\"\n" &&
            before[/^PATH=.*/] == after[/^PATH=.*/] && before.include?("alias ll='ls -la'") &&
            after.include?("alias ll='ls -la'") && after.include?('fakegen_comp=1') && after.include?("alias fgc='echo comp'") &&
            after.include?("#{home}/.grok/bin"),
          "exit=#{st.exitstatus} out=#{out[0, 400]}\nbefore=#{before}\nafter=#{after}\nrc=#{left}")
  end

  # The prompt hook prints the notice once per change, without forking when
  # nothing changed.
  def test_prompt_notice_once
    home, env = make_home('notice')
    File.write("#{home}/.zshrc", "export KEPT_ONE=x\n")
    wayu(env, 'optimize', '--yes') # moves it, writes the stamp
    hook = 'for f in $precmd_functions; do $f; done'
    _, err1 = zsh_probe(env, hook)
    stamp = "#{home}/.local/share/wayu/rc_check.stamp"
    past = Time.now - 60
    File.utime(past, past, stamp) if File.exist?(stamp)
    File.open("#{home}/.zshrc", 'a') { |f| f.puts "source <(fakegen completion zsh)\nalias newer=yes" }
    _, err2 = zsh_probe(env, hook)
    _, err3 = zsh_probe(env, hook)
    check('Test 10: notice printed once after the rc file changed',
          !err1.include?('can be optimized') &&
            err2.include?('wayu: ~/.zshrc changed: 2 lines can be optimized (wayu optimize)') &&
            !err3.include?('can be optimized') && File.read("#{home}/.zshrc").include?('alias newer=yes'),
          "err1=#{err1[0, 300]}\nerr2=#{err2[0, 300]}\nerr3=#{err3[0, 300]}")
  end

  def test_notify_read_only
    {'--dry-run' => 0, '--check' => 1}.each do |flag, status|
      home, env = make_home("preview_#{flag}")
      File.open("#{home}/.config/wayu/wayu.toml", 'a') { |f| f.puts "\n[settings]\nauto_optimize = true" }
      rc = "#{home}/.zshrc"
      File.write(rc, "alias auto_one=yes\n")
      data = "#{home}/.local/share/wayu"
      files = [rc, "#{data}/entries.json", "#{data}/rc_check.stamp"]
      snapshot = -> { files.map { |path| File.binread(path) if File.exist?(path) } }
      before = snapshot.call
      out, st = wayu(env, 'optimize', '--notify', flag)
      check("Test: #{flag} takes precedence over auto_optimize and --notify",
            st.exitstatus == status && before == snapshot.call, out)
    end
  end

  def test_auto_optimize
    home, env = make_home('auto')
    File.open("#{home}/.config/wayu/wayu.toml", 'a') { |f| f.puts "\n[settings]\nauto_optimize = true" }
    File.write("#{home}/.zshrc", "alias auto_one=yes\n")
    _, err = zsh_probe(env, 'for f in $precmd_functions; do $f; done')
    ef = "#{home}/.local/share/wayu/entries.json"
    store = File.exist?(ef) ? JSON.parse(File.read(ef)) : { 'aliases' => [] }
    backups = Dir.glob("#{home}/.local/share/wayu/backup/.zshrc.backup.*")
    check('Test 11: auto_optimize moves the lines (with a backup) and says so',
          err.include?('auto_optimize moved 1 line') && File.read("#{home}/.zshrc").strip.empty? &&
            store['aliases'].any? { |a| a['name'] == 'auto_one' } && backups.size == 1,
          "err=#{err[0, 400]} rc=#{File.read("#{home}/.zshrc")} backups=#{backups}")
    out, st = wayu(env, 'toml', 'validate')
    check('Test 12: [settings] auto_optimize is a known key', st.success? && !out.include?('auto_optimize'), out)
  end

  def test_doctor_check_and_fix
    home, env = make_home('doctor')
    FileUtils.rm_f("#{home}/.fakegen_ran")
    out, = wayu(env, 'doctor', '--json')
    ran = File.exist?("#{home}/.fakegen_ran")
    checks = JSON.parse(out[out.index('{')..])['checks'] rescue []
    c = checks.find { |x| x['name'] == 'startup files' }
    check('Test 13: doctor reports the optimizable lines without running rc commands',
          c && c['status'] == 'warning' && c['fixable'] == true && c['message'].include?('~250 ms') &&
            c['message'].include?('fakegen') && c['message'].include?('(runs a command every start)') && !ran,
          "ran=#{ran} #{c.inspect}")
    out, = wayu(env, 'doctor', '--fix', '--yes')
    check('Test 14: doctor --fix --yes runs optimize',
          out.include?('moved 9 lines into wayu') && out.include?('still holds the secret value in plaintext') && !File.read("#{home}/.zshrc").include?('fakegen'), out[-800..] || out)
  end

  # A validator runs outside the config lock. Simulate an edit during that interval.
  def test_scan_concurrent_edit
    %w[replace create remove source].each do |mode|
      home, env = make_home("scan_#{mode}")
      extra = "#{home}/.config/wayu/extra.zsh"
      File.write("#{home}/.zshrc", "export PATH=\"$HOME/bin:$PATH\"\n")
      FileUtils.rm_f(extra) if mode == 'create'
      validator = "#{home}/fbin/zsh"
      File.write(validator, <<~'SH')
        #!/bin/sh
        if [ "$1" = -fn ]; then
          if [ "$CHANGE" = source ]; then
            echo '# changed' >> "$HOME/.zshrc"
          elif [ "$CHANGE" = remove ]; then
            rm "$EXTRA"
          else
            echo 'export EDITED=two' >> "$EXTRA"
          fi
        fi
        exec /bin/zsh "$@"
      SH
      File.chmod(0o755, validator)
      expected = (File.file?(extra) ? File.read(extra) : '') + "export EDITED=two\n"
      expected = File.read(extra) if mode == 'source'
      env.update('EXTRA' => extra, 'CHANGE' => mode)
      out, st = wayu(env, 'config', 'scan', '--fix', '--yes')
      kept = mode == 'remove' ? !File.exist?(extra) : File.read(extra) == expected
      check("Test: config scan refuses a concurrent #{mode} before writing",
            kept && st.exitstatus == 74 && out.include?('changed'), out)
    end
  end

  def test_eval_loader_limits
    home, env = make_home('eval_loader')
    FileUtils.rm_f("#{home}/.zshenv")
    File.symlink(@wayu_bin, "#{home}/fbin/wayu")
    rc = "#{home}/.zshrc"
    File.write(rc, <<~'RC')
      eval "$(wayu export --eval)"
      export EVAL_MOVED=yes
      eval "$(fakegen init zsh)"
      fpath=(~/.grok/completions/zsh $fpath)
      autoload -Uz compinit && compinit -D
    RC
    probe = 'echo "$EVAL_MOVED:$FAKEGEN_INIT:$fpath[1]"'
    before, = zsh_probe(env, probe)
    out, st = wayu(env, 'optimize', '--yes')
    after, = zsh_probe(env, probe)
    content = File.read(rc)
    check('Test: eval-only startup keeps generators, fpath and compinit in the shell',
          st.success? && before.start_with?('yes:1:') && before == after &&
            !content.include?('EVAL_MOVED') && content.include?('fakegen') &&
            content.include?('fpath=') && content.include?('compinit'), "#{out} #{before.inspect} #{after.inspect}")
  end

  def test_generator_precedence
    # The same nine installer lines in their original order. The exports
    # cannot cross the generators, even when they happen to set other names.
    old_home, old_env = make_home('generator_before_exports')
    old_rc = "#{old_home}/.zshrc"
    original = INSTALLER_START + INSTALLER_GENERATORS + INSTALLER_EXPORTS + INSTALLER_REST
    expected = INSTALLER_START.lines.first + INSTALLER_EXPORTS + INSTALLER_REST
    File.write(old_rc, original)
    before, = zsh_probe(old_env)
    out, st = wayu(old_env, 'optimize', '--yes')
    after, = zsh_probe(old_env)
    check('Test: original installer order keeps exports after the generators',
          st.success? && out.include?('Moved 6 lines') && File.read(old_rc) == expected &&
            before == after && after.include?('FAKEGEN_INIT=1'), out)
    home, env = make_home('generator_order')
    rc = "#{home}/.zshrc"
    File.write(rc, <<~'RC')
      eval "$(fakegen init zsh)"
      export FAKEGEN_INIT=manual
    RC
    before, = zsh_probe(env, 'echo "$FAKEGEN_INIT"')
    out, first = wayu(env, 'optimize', '--yes')
    _, second = wayu(env, 'optimize', '--yes')
    after, = zsh_probe(env, 'echo "$FAKEGEN_INIT"')
    check('Test: two optimize runs preserve the export following a generator',
          first.success? && second.success? && before.strip == 'manual' && after == before &&
            File.read(rc).include?('export FAKEGEN_INIT=manual'), "#{out} #{after.inspect}")
  end

  def test_optimize_concurrent_update
    py = `command -v python3 2>/dev/null`.strip
    return puts('skipped: optimizer lock test requires python3') if py.empty?
    home, env = make_home('plan_lock')
    rc = "#{home}/.zshrc"
    File.write(rc, "export ITER=last\n")
    data = "#{home}/.local/share/wayu"
    log = "#{home}/waiting"
    holder = IO.popen([py, '-I', '-c',
      'import fcntl, sys; f = open(sys.argv[1], "a+"); fcntl.lockf(f, fcntl.LOCK_EX); print("locked", flush=True); sys.stdin.readline()',
      "#{data}/.wayu.lock"], 'r+')
    raise 'could not take optimizer lock' unless holder.gets
    pid = Process.spawn(env, @wayu_bin, 'optimize', '--yes', in: File::NULL, out: log, err: [:child, :out])
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    until File.read(log).include?('Waiting for another wayu command')
      raise 'optimizer did not wait for the lock' if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.02
    end
    write_entries(data: data, env: { 'ITER' => 'first', 'COPY' => '$ITER' })
    prior = File.binread("#{data}/entries.json")
    holder.close
    _, status = Process.wait2(pid)
    pid = nil
    check('Test: an optimizer waiting for the lock cannot overwrite a competing assignment',
          status.exitstatus == 74 && File.read(rc) == "export ITER=last\n" &&
            prior == File.binread("#{data}/entries.json"), File.read(log))
  ensure
    holder.close if holder && !holder.closed?
    Process.waitpid(pid) if pid
  end

  def test_constant_reassignment
    {'reference' => ["export COPY=$ITER\nexport ITER=last", 'last:first'],
     'self' => ['export ITER=$ITER/last', 'first/last:unset']}.each do |name, (lines, expected)|
      home, env = make_home("repeat_#{name}")
      env.update('ITER' => nil, 'COPY' => nil)
      File.write("#{home}/.zshrc", "export ITER=first\n#{lines}\n")
      probe = 'echo "$ITER:${COPY-unset}"'
      before, = zsh_probe(env, probe)
      out, st = wayu(env, 'optimize', '--yes')
      after, = zsh_probe(env, probe)
      check("Test: repeated exports preserve #{name} evaluation order",
            st.success? && before.strip == expected && before == after, "#{out} #{before.inspect} #{after.inspect}")
    end
  end

  def test_config_scan_whole_block
    home, env = make_home('whole_scan')
    original = <<~'RC'
      if [[ -d "$HOME/.volta" ]]; then
        export PATH="$HOME/.volta/bin:$PATH"

        # Do not execute installer code when scanning.
        touch "$HOME/.scan_ran"
      fi
    RC
    rc = "#{home}/.zshrc"
    extra = "#{home}/.config/wayu/extra.zsh"
    File.write(rc, original)
    _, status = wayu(env, 'config', 'scan', '--fix', '--yes')
    saved = File.read(extra)
    check('Test: config scan copies the guard and body without executing them',
          status.success? && File.read(rc) == original && saved.include?(original) &&
            !File.exist?("#{home}/.scan_ran") && TestCommand.capture3(env, 'zsh', '-fn', extra)[2].success?)
    File.write(rc, "alias bad=oops; fi\n")
    _, status = wayu(env, 'config', 'scan', '--fix', '--yes')
    check('Test: config scan refuses a syntax error before publishing',
          status.exitstatus == 65 && File.read(extra) == saved)
  end

  # Audit fixes in `config scan`: ZDOTDIR is honoured, `# >>>` blocks are
  # detected, and --fix with nothing new takes no backup.
  def test_config_scan_zdotdir_and_markers
    home, env = make_home('scan')
    zdot = "#{home}/zdot"
    FileUtils.mkdir_p(zdot)
    File.write("#{zdot}/.zshrc", "# >>> conda initialize >>>\n__conda_setup=x\n# <<< conda initialize <<<\n")
    File.write("#{home}/.zshrc", "alias home_only=1\n")
    zenv = env.merge('ZDOTDIR' => zdot)
    out, = wayu(zenv, 'config', 'scan')
    check('Test 15: config scan reads $ZDOTDIR/.zshrc and finds the # >>> block',
          out.include?('# >>> conda initialize >>>') && !out.include?('home_only'), out)
    wayu(zenv, 'config', 'scan', '--fix', '--yes')
    n1 = Dir.glob("#{home}/.local/share/wayu/backup/extra.zsh.backup.*").size
    wayu(zenv, 'config', 'scan', '--fix', '--yes')
    n2 = Dir.glob("#{home}/.local/share/wayu/backup/extra.zsh.backup.*").size
    check('Test 16: config scan --fix with nothing new takes no backup', n1 == n2, "#{n1} -> #{n2}")
  end
end

if __FILE__ == $0
  OptimizeIntegrationTest.new.run
end
