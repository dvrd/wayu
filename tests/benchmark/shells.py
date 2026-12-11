#!/usr/bin/env python3
"""Compare wayu's native shell with other shells in a real PTY.

Every shell gets a fresh HOME with the same workload written in its own
syntax: 20 aliases, 10 PATH entries and 5 environment variables, and a
fixed prompt. No plugins and no completion setup are added, so each shell
runs as it ships: fish and wayu with their built-in suggestions and
highlighting, zsh and bash without. Pass --zsh-plugins DIR (a directory
holding zsh-autosuggestions and zsh-syntax-highlighting checkouts) to add a
zsh row with compinit and both plugins loaded.

Each sample starts the shell in the PTY and measures, in milliseconds:
  first_prompt  spawn until the prompt is drawn
  keystroke     one typed character until the shell echoes it
  command       Enter on the alias `a01` until its output and the next
                prompt (mean of 3)
  exit          `exit` until the process is gone
and records the process's peak RSS. A separate process times `-c true`
(script). Shells are interleaved and the first round is discarded as
warm-up. Times are wall-clock on whatever machine runs this: compare rows
from one report, not across machines.

Usage: tests/benchmark/shells.py --wayu bin/wayu [--iters 32] [--json out.json]
       [--shell NAME=PATH ...] [--only wayu,zsh,...] [--zsh-plugins DIR]
"""
import argparse
import json
import os
import platform
import pty
import random
import select
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time

PROMPT = b'bench> '
TIMEOUT = 15

ALIASES = [(f'a{i:02d}', f'echo {i:02d}') for i in range(1, 21)]
ENV = [(f'BENCH_E{i}', f'value{i}') for i in range(1, 6)]


def now():
    return time.perf_counter_ns()


def ms(start):
    return (now() - start) / 1e6


def rss_bytes(usage):
    return usage.ru_maxrss * (1 if sys.platform == 'darwin' else 1024)


# ── Per-shell setup: (argv, env additions, prompt marker) ─────────────────

def path_dirs(home):
    dirs = [os.path.join(home, f'p{i:02d}') for i in range(1, 11)]
    for d in dirs:
        os.makedirs(d, exist_ok=True)
    return dirs


