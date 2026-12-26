require_relative 'command'

# A process with a full input pipe must still time out. A descendant may
# keep the output pipes open even after the program being tested exits.
ENV['WAYU_TEST_COMMAND_TIMEOUT'] = '1'
['sleep 30', 'sleep 30 & exit 0'].each do |script|
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  begin
    TestCommand.capture3('/bin/sh', '-c', script, stdin_data: 'x' * 2_000_000)
    raise 'command should have timed out'
  rescue TestCommand::DeadlineExceeded => e
    raise 'leaked command arguments in error' if e.message.include?('sleep 30')
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    raise "deadline took #{elapsed}s" unless elapsed < 5
  end
end
out, err, st = TestCommand.capture3('/bin/sh', '-c', 'cat; echo diagnostic >&2; exit 44', stdin_data: 'ok')
raise 'capture lost stdin, stderr or exit code' unless out == 'ok' && err == "diagnostic\n" && st.exitstatus == 44
puts 'PASS command deadlines and stream capture'
