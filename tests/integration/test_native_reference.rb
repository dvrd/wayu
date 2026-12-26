#!/usr/bin/env ruby
# Run with ruby tests/integration/test_native_reference.rb [--update | NAME ...].
# The reference is bash -e because Wayu aborts on an untested error. Set
# REFERENCE_BASH or WAYU_BIN to compare other builds. Add cases to corpus.txt,
# run --update, review the diff and replace each TODO with the cause.
# Loud differences have a diagnostic and nonzero status, silent ones lack
# either. Only documented system-dependent cases may be marked varies.
# Exclude syntax whose Bash reference changed across versions. For large
# scripts use file input on both sides to stay below Linux's argv limit.
require 'fileutils'
require 'json'
require 'timeout'
require 'tmpdir'

FIXTURES = File.join(__dir__, 'fixtures/native_reference')
LIST = File.join(FIXTURES, 'known_differences.txt')

def load_cases
  cases = {}
  File.read(File.join(FIXTURES, 'corpus.txt'), encoding: 'UTF-8').split(/^=== /).drop(1).each do |chunk|
    lines = chunk.lines(chomp: true)
    name = lines.shift
    abort "bad case name #{name.inspect}" unless name && name.match?(/\A[A-Za-z0-9-]+\z/)
    abort "duplicate case #{name}" if cases.key?(name)
    args = lines.first.to_s.start_with?('args: ') ? JSON.parse(lines.shift[6..-1]) : []
    lines.pop while lines.last == ''
    cases[name] = [lines.join("\n"), *args]
  end
  abort 'empty reference corpus' if cases.empty?
  cases
end

def load_list(cases)
  known = {}
  File.foreach(LIST, encoding: 'UTF-8', chomp: true) do |line|
    next if line.start_with?('#')
    name, kind, note, extra = line.split("\t")
    abort "#{name}: malformed entry" if extra || !note || !%w[loud silent varies].include?(kind)
    abort "#{name}: duplicate name" if known.key?(name)
    abort "#{name}: unknown name" unless cases.key?(name)
    known[name] = [kind, note]
  end
  known
end

# Files keep the parent independent of any background job's pipe lifetime.
def run_case(tmp, env, command)
  work = "#{tmp}/w"
  FileUtils.rm_rf(work)
  Dir.mkdir(work)
  pid = Process.spawn(env, *command, unsetenv_others: true, chdir: work, pgroup: true,
                      in: File::NULL, out: "#{tmp}/out", err: "#{tmp}/err")
  begin
    status = Timeout.timeout(10) { Process.wait2(pid).last }
    result = status.exitstatus || "signal #{status.termsig}"
  rescue Timeout::Error
    Process.kill('KILL', -pid) rescue nil
    Process.wait(pid) rescue nil
    result = 'timeout'
  end
  [result, File.binread("#{tmp}/out"), File.binread("#{tmp}/err")]
end

def detail(result)
  status, out, err = result
  "exit=#{status} stdout=#{out[0, 400].inspect} stderr=#{err[0, 400].inspect}"
end

def write_list(rows, counts)
  File.open(LIST, 'w:UTF-8') do |file|
    file.puts '# Accepted differences from bash -e. Baseline 2026-12-26 at 0209890.'
    file.puts '# Loud = failure with a message. Silent = success or no message. Varies = platform-specific.'
    file.puts "# #{counts['loud']} loud, #{counts['silent']} silent, #{counts['varies']} varies"
    rows.each { |row| file.puts row.join("\t") }
  end
end

bash = ENV['REFERENCE_BASH'] || %w[/bin/bash /usr/bin/bash].find { |path| File.executable?(path) }
binary = File.expand_path(ENV.fetch('WAYU_BIN', 'bin/wayu'))
version = IO.popen([bash, '--version'], &:read)[/\d+\.\d+\.\d+/]
locales = `locale -a`.downcase.delete('-').lines(chomp: true)
locale = %w[en_US.UTF-8 C.UTF-8].find { |l| locales.include?(l.downcase.delete('-')) } || 'C'
update = ARGV.delete('--update')
abort 'cannot update selected cases' if update && !ARGV.empty?
cases = load_cases
ARGV.each { |name| abort "#{name}: unknown name" unless cases.key?(name) }
known = ARGV.empty? && !(update && !File.exist?(LIST)) ? load_list(cases) : {}
rows = []
counts = Hash.new(0)
failed = false
Dir.mktmpdir('native-reference') do |tmp|
  home = "#{tmp}/home"
  config = "#{home}/.config/wayu"
  FileUtils.mkdir_p(config)
  File.write("#{config}/wayu.toml", "[secrets]\nbackend = \"file\"\n")
  env = { 'HOME' => home, 'USER' => 'u', 'LOGNAME' => 'u', 'LC_ALL' => locale,
          'TERM' => 'dumb', 'PATH' => '/usr/bin:/bin:/usr/sbin:/sbin', 'SHELL' => '/bin/sh',
          'WAYU_CONFIG_DIR' => config, 'WAYU_DATA_DIR' => "#{home}/.local/share/wayu" }
  %w[ASAN_OPTIONS LSAN_OPTIONS UBSAN_OPTIONS].each { |k| env[k] = ENV[k] if ENV.key?(k) }

  cases.each do |name, args|
    next unless ARGV.empty? || ARGV.include?(name)
    if args.first.bytesize >= 128 * 1024
      path = "#{tmp}/long.wy"
      File.binwrite(path, args.first)
      input = [path, *args.drop(1)]
    else
      input = ['-c', *args]
    end
    ref = run_case(tmp, env, [bash, '-e', *input])
    abort "#{name}: reference did not finish: #{detail(ref)}" unless ref[0].is_a?(Integer)
    got = run_case(tmp, env, [binary, *input])
    report = -> { "#{args[0][0, 400].inspect}\nbash #{detail(ref)}\nwayu #{detail(got)}" }
    # A sanitizer may exit 1 instead of raising a signal. Check before
    # accepting a loud difference, a platform exception, or an agreement.
    if got[2].match?(/(?:Address|Leak|Thread|Memory|UndefinedBehavior)Sanitizer|: runtime error:/n)
      warn "#{name}: sanitizer failure\n#{report.call}"
      failed = true
      next
    end
    unless ARGV.empty?
      puts "#{name}: #{report.call}"
      next
    end

    listed, note = known[name]
    problem = nil
    kind = nil
    if !got[0].is_a?(Integer)
      problem = 'crash'
    elsif listed == 'varies'
      kind = listed
    elsif got.first(2) == ref.first(2)
      problem = 'stale: now agrees' if listed && !update
    else
      kind = got[0] != 0 && !got[2].empty? ? 'loud' : 'silent'
      if update
        note ||= kind == 'loud' ? got[2].lines.first.strip.tr("\t", ' ') : 'TODO'
      elsif !listed
        problem = 'new difference'
      elsif listed != kind
        problem = "class changed: #{kind}, listed as #{listed}"
      end
    end
    if problem
      warn "#{name}: #{problem}\n#{report.call}"
      failed = true
    end
    next unless kind
    rows << [name, kind, note]
    counts[kind] += 1
  end
end
exit 1 if failed
write_list(rows, counts) if update
exit 0 unless ARGV.empty?
puts "PASS native reference: #{cases.size} cases, #{cases.size - rows.size} agree, " \
     "#{rows.size} known differences (#{counts['loud']} loud, #{counts['silent']} silent, " \
     "#{counts['varies']} varies), bash #{version}"