def setup_wayu(binary, home, base_env):
    env = {**base_env, 'WAYU_CONFIG_DIR': os.path.join(home, 'config'),
           'WAYU_DATA_DIR': os.path.join(home, 'data'), 'SHELL': '/bin/zsh'}
    def run(*args):
        subprocess.run([binary, *args], env=env, check=True, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
    run('init')
    for d in reversed(path_dirs(home)):
        run('path', 'add', d)
    for name, value in ALIASES:
        run('alias', 'add', name, value)
    for name, value in ENV:
        run('const', 'add', name, value)
    return [binary], env, b'wayu> '


def setup_zsh(binary, home, base_env, plugins=None):
    zdot = os.path.join(home, 'zdot')
    os.makedirs(zdot)
    lines = [f"alias {n}='{v}'" for n, v in ALIASES]
    lines.append('path=(' + ' '.join(path_dirs(home)) + ' $path)')
    lines += [f'export {n}={v}' for n, v in ENV]
    if plugins:
        lines.append('autoload -Uz compinit && compinit -C')
        lines.append(f'source {plugins}/zsh-autosuggestions/zsh-autosuggestions.zsh')
        lines.append(f'source {plugins}/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh')
    lines.append("PS1='bench> '")
    with open(os.path.join(zdot, '.zshrc'), 'w') as f:
        f.write('\n'.join(lines) + '\n')
    return [binary, '-i'], {**base_env, 'ZDOTDIR': zdot}, PROMPT


def setup_bash(binary, home, base_env):
    rc = os.path.join(home, '.bashrc')
    lines = [f"alias {n}='{v}'" for n, v in ALIASES]
    lines.append('export PATH=' + ':'.join(path_dirs(home)) + ':$PATH')
    lines += [f'export {n}={v}' for n, v in ENV]
    lines.append("PS1='bench> '")
    with open(rc, 'w') as f:
        f.write('\n'.join(lines) + '\n')
    return [binary, '--noprofile', '--rcfile', rc, '-i'], {**base_env, 'BASH_SILENCE_DEPRECATION_WARNING': '1'}, PROMPT


def setup_fish(binary, home, base_env):
    conf = os.path.join(home, 'xdg', 'fish')
    os.makedirs(conf)
    lines = ['set -g fish_greeting', "function fish_prompt; printf 'bench> '; end"]
    lines += [f"alias {n} '{v}'" for n, v in ALIASES]
    lines.append('set -gx PATH ' + ' '.join(path_dirs(home)) + ' $PATH')
    lines += [f'set -gx {n} {v}' for n, v in ENV]
    with open(os.path.join(conf, 'config.fish'), 'w') as f:
        f.write('\n'.join(lines) + '\n')
    return [binary, '-i'], {**base_env, 'XDG_CONFIG_HOME': os.path.join(home, 'xdg'),
                            'XDG_DATA_HOME': os.path.join(home, 'share')}, PROMPT


def setup_nu(binary, home, base_env):
    conf = os.path.join(home, 'xdg', 'nushell')
    os.makedirs(conf)
    env_lines = ['$env.PATH = ($env.PATH | split row (char esep) | prepend [' +
                 ' '.join(f"'{d}'" for d in path_dirs(home)) + '])']
    env_lines += [f"$env.{n} = '{v}'" for n, v in ENV]
    env_lines += ["$env.PROMPT_COMMAND = {|| 'bench> ' }", "$env.PROMPT_COMMAND_RIGHT = {|| '' }",
                  "$env.PROMPT_INDICATOR = {|| '' }"]
    cfg = ['$env.config.show_banner = false'] + [f"alias {n} = print '{v.split()[1]}'" for n, v in ALIASES]
    with open(os.path.join(conf, 'env.nu'), 'w') as f:
        f.write('\n'.join(env_lines) + '\n')
    with open(os.path.join(conf, 'config.nu'), 'w') as f:
        f.write('\n'.join(cfg) + '\n')
    return [binary, '--env-config', os.path.join(conf, 'env.nu'), '--config', os.path.join(conf, 'config.nu')], \
        {**base_env, 'XDG_CONFIG_HOME': os.path.join(home, 'xdg'), 'XDG_DATA_HOME': os.path.join(home, 'share')}, PROMPT


SETUP = {'wayu': setup_wayu, 'zsh': setup_zsh, 'bash': setup_bash, 'fish': setup_fish, 'nu': setup_nu}
LABEL = {'wayu': 'wayu', 'zsh': 'zsh', 'zsh-plugins': 'zsh + compinit, autosuggestions, syntax-highlighting',
         'bash': 'bash', 'fish': 'fish', 'nu': 'nushell'}


# ── PTY driver ────────────────────────────────────────────────────────────

class Pty:
    """A child in a PTY that answers the terminal queries shells send at
    startup (cursor position, device attributes) the way a terminal would."""

    def __init__(self, argv, env, cwd):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            try:
                os.chdir(cwd)
                os.execve(argv[0], argv, env)
            finally:
                os._exit(127)
        self.buf = bytearray()

    def _answer(self, chunk):
        if b'\x1b[6n' in chunk:
            os.write(self.fd, b'\x1b[1;1R')
        if b'\x1b[c' in chunk or b'\x1b[0c' in chunk:
            os.write(self.fd, b'\x1b[?62;22c')

    def read_until(self, pred):
        deadline = time.monotonic() + TIMEOUT
        while not pred(self.buf):
            left = deadline - time.monotonic()
            if left <= 0 or not select.select([self.fd], [], [], left)[0]:
                raise RuntimeError(f'timeout; last output {bytes(self.buf[-200:])!r}')
            try:
                chunk = os.read(self.fd, 65536)
            except OSError:
                chunk = b''
            if not chunk:
                raise RuntimeError(f'PTY closed; last output {bytes(self.buf[-200:])!r}')
            self._answer(chunk)
            self.buf.extend(chunk)

    def drain(self, quiet_ms=40):
        while select.select([self.fd], [], [], quiet_ms / 1000)[0]:
            try:
                chunk = os.read(self.fd, 65536)
            except OSError:
                return
            if not chunk:
                return
            self._answer(chunk)
            self.buf.extend(chunk)

    def mark(self):
        n = len(self.buf)
        return n

    def write(self, data):
        os.write(self.fd, data)

    def kill(self):
        try:
            os.kill(self.pid, signal.SIGKILL)
            os.waitpid(self.pid, 0)
        except (ProcessLookupError, ChildProcessError):
            pass
        os.close(self.fd)


def after_output(buf, at, marker):
    # The alias a01 prints 01. Only bytes after the newline that submits the
    # line count, so a redraw of the typed line can't match.
    nl = buf.find(b'\n', at)
    if nl < 0:
        return False
    out = buf.find(b'01\r\n', nl)
    return out >= 0 and marker in buf[out:]


def interactive_sample(argv, env, cwd, marker):
    start = now()
    p = Pty(argv, env, cwd)
    try:
        p.read_until(lambda b: marker in b)
        first_prompt = ms(start)
        p.drain()
        at = p.mark()
        start = now()
        p.write(b'e')
        p.read_until(lambda b: b'e' in b[at:])
        keystroke = ms(start)
        p.write(b'\x15')  # Ctrl+U: clear the line
        p.drain()
        cmd = []
        for _ in range(3):
            at = p.mark()
            start = now()
            p.write(b'a01\r')
            p.read_until(lambda b, at=at: after_output(b, at, marker))
            cmd.append(ms(start))
            p.drain()
        start = now()
        p.write(b'exit\r')
        deadline = time.monotonic() + TIMEOUT
        while True:
            pid, status, usage = os.wait4(p.pid, os.WNOHANG)
            if pid:
                break
            if time.monotonic() > deadline:
                raise RuntimeError(f'did not exit; last output {bytes(p.buf[-200:])!r}')
            p.drain(1)
        exit_ms = ms(start)
        os.close(p.fd)
        p.pid = None
        return {'first_prompt': first_prompt, 'keystroke': keystroke,
                'command': statistics.mean(cmd), 'exit': exit_ms}, rss_bytes(usage)
    finally:
        if p.pid:
            p.kill()


def script_sample(binary, env, cwd):
    start = now()
    pid = os.posix_spawn(binary, [binary, '-c', 'true'], env,
                         file_actions=[(os.POSIX_SPAWN_OPEN, 1, os.devnull, os.O_WRONLY, 0)])
    _, status, _ = os.wait4(pid, 0)
    if status:
        raise RuntimeError(f'{binary} -c true exited {status}')
    return ms(start)


def version(name, binary):
    flag = ['-v'] if name == 'wayu' else ['--version']
    try:
        out = subprocess.run([binary, *flag], capture_output=True, text=True, timeout=10).stdout
    except Exception:
        return '?'
    return out.strip().splitlines()[0] if out.strip() else '?'


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--wayu', required=True)
    ap.add_argument('--shell', action='append', default=[], help='NAME=PATH, e.g. bash=/opt/homebrew/bin/bash')
    ap.add_argument('--only', default='wayu,zsh,zsh-plugins,bash,fish,nu')
    ap.add_argument('--zsh-plugins')
    ap.add_argument('--iters', type=int, default=32)
    ap.add_argument('--json')
    args = ap.parse_args()

    paths = {'wayu': os.path.abspath(args.wayu)}
    for name in ('zsh', 'bash', 'fish', 'nu'):
        found = shutil.which(name)
        if found:
            paths[name] = found
    for spec in args.shell:
        name, _, path = spec.partition('=')
        paths[name] = path
    wanted = args.only.split(',')
    if args.zsh_plugins and 'zsh' in paths:
        paths['zsh-plugins'] = paths['zsh']
    shells = [n for n in wanted if n in paths]

    root = tempfile.mkdtemp(prefix='wayu-shells-')
    base = {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'TERM': 'xterm-256color', 'LANG': 'en_US.UTF-8',
            'LC_ALL': 'en_US.UTF-8', 'COLUMNS': '100', 'LINES': '30'}
    configs = {}
    try:
        for name in shells:
            home = os.path.join(root, name)
            os.makedirs(home)
            env = {**base, 'HOME': home, 'USER': os.environ.get('USER', 'bench')}
            if name == 'zsh-plugins':
                argv, env, marker = setup_zsh(paths[name], home, env, plugins=os.path.abspath(args.zsh_plugins))
            else:
                argv, env, marker = SETUP[name](paths[name], home, env)
            configs[name] = (argv, env, home, marker)

        samples = {n: {k: [] for k in ('first_prompt', 'keystroke', 'command', 'exit', 'script')} for n in shells}
        rss = {n: [] for n in shells}
        for it in range(args.iters + 1):
            order = shells[:]
            random.shuffle(order)
            for name in order:
                argv, env, home, marker = configs[name]
                if it == 0:
                    print(f'warm-up: {name}', file=sys.stderr)
                vals, peak = interactive_sample(argv, env, home, marker)
                vals['script'] = script_sample(argv[0], env, home)
                if it == 0:
                    continue  # warm-up round
                for k, v in vals.items():
                    samples[name][k].append(round(v, 3))
                rss[name].append(peak)
            print(f'round {it}/{args.iters}', file=sys.stderr)

        report = {
            'schema_version': 1,
            'recorded_at_utc': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
            'platform': platform.platform(), 'machine': platform.machine(),
            'iterations': args.iters,
            'workload': '20 aliases, 10 PATH entries, 5 environment variables, fixed prompt; no plugins unless named',
            'shells': {},
        }
        for name in shells:
            report['shells'][name] = {
                'label': LABEL.get(name, name),
                'version': version('zsh' if name == 'zsh-plugins' else name, paths[name]),
                'median_ms': {k: round(statistics.median(v), 2) for k, v in samples[name].items()},
                'median_rss_mib': round(statistics.median(rss[name]) / (1024 * 1024), 1),
                'samples_ms': samples[name], 'rss_bytes': rss[name],
            }
        for name in shells:
            m = report['shells'][name]['median_ms']
            print(f"{LABEL.get(name, name):55} prompt {m['first_prompt']:7.1f}  key {m['keystroke']:6.2f}  "
                  f"cmd {m['command']:6.2f}  exit {m['exit']:6.1f}  -c {m['script']:6.1f}  "
                  f"rss {report['shells'][name]['median_rss_mib']:5.1f} MiB")
        if args.json:
            with open(args.json, 'w') as f:
                json.dump(report, f, indent=1)
    finally:
        shutil.rmtree(root, ignore_errors=True)


if __name__ == '__main__':
    main()
