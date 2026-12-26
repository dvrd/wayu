#!/usr/bin/env ruby
# Integration tests for write integrity of entries.json / plugins.json:
#   OKAMI-201  PATH entry order (PATH precedence) survives add/rm/clean
#   OKAMI-202  multi-line and special values survive edits
#   OKAMI-203  atomic writes keep file mode + symlinks, leave no temp files
#   OKAMI-204  concurrent adds (alias, const, path, plugin) all land
#   OKAMI-240  one reader: every command agrees on the same files
#   OKAMI-247  symlinked init.<ext> stays a symlink when wayu rewrites it

require_relative 'command'
require 'open3'
require 'fileutils'
require 'shellwords'
require_relative 'test_helper'

class WriteIntegrityIntegrationTest
  include WayuTestHelper

  CONCURRENCY = 24

  def initialize
    setup_test_env
    @toml_file = "#{@config_dir}/wayu.toml"
  end

  def run
    puts "🔒 Testing write integrity..."
    puts

    begin
      build_project
      initialize_wayu

      test_path_order_preserved_across_add_rm_clean
      test_path_clean_keeps_what_it_cannot_check
      test_rich_values_survive_edits
      test_malformed_store_aborts_without_writing
      test_mode_and_symlink_preserved
      test_concurrent_alias_adds
      test_concurrent_const_adds
      test_first_run_concurrent_adds
      test_relative_dir_overrides_refused
      test_concurrent_path_adds
      test_concurrent_plugin_adds
      test_reader_parity_across_commands
      test_quoted_keys_listed_and_removed
      test_validate_names_the_line
      test_validate_reports_wrong_types
      test_symlinked_init_stays_symlink
      test_fifo_config_is_refused_without_waiting
    ensure
      teardown_test_env
    end

    print_summary("WRITE INTEGRITY")
    exit(@failed > 0 ? 1 : 0)
  end

  private

  def check(name, ok, detail = nil)
    print "#{name}... "
    if ok
      puts "✓"
      @passed += 1
    else
      puts "✗"
      puts "  #{detail}" if detail
      @failed += 1
    end
  end

  def write_toml(content)
    File.write(@toml_file, content)
  end

  # Start `count` wayu processes from one shell with `&` (forking from Ruby
  # is slow enough to serialise them and hide the race), then wait for all.
  # Returns [[output, exit_code], ...].
  def run_parallel(count, env_extra = {})
    env = ENV.to_h.merge('HOME' => @tmp_home).merge(env_extra)
    out_dir = "#{@tmp_home}/parallel_out"
    FileUtils.rm_rf(out_dir)
    FileUtils.mkdir_p(out_dir)
    script = (1..count).map do |i|
      cmd = Shellwords.join([@wayu_bin, *yield(i)])
      "(#{cmd} > #{out_dir}/#{i}.log 2>&1; echo $? > #{out_dir}/#{i}.rc) &"
    end.join("\n") + "\nwait\n"
    system(env, 'sh', '-c', script)
    (1..count).map do |i|
      [File.read("#{out_dir}/#{i}.log"), File.read("#{out_dir}/#{i}.rc").to_i]
    end
  end

  # run_wayu with a time limit, for a command that may wait forever. Returns
  # [output, status, timed_out]; the process is killed by its pid on timeout.
  def run_wayu_limited(args, limit: 20)
    env = ENV.to_h.merge('HOME' => @tmp_home)
    log = "#{@tmp_home}/limited.log"
    pid = Process.spawn(env, @wayu_bin, *args, in: File::NULL, %i[out err] => [log, 'w'])
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + limit
    timed_out = false
    status = nil
    loop do
      _, status = Process.wait2(pid, Process::WNOHANG)
      break if status
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        timed_out = true
        Process.kill('KILL', pid)
        _, status = Process.wait2(pid)
        break
      end
      sleep 0.05
    end
    [File.read(log).force_encoding('UTF-8'), status, timed_out]
  end

  def store_keys(section)
    store_map(section).keys
  end

  def test_path_order_preserved_across_add_rm_clean
    zz = "#{@tmp_home}/zz_brew"
    aa = "#{@tmp_home}/aa_sys"
    mm = "#{@tmp_home}/mm_new"
    gone = "#{@tmp_home}/gone"
    [zz, aa, mm].each { |d| FileUtils.mkdir_p(d) }
    write_entries(paths: { 'zz_brew' => zz, 'gone' => gone, 'aa_sys' => aa })

    _, s1 = run_wayu("path add #{mm}")
    _, s2 = run_wayu("--yes path clean")
    keys = store_keys('paths')
    check("Test 1: PATH entries keep declaration order across add + clean",
          s1.success? && s2.success? && keys == %w[zz_brew aa_sys mm_new] && store_map('paths')['zz_brew'] == zz,
          "keys=#{keys.inspect}\n#{File.read(@entries_file)}")

    _, s3 = run_wayu("path rm aa_sys")
    keys = store_keys('paths')
    check("Test 2: path rm keeps remaining order", s3.success? && keys == %w[zz_brew mm_new],
          "keys=#{keys.inspect}")
  end

  def test_path_clean_keeps_what_it_cannot_check
    name = 'Test 2b: path clean keeps and names what it cannot check'
    if Process.uid == 0
      puts "#{name}... skipped: running as root"
      return
    end
    vault = "#{@tmp_home}/vault"
    locked = "#{vault}/inner/bin"
    here = "#{@tmp_home}/unchecked_here"
    FileUtils.mkdir_p([locked, here])
    File.chmod(0, vault)
    begin
      write_entries(paths: { 'locked' => locked, 'gone' => "#{@tmp_home}/never_there", 'here' => here })
      out1, s1 = run_wayu('--yes path clean')
      keys1 = store_keys('paths')
      out2, s2 = run_wayu('path clean --yes')
      keys2 = store_keys('paths')
    ensure
      File.chmod(0o700, vault)
    end
    named = ->(out) { out.lines.any? { |l| l.include?('Could not check locked') } }
    check(name,
          s1.success? && named.(out1) && keys1 == %w[locked here] &&
            s2.success? && named.(out2) && out2.include?('No missing directories found in PATH') &&
            keys2 == %w[locked here],
          "keys=#{keys1.inspect} #{keys2.inspect}\n#{out1}\n#{out2}")
  end

  RICH_ENV = { 'CERT' => "\n-----BEGIN-----\nabc=\n-----END-----", 'QUOTES' => %q(a "b" 'c' \\ $d), 'N' => '42' }.freeze

  def test_rich_values_survive_edits
    write_entries(aliases: { 'll' => 'ls -l' }, env: RICH_ENV)
    _, s1 = run_wayu("const add NEWV 1")
    _, s2 = run_wayu("const add N 43")
    _, s3 = run_wayu("alias add ll 'ls -la'")
    _, s4 = run_wayu("const rm NEWV")
    env = store_map('env')
    check("Test 3: multi-line and quoted values survive add/rm; order kept",
          [s1, s2, s3, s4].all?(&:success?) && env == RICH_ENV.merge('N' => '43') &&
            env.keys == RICH_ENV.keys && store_map('aliases') == { 'll' => 'ls -la' } &&
            (File.stat(@entries_file).mode & 0o777) == 0o600,
          File.read(@entries_file))

    _, s5 = run_wayu("const rm CERT")
    env = store_map('env')
    check("Test 4: removing a multi-line value removes only that entry",
          s5.success? && env.keys == %w[QUOTES N] && env['QUOTES'] == RICH_ENV['QUOTES'],
          File.read(@entries_file))
  end

  def test_malformed_store_aborts_without_writing
    broken = "{\"version\": 1, \"env\": [{\"name\": \"X\", \"value\": \"1\"}\n"
    File.write(@entries_file, broken)
    out, status = run_wayu("const add Y 1")
    check("Test 5: malformed entries.json aborts with EXIT_CONFIG naming the file, file untouched",
          status.exitstatus == 78 && File.read(@entries_file) == broken && out.include?(@entries_file),
          "exit=#{status.exitstatus} out=#{out.strip}")
    write_entries

    # OKAMI-321: the reader is strict. Each of these was read without error
    # (a NUL was even written raw into core.zsh).
    good = %({"version": 1, "env": [{"name": "X", "value": "1"}]})
    bad = {
      'trailing garbage' => "#{good} x",
      'two documents' => "#{good}#{good}",
      'trailing comma' => %({"version": 1, "env": [{"name": "X", "value": "1"},]}),
      'version as a string' => %({"version": "1"}),
      'unknown field' => %({"version": 1, "extra": []}),
      'alias without value' => %({"version": 1, "aliases": [{"name": "ll"}]}),
      'invalid alias name' => %({"version": 1, "aliases": [{"name": "a b", "value": "ls"}]}),
      'NUL in a value' => %({"version": 1, "env": [{"name": "X", "value": "a\\u0000b"}]})
    }
    core = "#{@data_dir}/core.zsh"
    failures = bad.map do |what, text|
      File.write(@entries_file, text)
      core_before = File.exist?(core) ? File.binread(core) : nil
      out, status = run_wayu('alias list')
      _, bstatus = run_wayu('build')
      core_after = File.exist?(core) ? File.binread(core) : nil
      ok = status.exitstatus == 78 && out.include?(@entries_file) && bstatus.exitstatus == 78 &&
           core_after == core_before && !(core_after || '').include?("\0")
      ok ? nil : "#{what}: list=#{status.exitstatus} build=#{bstatus.exitstatus} #{out.strip}"
    end
    check("Test 5b: entries.json strictness (garbage, 2 docs, trailing comma, version \"1\", unknown field, missing value, bad name, NUL): exit 78, core untouched",
          failures.compact.empty?, failures.compact.join("\n  "))
    write_entries
  end

  def test_mode_and_symlink_preserved
    write_entries
    real = "#{@tmp_home}/dotfiles/entries.json"
    FileUtils.mkdir_p(File.dirname(real))
    FileUtils.mv(@entries_file, real)
    File.symlink(real, @entries_file)
    File.chmod(0o600, real)

    _, status = run_wayu("const add MODE_TEST 1")
    # `*.<pid>.tmp.zwc` is the background zcompile's digest, renamed into
    # place when it finishes (not a write left behind by this command).
    leftovers = Dir.children(@data_dir).select { |f| f.include?('.tmp.') && !f.end_with?('.tmp.zwc') } +
                Dir.children(File.dirname(real)).select { |f| f.include?('.tmp.') }
    check("Test 6: symlinked entries.json stays a symlink, mode kept, no temp files",
          status.success? && File.symlink?(@entries_file) &&
            File.read(real).include?('"MODE_TEST"') &&
            (File.stat(real).mode & 0o777) == 0o600 && leftovers.empty?,
          "symlink=#{File.symlink?(@entries_file)} mode=#{format('%o', File.stat(real).mode & 0o777)} leftovers=#{leftovers}")

    File.delete(@entries_file)
    FileUtils.mv(real, @entries_file)
  end

  def test_concurrent_alias_adds
    write_entries
    results = run_parallel(CONCURRENCY) { |i| ['alias', 'add', "ca#{i}", "echo #{i}"] }
    landed = store_keys('aliases').grep(/\Aca\d+\z/).length
    check("Test 7: #{CONCURRENCY} concurrent alias adds all land",
          results.all? { |_, rc| rc.zero? } && landed == CONCURRENCY,
          "landed=#{landed}/#{CONCURRENCY}")
  end

  def test_concurrent_const_adds
    results = run_parallel(CONCURRENCY) { |i| ['const', 'add', "CC#{i}", i.to_s] }
    landed = store_keys('env').grep(/\ACC\d+\z/).length
    check("Test 8: #{CONCURRENCY} concurrent const adds all land",
          results.all? { |_, rc| rc.zero? } && landed == CONCURRENCY,
          "landed=#{landed}/#{CONCURRENCY}")
  end

  # Regression (OKAMI-327): before the data dir existed the lock fell back to
  # the config dir (or to no lock at all), so concurrent first writes lost
  # entries (20 parallel adds -> 19) and left a .wayu.lock in the config dir.
  def test_first_run_concurrent_adds
    data = "#{@tmp_home}/fresh-data"
    FileUtils.rm_rf(data)
    results = run_parallel(CONCURRENCY, 'WAYU_DATA_DIR' => data) { |i| ['const', 'add', "FR#{i}", i.to_s] }
    file = "#{data}/entries.json"
    landed = File.exist?(file) ? JSON.parse(File.read(file))['env'].map { |e| e['name'] }.grep(/\AFR\d+\z/).length : 0
    check("Test 8b: #{CONCURRENCY} concurrent const adds on a missing data dir all land, lock in the data dir",
          results.all? { |_, rc| rc.zero? } && landed == CONCURRENCY &&
            File.exist?("#{data}/.wayu.lock") && !File.exist?("#{@config_dir}/.wayu.lock"),
          "landed=#{landed}/#{CONCURRENCY} rcs=#{results.map { |_, rc| rc }.uniq} " \
          "config_lock=#{File.exist?("#{@config_dir}/.wayu.lock")}")
  end

  # Regression (OKAMI-328): a relative WAYU_DATA_DIR / WAYU_CONFIG_DIR was
  # used as-is (a store under the working directory). Now: exit 78.
  def test_relative_dir_overrides_refused
    cwd = "#{@tmp_home}/cwd"
    FileUtils.mkdir_p(cwd)
    env = ENV.to_h.merge('HOME' => @tmp_home)
    o1, s1 = TestCommand.capture2e(env.merge('WAYU_DATA_DIR' => 'rel'), @wayu_bin, 'const', 'add', 'REL', '1', chdir: cwd)
    o2, s2 = TestCommand.capture2e(env.merge('WAYU_CONFIG_DIR' => 'relcfg'), @wayu_bin, 'alias', 'list', chdir: cwd)
    check("Test 8c: relative WAYU_DATA_DIR / WAYU_CONFIG_DIR exit 78, nothing created in the cwd",
          s1.exitstatus == 78 && o1.include?('WAYU_DATA_DIR must be an absolute path') &&
            s2.exitstatus == 78 && o2.include?('WAYU_CONFIG_DIR') && Dir.children(cwd).empty?,
          "data=#{s1.exitstatus} #{o1.strip} config=#{s2.exitstatus} #{o2.strip} cwd=#{Dir.children(cwd)}")
  end

  def test_concurrent_path_adds
    dirs = (1..CONCURRENCY).map { |i| "#{@tmp_home}/cp/p#{i}" }
    dirs.each { |d| FileUtils.mkdir_p(d) }
    results = run_parallel(CONCURRENCY) { |i| ['path', 'add', "cp#{i}=#{dirs[i - 1]}"] }
    landed = store_keys('paths').grep(/\Acp\d+\z/).length
    check("Test 9: #{CONCURRENCY} concurrent path adds all land",
          results.all? { |_, rc| rc.zero? } && landed == CONCURRENCY,
          "landed=#{landed}/#{CONCURRENCY}")
  end

  # Local repos stand in for https://example.test/ via git's insteadOf.
  def test_concurrent_plugin_adds
    unless system('git --version > /dev/null 2>&1')
      check("Test 10: concurrent plugin adds (skipped: git missing)", true)
      return
    end
    n = 6
    repos = "#{@tmp_home}/repos"
    (1..n).each do |i|
      r = "#{repos}/cplug#{i}.git"
      FileUtils.mkdir_p(r)
      File.write("#{r}/cplug#{i}.plugin.zsh", "echo #{i}\n")
      system('git', '-C', r, 'init', '-q') &&
        system('git', '-C', r, 'add', '.') &&
        system('git', '-C', r, '-c', 'user.email=t@t', '-c', 'user.name=t', '-c', 'commit.gpgsign=false', 'commit', '-qm', 'init')
    end
    git_env = {
      'GIT_CONFIG_COUNT' => '1',
      'GIT_CONFIG_KEY_0' => "url.file://#{repos}/.insteadOf",
      'GIT_CONFIG_VALUE_0' => 'https://example.test/',
    }
    results = run_parallel(n, git_env) { |i| ['plugin', 'add', "https://example.test/cplug#{i}.git"] }
    json = File.exist?("#{@data_dir}/plugins.json") ? File.read("#{@data_dir}/plugins.json") : ''
    landed = (1..n).count { |i| json.include?("\"cplug#{i}\"") }
    check("Test 10: #{n} concurrent plugin adds all land in plugins.json",
          results.all? { |_, rc| rc.zero? } && landed == n,
          "landed=#{landed}/#{n}\n#{results.reject { |_, rc| rc.zero? }.map(&:first).join}")
  end
  # OKAMI-240 / CFG-14: valid TOML the old strict reader rejected (BOM,
  # multi-line array in [settings]) next to an entry store with a quoted
  # alias and a multi-line value. validate, lists and the generator agree,
  # and PATH entries keep DECLARATION order (reverse-alphabetical here).
  def test_reader_parity_across_commands
    dirs = %w[zz mm aa].map { |d| "#{@tmp_home}/parity/#{d}" }
    dirs.each { |d| FileUtils.mkdir_p(d) }
    write_toml("\xEF\xBB\xBF" + <<~TOML)
      [shell]
      type = "zsh"

      [settings]
      autosuggestions_accept_keys = [
        "^Y", # ctrl-y
        "^E",
      ]
    TOML
    write_entries(paths: { 'zz' => dirs[0], 'mm' => dirs[1], 'aa' => dirs[2] },
                  aliases: { 'll' => 'ls -la', 'glf' => "git log --format='%h'" },
                  env: { 'N' => '42', 'CERT' => "line1\nline2" })
    out_v, s_v = run_wayu('toml validate')
    out_a, s_a = run_wayu('alias list --json')
    out_c, s_c = run_wayu('const list --json --reveal')
    _, s_b = run_wayu('build')
    sync = Dir.glob("#{@data_dir}/path_sync.zsh").map { |f| File.read(f) }.join
    core = File.read("#{@data_dir}/core.zsh") rescue ''
    order = dirs.map { |d| sync.index(d) || -1 }
    check("Test 11: one reader - validate, lists and generator agree (BOM, multi-line array, entry order)",
          s_v.success? && s_a.success? && s_c.success? && s_b.success? &&
            out_a.include?('"ll"') && out_a.include?("git log --format='%h'") &&
            out_c.include?('"N"') && out_c.include?('42') && out_c.include?('line1\nline2') &&
            core.include?('ll=') && order.all? { |i| i >= 0 } && order == order.sort,
          "validate=#{out_v.strip} order=#{order}\n#{out_a}\n#{out_c}")
  end

  # CFG-14: `..` was emitted by the generator but `alias rm ..` said not
  # found; X-19: an escaped quote in a name is decoded everywhere.
  def test_quoted_keys_listed_and_removed
    write_toml("[shell]\ntype = \"zsh\"\n")
    write_entries(aliases: { '..' => 'cd ..', 'g.st' => 'echo quoted', 'll' => 'ls' })
    out_l, _ = run_wayu('alias list --json')
    _, s_r = run_wayu('alias rm ..')
    after = store_map('aliases')
    check("Test 12: special alias names are listed and removable",
          out_l.include?('".."') && out_l.include?('"g.st"') &&
            s_r.success? && !after.key?('..') && after['ll'] == 'ls',
          "list=#{out_l}\nafter=#{after}")
  end

  # X-19: `toml validate` used to exit 65 with no reason.
  def test_validate_names_the_line
    write_toml("[shell]\ntype = \"zsh\"\n\n[settings]\nfoo = bad value\n")
    write_entries(aliases: { 'll' => 'ls -la' })
    out_v, s_v = run_wayu('toml validate')
    out_l, s_l = run_wayu('alias list --json')
    check("Test 13: validate names the bad line; lists still read the entry store",
          s_v.exitstatus == 65 && out_v.include?('line 5') && s_l.success? && out_l.include?('ls -la'),
          "validate=#{out_v}\nlist=#{out_l}")
  end

  # A value of the wrong type is ignored by its reader; validate and doctor
  # are what say so.
  def test_validate_reports_wrong_types
    write_toml("version = 2\n\n[shell]\ntype = 5\n\n[settings]\nlazy_compinit = \"true\"\n" \
               "defer_plugins = \"yes\"\nauto_optimize = 1\n")
    out_all, s_all = run_wayu('toml validate')
    write_toml("[shell]\ntype = \"zsh\"\n\n[settings]\nlazy_compinit = \"true\"\n")
    out_one, s_one = run_wayu('toml validate')
    out_doc, s_doc = run_wayu('doctor --json')
    out_build, s_build = run_wayu('build')
    message = 'settings.lazy_compinit must be true or false'
    check("Test 15: validate and doctor report a value of the wrong type; build still runs",
          s_all.exitstatus == 65 && out_all.include?('line 1') && out_all.include?('version must be a string') &&
            s_one.exitstatus == 65 && out_one.include?('line 5') && out_one.include?(message) &&
            s_doc.exitstatus == 78 && out_doc.include?(message) && s_build.success?,
          "all=#{s_all.exitstatus} #{out_all}\none=#{s_one.exitstatus} #{out_one}\n" \
          "doctor=#{s_doc.exitstatus} #{out_doc}\nbuild=#{s_build.exitstatus} #{out_build}")
  end

  # OKAMI-247 follow-up: a stow-style symlinked init.zsh that wayu upgrades
  # (temp file + rename) must keep its link; the target is rewritten.
  def test_symlinked_init_stays_symlink
    write_toml("[shell]\ntype = \"zsh\"\n")
    init = "#{@data_dir}/init.zsh"
    real = "#{@tmp_home}/dotfiles/init.zsh"
    FileUtils.mkdir_p(File.dirname(real))
    old = File.read(File.join(__dir__, 'fixtures', 'init-prev.zsh'))
    File.write(real, old)
    FileUtils.rm_f(init)
    File.symlink(real, init)
    _, status = run_wayu("alias add symt 'echo hi'")
    body = File.read(real)
    check("Test 14: symlinked init.zsh stays a symlink; its target is upgraded",
          status.success? && File.symlink?(init) && body != old &&
            body.include?('source "$WAYU_DATA_DIR/core.zsh"'),
          "symlink=#{File.symlink?(init)} upgraded=#{body != old}")
  end

  # A config file that is a FIFO is refused like an unreadable one; wayu used
  # to wait forever for a writer.
  def test_fifo_config_is_refused_without_waiting
    hooks = "#{@config_dir}/hooks.conf"
    write_toml("[shell]\ntype = \"zsh\"\n")
    write_entries(aliases: { 'll' => 'ls -la' })
    is_root = Process.uid == 0
    puts 'mode-000 comparisons skipped: running as root' if is_root
    toml_commands = { 'build' => ['build'], 'doctor' => ['doctor', '--json'], 'command' => ['-c', 'echo hi'] }

    saved_toml = File.read(@toml_file)
    saved_hooks = File.exist?(hooks) ? File.read(hooks) : nil
    denied = {}
    fifo = {}
    begin
      unless is_root
        File.chmod(0, @toml_file)
        toml_commands.each { |k, args| denied[k] = run_wayu_limited(args) }
        File.chmod(0o600, @toml_file)
      end
      FileUtils.rm_f(@toml_file)
      File.mkfifo(@toml_file)
      toml_commands.each { |k, args| fifo[k] = run_wayu_limited(args) }
      FileUtils.rm_f(@toml_file)
      File.write(@toml_file, saved_toml)

      FileUtils.rm_f(hooks)
      File.mkfifo(hooks)
      fifo['hooks'] = run_wayu_limited(['alias', 'add', 'fifo1', 'one'])
    ensure
      FileUtils.rm_f(@toml_file)
      File.write(@toml_file, saved_toml)
      FileUtils.rm_f(hooks)
      File.write(hooks, saved_hooks) if saved_hooks
    end

    toml_commands.each_key do |k|
      out, status, timed_out = fifo[k]
      same = is_root || status.exitstatus == denied[k][1].exitstatus
      extra = case k
              when 'build' then out.include?('not a regular file')
              when 'command' then out.lines.map(&:chomp).include?('hi')
              else true
              end
      check("Test 15: FIFO wayu.toml, #{toml_commands[k].first} ends", !timed_out && same && extra,
            "timed_out=#{timed_out} exit=#{status.exitstatus.inspect} " \
            "mode000=#{denied[k] && denied[k][1].exitstatus.inspect}\n#{out}")
    end
    out, status, timed_out = fifo['hooks']
    check('Test 16: FIFO hooks.conf, alias add ends',
          !timed_out && status.exitstatus == 0 && store_map('aliases')['fifo1'] == 'one',
          "timed_out=#{timed_out} exit=#{status.exitstatus.inspect}\n#{out}")
  end
end

WriteIntegrityIntegrationTest.new.run if __FILE__ == $0
