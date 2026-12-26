require_relative 'test_helper'
require_relative 'command'
require 'pty'
require 'timeout'

# Management and native-only installs share a store, but creating a store
# must not install host startup files or launch an editor as a side effect.
class ManagerTest
  include WayuTestHelper

  def cli(*args, code: 0, env: {})
    out, err, st = TestCommand.capture3(@env.merge(env), @wayu_bin, *args, unsetenv_others: true)
    raise "#{args.inspect} exited #{st.exitstatus}: #{out}#{err}" unless st.exitstatus == code
    @passed += 1
    out
  end

  def run
    setup_test_env
    build_project
    @env = sanitizer_env.merge('HOME' => @tmp_home, 'PATH' => ENV.fetch('PATH'), 'SHELL' => @wayu_bin, 'NO_COLOR' => '1')
    operands
    native_store
    preview
    shell_selection
    editors
    reject_invalid_edit
    scripts
    bash_install
    print_summary('MANAGER')
  ensure
    teardown_test_env
  end

  def operands
    ['config edit extra', 'config edit --fix', 'completions zsh extra',
     'completions fpath list extra', 'template apply full extra', 'search a b',
     'path add /bin extra', 'path get any extra', 'alias rm one extra',
     'const get one extra', 'script new a b', 'function edit a b',
     'hooks edit extra', 'watch status extra', 'plugin priority p 2 extra'].each do |cmd|
      cli(*cmd.split, code: 64)
    end
    raise 'usage error wrote to the home' if File.exist?(@data_dir) || File.exist?(@config_dir)
  end

  def native_store
    cli('alias', 'add', 'native_example', 'echo native')
    cli('const', 'add', 'PROJECT', 'demo')
    FileUtils.mkdir_p("#{@tmp_home}/tools")
    cli('path', 'add', '--portable', "#{@tmp_home}/tools")
    raise 'native store created a host config' if File.exist?(@config_dir) || !Dir.glob("#{@data_dir}/core.*").empty?
    cli('alias', 'get', 'native_example')
    raise 'missing entry' unless cli('const', 'get', 'PROJECT').include?('demo')
    rows = JSON.parse(cli('path', 'list', '--full', '--json', env: {'PATH' => "#{@tmp_home}/tools:#{@env['PATH']}"})).fetch('paths')
    raise rows.inspect unless rows.any? { |r| r['path'] == '$HOME/tools' && r['source'] == 'wayu' } && rows.none? { |r| r['path'] == "#{@tmp_home}/tools" }
  end

  def preview
    FileUtils.mkdir_p(@config_dir)
    before = Dir.glob("#{@tmp_home}/**/*", File::FNM_DOTMATCH).sort
    ['alias list', 'const list', 'path list', 'alias add example echo --dry-run', 'config edit --dry-run',
     'config extend --dry-run', 'hooks edit --dry-run', 'completions generate --dry-run'].each do |cmd|
      cli(*cmd.split, env: {'EDITOR' => 'false'})
    end
    raise 'preview created a file' unless Dir.glob("#{@tmp_home}/**/*", File::FNM_DOTMATCH).sort == before
  end

  def shell_selection
    cli('init', '--shell', 'bash')
    cli('alias', 'add', 'example', 'true', env: {'SHELL' => '/tmp/selfish/bin/sh'})
    raise 'unknown shell generated .sh or .fish' if File.exist?("#{@data_dir}/core.sh") || File.exist?("#{@data_dir}/core.fish")
    raise 'no alias in selected core' unless File.read("#{@data_dir}/core.bash").include?('example')
    File.write("#{@config_dir}/alias-sources.conf", "dir #{@tmp_home}/topics\n")
    JSON.parse(cli('alias', 'list', '--json', '--full'))
  end

  def editors
    editor = "#{@scratch}/edit"
    File.write(editor, "#!/bin/sh\nprintf '# edit\\n' >> \"$1\"\n")
    File.chmod(0o700, editor)
    cli('function', 'new', 'record', env: {'EDITOR' => 'true'})
    cli('script', 'new', 'sample', '--lang', 'sh', env: {'EDITOR' => 'true'})
    File.write("#{@config_dir}/hooks.conf", "# hooks\n")
    {'config edit' => "#{@config_dir}/wayu.toml", 'config extend' => "#{@config_dir}/extra.bash",
     'function edit record' => "#{@data_dir}/functions/record.bash", 'hooks edit' => "#{@config_dir}/hooks.conf",
     'script edit sample' => "#{@data_dir}/scripts/sample.sh"}.each do |cmd, path|
      before = File.binread(path)
      cli(*cmd.split, env: {'EDITOR' => editor})
      raise "editor failed for #{path}" unless File.binread(path) == before + "# edit\n"
      raise "no backup for #{path}" unless Dir.glob("#{@data_dir}/backup/*").any? { |f| File.file?(f) && File.binread(f) == before }
    end
  end

  def reject_invalid_edit
    config = "#{@config_dir}/wayu.toml"
    original = File.binread(config)
    core = "#{@data_dir}/core.bash"
    before = File.binread(core)
    editor = "#{@scratch}/invalid"
    File.write(editor, "#!/bin/sh\nprintf '[settings]\\nhighlight = 42\\n' > \"$1\"\n")
    File.chmod(0o700, editor)
    cli('config', 'edit', code: 65, env: { 'EDITOR' => editor })
    raise 'invalid edit replaced the last working shell' unless File.binread(core) == before
  ensure
    File.binwrite(config, original) if original
  end

  def scripts
    # Simulate a concurrent edit to the original while a compiler is running.
    original = "#{@scratch}/moving.sh"
    compiler = "#{@data_dir}/scripts/compiler"
    File.write(compiler, <<~SH)
      #!/bin/sh
      "#{@wayu_bin}" alias add from_build true || exit 1
      echo '# saved again' >> "#{original}"
      cp "$1" "$2"
    SH
    File.chmod(0o700, compiler)
    File.write(original, "#!/bin/sh\n# wayu: build = ./compiler {src} {out}\necho ok\n")
    cli('script', 'import', original, '--allow-build', env: {'WAYU_LOCK_WAIT' => '1'})
    raise 'lost an edit made during import' unless File.read(original).include?('saved again')
    cli('alias', 'get', 'from_build')
    cli('script', 'edit', 'sample', code: 66, env: {'EDITOR' => 'rm'})
  end

  def bash_install
    File.write("#{@tmp_home}/.bashrc", "# interactive\n")
    File.write("#{@tmp_home}/.bash_login", ". \"$HOME/.bashrc\"\n")
    File.write("#{@tmp_home}/.profile", "# lower priority\n")
    PTY.spawn(@env, @wayu_bin, '--shell', 'bash', 'init') do |r, w, pid|
      Timeout.timeout(20) do
        begin
          while (line = r.gets)
            w.puts 'yes' if line.include?('[Y/n]')
          end
        rescue Errno::EIO
        end
        _, status = Process.wait2(pid)
        raise 'interactive init failed' unless status.success?
      end
    end
    raise 'changed lower priority profile' unless File.read("#{@tmp_home}/.profile") == "# lower priority\n"
    raise 'shadowed a login file' if File.exist?("#{@tmp_home}/.bash_profile")
    ['.bashrc', '.bash_login'].each do |name|
      raise "missing loader #{name}" unless File.read("#{@tmp_home}/#{name}").include?('init.bash')
    end
    output = cli('init', '--shell', 'bash')
    raise "repeat init offered duplicate lines: #{output}" unless output.scan('already loaded').size == 2
    File.write("#{@config_dir}/extra.bash", "echo loaded\n")
    ['.bash_login', '.bashrc'].each do |rc|
      out, err, status = TestCommand.capture3(@env, '/bin/bash', '--noprofile', '--norc', '-c', '. "$HOME/$1"', 'sh', rc, unsetenv_others: true)
      raise "startup #{rc}: #{out} #{err}" unless status.success? && out.lines.count("loaded\n") == 1
    end
  end
end

ManagerTest.new.run
