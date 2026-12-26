require_relative 'command'
require_relative 'test_helper'

class DataVersionsTest
  include WayuTestHelper

  def check(file, payload, args, code, expected = nil, refused = nil)
    bytes = JSON.generate(payload)
    File.write(file, bytes)
    out, err, status = TestCommand.capture3({'HOME' => @tmp_home}, @wayu_bin, *args.split)
    text = out + err
    JSON.parse(out) if args.include?('--json')
    if status.exitstatus == code && File.read(file) == bytes && (!expected || text.include?(expected)) && (!refused || !text.include?(refused))
      @passed += 1
    else
      warn "#{args} exited #{status.exitstatus}, expected #{code} and #{expected.inspect}, got #{text[0, 400]}"
      @failed += 1
    end
  end

  def run
    setup_test_env
    build_project
    initialize_wayu
    # Use real restore points and check refusal before any backup or publication.
    %w[first second].each do |name|
      _, status = run_wayu("alias add #{name} true")
      raise 'could not seed backups' unless status.success?
    end
    state = lambda do
      Dir["#{@data_dir}/backup/**/*", "#{@data_dir}/core.zsh", "#{@data_dir}/path_sync.zsh"].select { |f| File.file?(f) }.sort.map { |f| [f, File.binread(f)] }
    end
    before = state.call
    newer = 'was written by a newer wayu'
    ['alias list', 'alias add n1 one', 'doctor --json', 'backup restore entries --yes', 'backup restore alias --dry-run'].each do |args|
      check(@entries_file, {version: 2, profiles: []}, args, 78, newer, 'backup restore entries')
    end
    # The pretty-printed update crosses the read cap even though the input fits.
    check(@entries_file, {version: 1, aliases: [{name: 'a', value: 'x' * (16 * 1024 * 1024 - 110)}]},
          'alias add b true', 65, '16 MiB')
    raise 'refusal changed backups or shell' unless before == state.call
    check(@entries_file, {version: 0}, 'alias list', 78, 'must be the number 1')
    check(@entries_file, {version: 1, paths: [], aliases: [], env: []}, 'alias list', 0)
    plugins = "#{@data_dir}/plugins.json"
    ['plugin list', 'plugin restore'].each do |args|
      check(plugins, {version: '2.0', plugins: [], future_field: true}, args, 78, newer, 'before restoring')
    end
    check(plugins, {version: 'banana', plugins: []}, 'plugin list', 78, 'unsupported version "banana"', 'upgrade wayu')
    check(plugins, {plugins: []}, 'plugin list', 0)
    check(plugins, {version: '1.0', plugins: []}, 'plugin list', 0)
    print_summary('DATA VERSIONS')
    exit 1 unless @failed.zero?
  ensure
    teardown_test_env
  end
end

DataVersionsTest.new.run
