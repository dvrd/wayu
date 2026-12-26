#!/usr/bin/env ruby
# Integration tests exercising the fish-specific code paths.
# Overrides SHELL=fish so wayu's DETECTED_SHELL resolves to .FISH.

require_relative 'command'
require 'open3'
require 'fileutils'
require_relative 'test_helper'

class FishIntegrationTest
  include WayuTestHelper

  def initialize
    setup_test_env
    @toml_file = "#{@config_dir}/wayu.toml"
    @init_core = "#{@data_dir}/core.fish"
  end

  def run
    puts "🐟 Testing fish shell integration..."
    puts

    begin
      build_project
      initialize_fish

      test_toml_shell_type_is_fish
      test_alias_writes_to_toml
      test_constant_writes_to_toml
      test_path_writes_to_toml
      test_init_core_fish_is_native_syntax
      test_watch_regenerate_emits_fish
      test_completion_add_uses_fish_naming
      test_template_applies_to_toml_with_fish_syntax
      test_mutations_auto_regenerate_init_core
      test_init_fish_prefers_init_core
      test_fish_escaping
      test_all_generated_fish_files_parse
      test_fish_parity_tools_functions_path_sync
      test_fish_native_prompt
      test_fish_prompt_localip_cache
      test_fish_turbo_export
    ensure
      teardown_test_env
    end

    print_summary("fish")
    exit(@failed > 0 ? 1 : 0)
  end

  private

  # Override initialize_wayu from helper so we can force SHELL=fish.
  def initialize_fish
    print "Initializing wayu config for fish..."
    output, status = run_fish('init --shell fish')
    if status.success?
      puts " ✓"
    else
      puts " ✗"
      puts "Init failed: #{output}"
      teardown_test_env
      exit 1
    end
    puts
  end

  # Like run_wayu but forces SHELL=/usr/bin/fish so DETECTED_SHELL is FISH.
  def run_fish(args)
    env = ENV.to_h.merge('HOME' => @tmp_home, 'SHELL' => '/usr/bin/fish')
    project_root = File.expand_path('../..', __dir__)
    stdout, stderr, status = TestCommand.capture3(env, "#{@wayu_bin} #{args}", chdir: project_root)
    [stdout.force_encoding('UTF-8') + stderr.force_encoding('UTF-8'), status]
  end

  def test_toml_shell_type_is_fish
    print "Test 1: wayu.toml records type=\"fish\"... "
    content = File.read(@toml_file)
    if content.include?(%q{type = "fish"})
      puts "✓"; @passed += 1
    else
      puts "✗"; puts "  TOML did not record Fish shell type"
      puts "  Content: #{content[0..200]}"; @failed += 1
    end
  end

  def test_alias_writes_to_toml
    print "Test 2: alias add writes to entries.json (fish)... "
    _, status = run_fish('alias add ll "ls -la"')
    if status.success? && store_map('aliases')['ll'] == 'ls -la'
      puts "✓"; @passed += 1
    else
      puts "✗"; puts "  Alias not written to entries.json under fish"; @failed += 1
    end
  end

  def test_constant_writes_to_toml
    print "Test 3: constants add writes to entries.json (fish)... "
    _, status = run_fish('constants add API_URL "https://example.com"')
    if status.success? && store_map('env')['API_URL'] == 'https://example.com'
      puts "✓"; @passed += 1
    else
      puts "✗"; puts "  Constant not written to entries.json under fish"; @failed += 1
    end
  end

  def test_path_writes_to_toml
    print "Test 4: path add writes to entries.json (fish)... "
    _, status = run_fish('path add /tmp')
    if status.success? && store_map('paths').value?('/tmp')
      puts "✓"; @passed += 1
    else
      puts "✗"; puts "  Path not written to entries.json under fish"; @failed += 1
    end
  end

  def test_init_core_fish_is_native_syntax
    print "Test 5: core.fish uses fish-native syntax... "
    # Rebuild after alias/path were added so core.fish reflects them.
    run_fish('build')
    unless File.exist?(@init_core)
      puts "✗"; puts "  core.fish not created"; @failed += 1
      return
    end
    body = File.read(@init_core)
    fish_ok = body.include?('#!/usr/bin/env fish') &&
              body.include?('set -gx PATH') &&
              body.include?("function ll --wraps 'ls -la' --description 'alias ll ls -la'")
    bash_leak = body.include?('export PATH=') || body.include?('typeset -U') ||
                body.include?('zsh-defer') || body.include?('autoload')
    if fish_ok && !bash_leak
      puts "✓"; @passed += 1
    else
      puts "✗"
      puts "  fish_ok=#{fish_ok} bash_leak=#{bash_leak}"
      @failed += 1
    end
  end

  def test_template_applies_to_toml_with_fish_syntax
    print "Test 8: template apply writes to entries.json + fish-native init... "
    # Use a dedicated tmp home so previous tests don't influence content.
    scratch = "#{@tmp_home}/scratch_tpl"
    FileUtils.mkdir_p("#{scratch}/.config")
    # A template never overrides a constant already set in the environment:
    # unset the ones it adds (nil unsets in an Open3 env hash).
    env = ENV.to_h.merge('HOME' => scratch, 'SHELL' => '/usr/bin/fish', 'EDITOR' => nil, 'GOPATH' => nil)
    TestCommand.capture3(env, "#{@wayu_bin} init --shell fish")
    # Templates add only directories that exist here, like `path add`
    # (OKAMI-332): ~/.cargo/bin does, ~/.npm-global/bin does not.
    FileUtils.mkdir_p("#{scratch}/.cargo/bin")
    tpl_out, = TestCommand.capture3(env, "#{@wayu_bin} template apply developer")
    TestCommand.capture3(env, "#{@wayu_bin} build")
    store = File.read("#{scratch}/.local/share/wayu/entries.json")
    init = File.read("#{scratch}/.local/share/wayu/core.fish")
    toml_ok = store.include?('{"name": "g", "value": "git"}') && store.include?('{"name": "EDITOR", "value": "code --wait"}') &&
              store.include?(%("dir": "#{scratch}/.cargo/bin")) && !store.include?('.npm-global') &&
              tpl_out.include?('not on this machine')
    fish_native = init.include?("function g --wraps 'git' --description 'alias g git'\n    eval 'git' (string escape -- $argv)") && init.include?('set -gx EDITOR') &&
                  init.include?('set -gx PATH')
    bash_leak  = init.include?('alias g="git"') || init.include?('export EDITOR=')
    if toml_ok && fish_native && !bash_leak
      puts "✓"; @passed += 1
    else
      puts "✗"
      puts "  toml_ok=#{toml_ok} fish_native=#{fish_native} bash_leak=#{bash_leak}"
      @failed += 1
    end
  ensure
    FileUtils.rm_rf(scratch) if scratch && Dir.exist?(scratch)
  end

  def test_completion_add_uses_fish_naming
    print "Test 7: completions add uses fish naming (foo.fish)... "
    src = "#{@config_dir}/src_completion.fish"
    File.write(src, "# dummy fish completion\ncomplete -c foo -s h\n")
    _, status = run_fish("completions add foo #{src}")
    target = "#{@data_dir}/completions/foo.fish"
    zsh_target = "#{@data_dir}/completions/_foo"
    if status.success? && File.exist?(target) && !File.exist?(zsh_target)
      puts "✓"; @passed += 1
    else
      puts "✗"
      puts "  exit=#{status.success?} target_exists=#{File.exist?(target)} zsh_leaked=#{File.exist?(zsh_target)}"
      @failed += 1
    end
  ensure
    File.delete(src) if src && File.exist?(src)
  end

  def test_mutations_auto_regenerate_init_core
    print "Test 9: alias/const/path add auto-regenerate core.fish... "
    scratch = "#{@tmp_home}/scratch_auto"
    FileUtils.mkdir_p("#{scratch}/.config")
    env = ENV.to_h.merge('HOME' => scratch, 'SHELL' => '/usr/bin/fish')
    TestCommand.capture3(env, "#{@wayu_bin} init --shell fish")
    core = "#{scratch}/.local/share/wayu/core.fish"
    # After fresh init, core.fish is generated but empty of user config.
    baseline_has_alias = File.exist?(core) && File.read(core).include?("alias gg")
    TestCommand.capture3(env, "#{@wayu_bin} alias add gg 'git status'")
    TestCommand.capture3(env, "#{@wayu_bin} constants add MY_VAR xyz")
    # No explicit 'build' run — core must reflect changes already.
    body = File.exist?(core) ? File.read(core) : ''
    ok = !baseline_has_alias &&
         body.include?("function gg --wraps 'git status'") &&
         body.include?('set -gx MY_VAR "xyz"')
    if ok
      puts "✓"; @passed += 1
    else
      puts "✗"
      puts "  baseline_has_alias=#{baseline_has_alias} body_has_alias=#{body.include?('alias gg')} body_has_const=#{body.include?('MY_VAR')}"
      @failed += 1
    end
  ensure
    FileUtils.rm_rf(scratch) if scratch && Dir.exist?(scratch)
  end

  def test_init_fish_prefers_init_core
    print "Test 10: init.fish fast-paths through core.fish... "
    body = File.read(@init_core.sub('core.fish', 'init.fish'))
    if body.include?('if test -f "$WAYU_DATA_DIR/core.fish"') &&
       body.include?('source "$WAYU_DATA_DIR/core.fish"')
      puts "✓"; @passed += 1
    else
      puts "✗"
      puts "  init.fish did not source core.fish on fast path"
      @failed += 1
    end
  end

  # `wayu watch regenerate` (hot reload) must rewrite core.fish — the file
  # init.fish actually sources — instead of an orphaned wayu_static.fish.
  def test_watch_regenerate_emits_fish
    print "Test 6: watch regenerate rewrites core.fish... "
    File.delete(@init_core) if File.exist?(@init_core)
    _, status = run_fish('watch regenerate')
    unless status.success? && File.exist?(@init_core)
      puts "✗"; puts "  regenerate failed or core.fish missing"; @failed += 1
      return
    end
    body = File.read(@init_core)
    fish_ok = body.include?('#!/usr/bin/env fish') &&
              body.include?('set -gx PATH') &&
              body.include?("function ll --wraps 'ls -la' --description 'alias ll ls -la'")
    bash_leak = body.include?('export PATH=') || body.include?('typeset -U')
    no_orphan = !File.exist?("#{@data_dir}/wayu_static.fish")
    if fish_ok && !bash_leak && no_orphan
      puts "✓"; @passed += 1
    else
      puts "✗"
      puts "  fish_ok=#{fish_ok} bash_leak=#{bash_leak} no_orphan=#{no_orphan}"
      @failed += 1
    end
  end

  # Fish escaping: single-quoted alias bodies escape \ and ', env values stay
  # double-quoted (so $VAR expands) with " and \ escaped. Validated with
  # `fish -n` when fish is installed.
  # Aliases are functions whose body is one escaped word run by `eval` (fish's
  # `alias` sources the body, so `end; ...` in it ran at startup); arguments
  # pass through literally, like a zsh/bash alias.
  def test_fish_escaping
    print "Test 11: core.fish escapes quotes/backslashes, alias bodies never run at startup... "
    marker = "#{@tmp_home}/ALIAS_PWNED"
    write_entries(paths: store_map('paths'),
                  aliases: store_map('aliases').merge('sq' => "echo 'it' a\\b",
                                                      'fa' => "echo; end; touch #{marker}; function _x; echo",
                                                      'pre' => 'echo pre'),
                  env: store_map('env').merge('FQ' => 'say "hi" $HOME'))
    run_fish('build')
    body = File.read(@init_core)
    alias_ok = body.include?(%q{    eval 'echo \'it\' a\\\\b' (string escape -- $argv)})
    env_ok = body.include?(%q{set -gx FQ "say \"hi\" $HOME"})
    syntax_ok = true
    run_ok = true
    out = ''
    if system('command -v fish >/dev/null 2>&1')
      _, _, st = TestCommand.capture3('fish', '-n', @init_core)
      syntax_ok = st.success?
      env = ENV.to_h.merge('HOME' => @tmp_home)
      out, = TestCommand.capture3(env, 'fish', '--no-config', '-c',
                            "source #{@data_dir}/init.fish; sq; pre 'a  b' '$(id)' '*'; alias | string match -e 'alias pre'")
      run_ok = out == "it a\b\npre a  b $(id) *\nalias pre 'echo pre'\n" && !File.exist?(marker)
    else
      skip_case("fish runtime checks require fish")
    end
    if alias_ok && env_ok && syntax_ok && run_ok
      puts "✓"; @passed += 1
    else
      puts "✗"
      puts "  alias_ok=#{alias_ok} env_ok=#{env_ok} syntax_ok=#{syntax_ok} run_ok=#{run_ok} out=#{out.inspect} pwned=#{File.exist?(marker)}"
      puts body.lines.grep(/sq|FQ/).join
      @failed += 1
    end
    write_entries(paths: store_map('paths'), aliases: store_map('aliases').reject { |k, _| k == 'fa' }, env: store_map('env'))
    run_fish('build')
  end
  # Every generated *.fish file must parse, and init.fish must source cleanly
  # in a real fish (values from earlier tests include quotes and $HOME).
  def test_all_generated_fish_files_parse
    print "Test 12: every generated .fish file passes fish -n and sources... "
    unless system('command -v fish >/dev/null 2>&1')
      skip_case("fish not installed")
      return
    end
    files = Dir.glob("#{@config_dir}/**/*.fish") + Dir.glob("#{@data_dir}/**/*.fish")
    bad = files.reject { |f| TestCommand.capture3('fish', '-n', f)[2].success? }
    env = ENV.to_h.merge('HOME' => @tmp_home)
    _, err, st = TestCommand.capture3(env, 'fish', '-c', "source #{@data_dir}/init.fish")
    if !files.empty? && bad.empty? && st.success? && err.strip.empty?
      puts "✓"; @passed += 1
    else
      puts "✗"
      puts "  files=#{files.size} bad=#{bad} source_ok=#{st.success?} stderr=#{err.strip[0, 300]}"
      @failed += 1
    end
  end

  # OKAMI-268: fish gets what zsh/bash get — [tools] (`<tool> init fish |
  # source`, cached), functions/, tools.fish before extra.fish, [paths] moved
  # to the front in order (fish_add_path -gpm), live PATH sync at the next
  # prompt, and no duplicate fish_complete_path entry on re-source.
  def test_fish_parity_tools_functions_path_sync
    print "Test 13: fish [tools], functions/, PATH order + live sync, re-source... "
    fish = ENV['PATH'].split(':').map { |d| "#{d}/fish" }.find { |f| File.executable?(f) }
    unless fish
      skip_case("fish not installed")
      return
    end
    home = Dir.mktmpdir('wayu_fish_parity')
    begin
      fb = "#{home}/fb"
      %w[fb p1 p2 p3].each { |d| FileUtils.mkdir_p("#{home}/#{d}") }
      File.write("#{fb}/faketool", "#!/bin/sh\nprintf '%s' \"set -g FAKE_ARGS '$*'\"\n")
      File.chmod(0o755, "#{fb}/faketool")
      env = { 'HOME' => home, 'SHELL' => '/usr/bin/fish', 'XDG_CACHE_HOME' => nil,
              'PATH' => "#{fb}:/usr/bin:/bin:/usr/sbin:/sbin" }
      TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'fish')
      cfg = "#{home}/.config/wayu"
      data = "#{home}/.local/share/wayu"
      File.open("#{cfg}/wayu.toml", 'a') do |f|
        f.puts "\n[tools]\nfaketool = { args = \"init zsh\" }"
      end
      File.write("#{data}/entries.json", JSON.generate(
        'version' => 1,
        'paths' => [{ 'key' => 'p1', 'dir' => "#{home}/p1" }, { 'key' => 'p2', 'dir' => '$HOME/p2' },
                    { 'key' => 'sys', 'dir' => '/bin' }]
      ))
      FileUtils.mkdir_p("#{data}/functions")
      File.write("#{data}/functions/myfn.fish", "function myfn; echo myfn; end\n")
      File.write("#{cfg}/tools.fish", "set -g ORDER tools\n")
      File.write("#{cfg}/extra.fish", "set -a ORDER extra\n")
      _, berr, bst = TestCommand.capture3(env, @wayu_bin, 'build')
      script = <<~FISH
        source #{data}/init.fish
        source #{data}/init.fish
        echo "path=$PATH[1..3]"
        echo "args=$FAKE_ARGS"
        functions -q myfn; and echo myfn-ok
        echo "order=$ORDER[-2..-1]"
        echo "compl="(count (string match -- '*/wayu/completions' $fish_complete_path))
        #{@wayu_bin} path add #{home}/p3 >/dev/null 2>&1
        emit fish_prompt
        echo "synced="(contains -i -- #{home}/p3 $PATH)
      FISH
      out, err, st = TestCommand.capture3(env, fish, '--no-config', '-c', script)
      cache = Dir.glob("#{home}/.cache/wayu/evalcache/fish__faketool*")
      ok = bst.success? && st.success? && err.strip.empty? &&
           out.include?("path=#{home}/p1:#{home}/p2:/bin\n") &&
           out.include?("args=init fish\n") && out.include?("myfn-ok\n") &&
           out.include?("order=tools extra\n") && out.include?("compl=1\n") &&
           out.include?("synced=4\n") && cache.size == 1
      if ok
        puts "✓"; @passed += 1
      else
        puts "✗"
        puts "  build=#{bst.success?} #{berr.strip[0, 200]} cache=#{cache}"
        puts "  out=#{out} err=#{err.strip[0, 300]}"
        @failed += 1
      end
    ensure
      FileUtils.rm_rf(home)
    end
  end

  def fish_bin
    ENV['PATH'].split(':').map { |d| "#{d}/fish" }.find { |f| File.executable?(f) }
  end

  # Throwaway fish setup (temp HOME) with `toml` appended to wayu.toml.
  def fish_home(name, toml)
    home = Dir.mktmpdir(name)
    env = { 'HOME' => home, 'SHELL' => '/usr/bin/fish', 'XDG_CACHE_HOME' => nil, 'XDG_DATA_HOME' => nil,
            'XDG_CONFIG_HOME' => nil, 'WAYU_CONFIG_DIR' => nil, 'WAYU_DATA_DIR' => nil,
            'PATH' => '/usr/bin:/bin:/usr/sbin:/sbin' }
    TestCommand.capture3(env, @wayu_bin, 'init', '--shell', 'fish')
    File.open("#{home}/.config/wayu/wayu.toml", 'a') { |f| f.puts toml }
    _o, berr, bst = TestCommand.capture3(env, @wayu_bin, 'build')
    [home, env, bst.success? ? '' : berr]
  end

  # OKAMI-368: `[prompt] enabled = true` gives fish a native prompt from the
  # same tables as zsh: module formats + styles, git branch (read without
  # git), character by exit status / vi mode, [prompt.contexts], config text
  # printed literally, and the async right prompt (pending count).
  def test_fish_native_prompt
    print "Test 14: fish native prompt (fish_prompt / fish_right_prompt)... "
    fish = fish_bin
    unless fish
      skip_case("fish not installed"); return
    end
    toml = <<~TOML

      [prompt]
      enabled = true
      vi_mode = true
      format = "{dir}{git_branch}{language_context} $(id) 100%\\n{character} "
      [prompt.character]
      vimcmd_symbol = "[N](green)"
      [prompt.contexts]
      kotlin = { format = "[kt$version](purple) ", detect = ["*.kt"] }
    TOML
    home, env, berr = fish_home('wayu_fish_prompt', toml)
    begin
      data = "#{home}/.local/share/wayu"
      repo = "#{home}/repo"
      FileUtils.mkdir_p("#{repo}/sub")
      TestCommand.capture3(env.merge('GIT_CONFIG_NOSYSTEM' => '1'), 'git', 'init', '-q', '-b', 'fbr%n', repo)
      File.write("#{repo}/sub/a.kt", "x\n")
      unsafe_name = "#{home}/a\e\u009bb"
      FileUtils.mkdir_p(unsafe_name)
      script = <<~FISH
        source #{data}/init.fish
        cd #{repo}/sub
        emit fish_prompt
        set fish_bind_mode insert
        echo "[1]"(fish_prompt | string collect)
        false
        set fish_bind_mode default
        echo "[2]"(fish_prompt | string collect)
        set -l n 0
        while test -z "$_wayu_async_data"; and test $n -lt 300; sleep 0.01; set n (math $n + 1); end
        echo "[r]"(fish_right_prompt)
        cd #{home}
        emit fish_prompt
        echo "[3]ctx=$_wayu_context data=[$_wayu_async_data]"
        cd '#{unsafe_name}'
        echo "[4]"(_wayu_prompt_dir)":"(_wayu_prompt_dir 1)":"(_wayu_prompt_dir 2)
      FISH
      # fish -i warns on stderr without TERM (CI has none).
      out, err, st = TestCommand.capture3(env.merge('PATH' => "#{File.dirname(fish)}:/usr/bin:/bin", 'TERM' => 'dumb'), fish, '-i', '--no-config', '-c', script)
      err = err.lines.reject { |l| l.match?(/\Awarning: (TERM|Using fallback|Could not set up terminal)/) }.join
      plain = out.gsub(/\e\[[0-9;]*m/, '')
      ok = berr.empty? && st.success? && err.strip.empty? &&
           plain.include?("[1]\n~/repo/sub on fbr%n kt  $(id) 100%\n➜ ") &&
           plain.include?("[2]\n~/repo/sub on fbr%n kt  $(id) 100%\nN ") &&
           out.include?("\e[36;1m~/repo/sub\e[0m") && out.include?("\e[38;5;202m\e[1m➜") &&
           plain.include?("[r]1\n") && plain.include?("[3]ctx=default data=[]") &&
           plain.include?("[4]~/a??b:a??b:#{home}/a??b")
      if ok
        puts "✓"; @passed += 1
      else
        puts "✗"
        puts "  build=#{berr[0, 200]} out=#{out.inspect} err=#{err.strip[0, 400]}"
        @failed += 1
      end
    ensure
      FileUtils.rm_rf(home)
    end
  end

  # {localip} is looked up on cd or every 20th prompt, not before every prompt.
  def test_fish_prompt_localip_cache
    print "Test: fish prompt caches {localip} (5 prompts, 1 lookup; cd refreshes)... "
    fish = fish_bin
    unless fish
      skip_case("fish not installed"); return
    end
    toml = "\n[prompt]\nenabled = true\nformat = \"{localip} {character} \"\n[prompt.interactive]\nasync_rprompt = false\n"
    home, env, berr = fish_home('wayu_fish_localip', toml)
    begin
      data = "#{home}/.local/share/wayu"
      FileUtils.mkdir_p(["#{home}/bin", "#{home}/sub"])
      File.write("#{home}/bin/ipconfig", "#!/bin/sh\necho x >> \"$HOME/ipcalls\"\necho 10.1.2.3\n")
      File.chmod(0o755, "#{home}/bin/ipconfig")
      script = <<~FISH
        source #{data}/init.fish
        for i in 1 2 3 4 5
            emit fish_prompt
        end
        echo "[p]"(fish_prompt | string collect)
        cd #{home}/sub
        emit fish_prompt
      FISH
      out, err, st = TestCommand.capture3(env.merge('PATH' => "#{home}/bin:#{File.dirname(fish)}:/usr/bin:/bin", 'TERM' => 'dumb'),
                                    fish, '-i', '--no-config', '-c', script)
      err = err.lines.reject { |l| l.match?(/\Awarning: (TERM|Using fallback|Could not set up terminal)/) }.join
      calls = File.exist?("#{home}/ipcalls") ? File.read("#{home}/ipcalls").lines.size : 0
      ok = berr.empty? && st.success? && err.strip.empty? && calls == 2 && out.include?('10.1.2.3')
      if ok
        puts "✓"; @passed += 1
      else
        puts "✗"
        puts "  calls=#{calls} out=#{out.inspect} err=#{err.strip[0, 400]}"
        @failed += 1
      end
    ensure
      FileUtils.rm_rf(home)
    end
  end

  # OKAMI-368: `wayu export` for fish: turbo.fish = core.fish + tools/extra
  # (sourcing it alone equals init.fish), --check compares content, --eval
  # prints fish code for `| source`; regeneration keeps turbo.fish current.
  def test_fish_turbo_export
    print "Test 15: fish export --turbo / --check / --eval... "
    fish = fish_bin
    unless fish
      skip_case("fish not installed"); return
    end
    home, env, berr = fish_home('wayu_fish_turbo', '')
    begin
      data = "#{home}/.local/share/wayu"
      cfg = "#{home}/.config/wayu"
      FileUtils.mkdir_p("#{home}/p1")
      File.write("#{cfg}/extra.fish", "set -g EXTRA_RAN yes\n")
      TestCommand.capture3(env, @wayu_bin, 'path', 'add', "#{home}/p1")
      TestCommand.capture3(env, @wayu_bin, 'const', 'add', 'TURBO_K', 'v1')
      TestCommand.capture3(env, @wayu_bin, 'alias', 'add', 'tl', 'echo turbo-alias')
      _o, _e, miss = TestCommand.capture3(env, @wayu_bin, "export", "--check")
      _o, gen_err, gen = TestCommand.capture3(env, @wayu_bin, 'export', '--turbo')
      _o, _e, cur = TestCommand.capture3(env, @wayu_bin, 'export', '--check')
      TestCommand.capture3(env, @wayu_bin, 'const', 'add', 'TURBO_K2', 'v2') # regenerates turbo.fish
      _o, _e, cur2 = TestCommand.capture3(env, @wayu_bin, 'export', '--check')
      File.write("#{cfg}/config.fish", "set -g CFG_RAN yes\n")
      _o, _e, stale = TestCommand.capture3(env, @wayu_bin, 'export', '--check')
      File.delete("#{cfg}/config.fish")
      evald, _e, evst = TestCommand.capture3(env, @wayu_bin, 'export', '--eval')
      script = <<~FISH
        source #{data}/turbo.fish
        echo "t=$TURBO_K2 extra=$EXTRA_RAN p=$PATH[1]"; tl
      FISH
      out, err, st = TestCommand.capture3(env, fish, '--no-config', '-c', script)
      ev_out, ev_err, _s = TestCommand.capture3(env, fish, '--no-config', '-c',
                                          "#{@wayu_bin} export --eval | source; echo \"e=$TURBO_K p=$PATH[1]\"; tl")
      ok = berr.empty? && miss.exitstatus == 78 && gen.success? && cur.exitstatus.zero? &&
           cur2.exitstatus.zero? && stale.exitstatus == 78 && evst.success? &&
           st.success? && err.strip.empty? &&
           out.include?("t=v2 extra=yes p=#{home}/p1\nturbo-alias") &&
           ev_err.strip.empty? && ev_out.include?("e=v1 p=#{home}/p1\nturbo-alias") &&
           !evald.include?('export ')
      if ok
        puts "✓"; @passed += 1
      else
        puts "✗"
        puts "  miss=#{miss.exitstatus} gen=#{gen.exitstatus} #{gen_err.strip[0, 200]} cur=#{cur.exitstatus} " \
             "cur2=#{cur2.exitstatus} stale=#{stale.exitstatus} out=#{out.inspect} err=#{err.strip[0, 300]} " \
             "ev=#{ev_out.inspect} #{ev_err.strip[0, 300]}"
        @failed += 1
      end
    ensure
      FileUtils.rm_rf(home)
    end
  end
end

FishIntegrationTest.new.run if __FILE__ == $0
