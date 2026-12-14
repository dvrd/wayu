#!/usr/bin/env python3
"""Fail each allocation of a few commands in turn and check that wayu stops.

Needs a fault-injection build:
  odin build src -out:bin/wayu-fault -define:WAYU_ALLOC_FAULT=true -o:speed
  tests/fault/sweep.py bin/wayu-fault

With WAYU_ALLOC_FAIL_AT=N the Nth allocation fails (src/alloc_fault.odin).
Every N must end with exit 71 (EXIT_OSERR, "out of memory") or, when that
allocation didn't matter, exactly the normal result. A signal (crash), a
hang, or exit 0 with different output (corruption) fails the sweep. Each
writing command runs in a fresh copy of a prepared home.
"""
import os, shutil, signal, subprocess, sys, tempfile, time

SCENARIOS = {
    'native -c': (['-c', 'x=$(echo hi); for i in 1 2; do y="$x$i"; done; echo "$y"'], False),
    'alias add': (['alias', 'add', 'gs', 'git status -sb'], True),
    'alias list': (['alias', 'list'], False),
    'build': (['build'], True),
}


def env_for(home):
    return {'PATH': '/usr/bin:/bin', 'HOME': home, 'WAYU_CONFIG_DIR': home + '/c',
            'WAYU_DATA_DIR': home + '/d', 'SHELL': '/bin/zsh', 'NO_COLOR': '1', 'LANG': 'C'}


def copy_home(template, home):
    """Copy the prepared home. The zcompile that init and alias add start in
    the background can still be renaming its .tmp files in the template: skip
    those and retry a copy that raced a rename."""
    for attempt in range(5):
        try:
            shutil.copytree(template, home, ignore=shutil.ignore_patterns('*.tmp', '*.tmp.*'))
            return
        except shutil.Error:
            if attempt == 4:
                raise
            shutil.rmtree(home, ignore_errors=True)
            time.sleep(0.2)


def run(binary, args, home, n):
    env = env_for(home)
    env['WAYU_ALLOC_COUNT'] = '1'
    if n:
        env['WAYU_ALLOC_FAIL_AT'] = str(n)
    try:
        r = subprocess.run([binary] + args, env=env, stdin=subprocess.DEVNULL,
                           capture_output=True, timeout=20)
    except subprocess.TimeoutExpired:
        return None, b'', b''
    return r.returncode, r.stdout, r.stderr


def main():
    binary = os.path.abspath(sys.argv[1])
    root = tempfile.mkdtemp(prefix='wayu-fault-')
    template = os.path.join(root, 'template')
    os.makedirs(template)
    subprocess.run([binary, 'init'], env=env_for(template), stdin=subprocess.DEVNULL, capture_output=True)
    for name in ('ll', 'la', 'gco'):
        subprocess.run([binary, 'alias', 'add', name, 'echo ' + name], env=env_for(template), capture_output=True)

    failures = 0
    for name, (args, writes) in SCENARIOS.items():
        home = os.path.join(root, 'base-' + name.replace(' ', '_'))
        copy_home(template, home)
        code, base_out, base_err = run(binary, args, home, 0)
        counts = [l for l in base_err.decode().splitlines() if l.startswith('wayu-alloc-count ')]
        if code != 0 or not counts:
            print(f'{name}: the baseline run failed (exit {code}); is this a fault build?')
            return 1
        total = int(counts[-1].split()[1])
        bad = []
        for n in range(1, total + 1):
            if writes:
                home = os.path.join(root, '%s-%d' % (name.replace(' ', '_'), n))
                copy_home(template, home)
            rc, out, err = run(binary, args, home, n)
            if rc is None:
                bad.append((n, 'hung'))
            elif rc < 0:
                bad.append((n, 'killed by ' + signal.Signals(-rc).name))
            elif rc == 0 and out != base_out:
                bad.append((n, 'exit 0 with different output'))
            elif rc not in (0, 71):
                bad.append((n, 'exit %d: %s' % (rc, err.decode(errors='replace').strip()[-120:])))
        print(f'{name}: {total} allocations, {len(bad)} unsafe')
        for n, what in bad[:10]:
            print(f'  N={n}: {what}')
        failures += len(bad)
    shutil.rmtree(root, ignore_errors=True)
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
