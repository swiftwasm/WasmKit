#!/usr/bin/env python3
"""Time `swift build -c release` of a file with N @RegisterBlock uses.

swift-build.py [--uses 1,20,100,1000] [--rounds N] [--configs a,b]

$CLIENT_SWIFT is the swift that builds the client (default: swift in PATH)."""
import argparse, os, shutil, statistics as st, subprocess as sp, sys, time
from configs import CONFIGS, HERE, WORK, environment

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument('--uses', default='1,20,100,1000'); p.add_argument('--rounds', type=int, default=5); p.add_argument('--configs', default=','.join(CONFIGS))
a = p.parse_args(); configs = a.configs.split(','); swift = os.environ.get('CLIENT_SWIFT') or shutil.which('swift')


def flags(config):
    server, engine, plugin = CONFIGS[config]; plugin = plugin.format('MMIO')
    if not server: return f'-load-plugin-executable {plugin}#MMIOMacros'
    # The compiler starts the server by path, so a script passes the settings on.
    script = f'{WORK}/{config}.sh'
    with open(script, 'w') as f:
        f.write('#!/bin/sh\n' + ''.join(f"export {k}='{v}'\n" for k, v in environment(engine).items()) + f"exec '{server}'\n")
    os.chmod(script, 0o755)
    return f'-load-resolved-plugin {plugin}#{script}#MMIOMacros'


def build(config):
    env = dict(os.environ, MMIO_PLUGIN_FLAGS=flags(config)); t = time.perf_counter()
    r = sp.run([swift, 'build', '-c', 'release', '--build-system', 'native', '--scratch-path', f'{WORK}/client/{config}'],
               cwd=HERE + '/Client', env=env, capture_output=True, text=True)
    if r.returncode: sys.exit(config + '\n' + (r.stdout + r.stderr)[-3000:])
    return (time.perf_counter() - t) * 1e3


main = HERE + '/Client/Sources/MMIOMacrosExample/main.swift'
for n in map(int, a.uses.split(',')):
    with open(main, 'w') as f:
        f.write('import MMIO\n' + ''.join(f'@RegisterBlock struct Example{i} {{}}\n' for i in range(n)))
    for c in configs: build(c)
    times = {c: [] for c in configs}
    for r in range(a.rounds):
        for c in configs if r % 2 == 0 else configs[::-1]:
            os.utime(main); times[c].append(build(c))
    print(f'{n} uses, {a.rounds} rounds'); [print(f'  {c:24} {st.median(times[c]):8.0f} ms') for c in configs]
