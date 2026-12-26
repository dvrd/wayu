# Capture like Open3, bounding the child, writes to stdin and both output
# readers by one deadline. Report only the program, never its arguments.
require 'open3'

module TestCommand
  class DeadlineExceeded < RuntimeError; end

  def self.capture3(*args, **options)
    capture(:popen3, *args, **options)
  end

  def self.capture2e(*args, **options)
    capture(:popen2e, *args, **options)
  end

  def self.capture2(*args, **options)
    capture(:popen2, *args, **options)
  end

  def self.capture(method, *args, stdin_data: '', binmode: false, **options)
    seconds = Integer(ENV.fetch('WAYU_TEST_COMMAND_TIMEOUT', '120'), 10)
    raise ArgumentError, 'WAYU_TEST_COMMAND_TIMEOUT must be 1..86400 seconds' unless (1..86_400).cover?(seconds)

    # The prompt fixture calls setsid itself. It cannot already be the
    # process-group leader when it does so.
    io = Open3.public_send(method, *args, **{ pgroup: true }.merge(options))
    child = io.pop
    io.each(&:binmode) if binmode
    input = io.first
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    readers = io.drop(1).map { |stream| Thread.new { stream.read } }
    writer = Thread.new do
      begin
        input.write(stdin_data) if stdin_data
      rescue Errno::EPIPE
        # A command may exit before reading all its input.
      ensure
        input.close
      end
    end

    [child, writer, *readers].each do |thread|
      left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      next if thread.join([0, left].max)

      name = args[args.first.is_a?(Hash) ? 1 : 0].to_s.split.first
      raise DeadlineExceeded, "#{File.basename(name)} timed out after #{seconds}s at #{caller.find { |line| !line.start_with?(__FILE__) }}"
    end
    completed = true
    [*readers.map(&:value), child.value]
  ensure
    if child
      if !completed || child.alive?
        begin
          Process.kill('KILL', -child.pid)
        rescue Errno::ESRCH
          # A child that creates its own session might not have reached
          # setsid yet. A positive PID always targets only this child.
          begin
            Process.kill('KILL', child.pid) if child.alive?
          rescue Errno::ESRCH
            nil
          end
        end
      end
      [writer, *readers].compact.each { |t| t.kill if t.alive? }
      io.each { |stream| stream.close unless stream.closed? }
      child.join
    end
  end
end
