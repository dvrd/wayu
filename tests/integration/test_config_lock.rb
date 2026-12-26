require_relative 'command'
require_relative 'test_helper'

class ConfigLockTest
  include WayuTestHelper

  def run
    setup_test_env
    build_project
    # A background Zsh bytecode publisher can legitimately take the lock
    # between commands. Use Bash so only the explicit holder competes here.
    initialize_wayu(shell: 'bash')
    @python = `command -v python3 2>/dev/null`.strip
    return puts('skipped: python3 not installed') if @python.empty?

    during(0.3, 'alias add a1 one') { |out, code| code == 0 && !out.include?('Waiting for another') }
    during(2.5, 'alias add a2 two') do |out, code, elapsed, pid|
      code == 0 && elapsed >= 2 && out.scan("Waiting for another wayu command to finish (pid #{pid} holds").size == 1 && store_map('aliases')['a2'] == 'two'
    end
    during(5, 'alias add a3 three', '1') do |out, code, elapsed, pid|
      code == 74 && elapsed < 4 && out.include?("(pid #{pid}) still holds") && !store_map('aliases').key?('a3')
    end
    during(2.5, 'alias add a4 four', '0') { |_, code, elapsed| code == 0 && elapsed >= 2 }
    during(2.5, 'alias add a5 five', 'soon') { |out, code| code == 0 && out.scan('WAYU_LOCK_WAIT must be').size == 1 }
    during(0, 'alias add a6 six', 'soon') { |out, code| code == 0 && !out.include?('WAYU_LOCK_WAIT') }
    during(2.5, '--dry-run alias add a7 seven') { |_, code, elapsed| code == 0 && elapsed < 1.5 }
    during(2.5, 'alias list --json') { |_, code, elapsed, _, stdout| code == 0 && elapsed < 1.5 && JSON.parse(stdout) }
    print_summary('CONFIG LOCK')
    exit 1 unless @failed.zero?
  ensure
    teardown_test_env
  end

  def during(seconds, args, limit = nil)
    if seconds > 0
      holder = IO.popen([@python, '-I', '-c',
        'import fcntl, sys, time; f = open(sys.argv[1], "a+"); fcntl.lockf(f, fcntl.LOCK_EX); print("locked", flush=True); time.sleep(float(sys.argv[2]))',
        "#{@data_dir}/.wayu.lock", seconds.to_s])
      raise 'failed to lock' unless holder.gets
    end
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    env = { 'HOME' => @tmp_home, 'SHELL' => '/bin/bash', 'WAYU_LOCK_WAIT' => limit }
    stdout, err, status = TestCommand.capture3(env, @wayu_bin, *args.split)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
    if yield(stdout + err, status.exitstatus, elapsed, holder&.pid, stdout)
      @passed += 1
    else
      warn "#{args} failed after #{elapsed}s: #{stdout}#{err}"
      @failed += 1
    end
  ensure
    if holder
      Process.kill('TERM', holder.pid) rescue Errno::ESRCH
      holder.close
    end
  end
end

ConfigLockTest.new.run
