#!/usr/bin/env python3
"""Replay recorded compiler messages to plugin processes and time each process from start to exit.

replay.py SESSIONS PLUGIN [--configs a,b] [--rounds N] [--cpus LIST]

SESSIONS is a directory of recordings, NNN.bin or NNN.bin.zst: what the compiler wrote to one plugin process."""
import argparse, glob, hashlib, json, os, statistics as st, struct, subprocess as sp, time
from configs import CONFIGS, environment

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument('sessions'); p.add_argument('plugin', choices=['Testing', 'MMIO', 'Observation', 'Foundation'])
p.add_argument('--configs', default=','.join(CONFIGS)); p.add_argument('--rounds', type=int, default=3)
p.add_argument('--cpus', default='15', help='CPUs a process may use; JSC compiles in the background if it has several')
a = p.parse_args()


def frame(b): return struct.pack('<Q', len(b)) + b


def load(path):
    b = sp.run(['zstd', '-dcq', path], check=True, capture_output=True).stdout if path.endswith('.zst') else open(path, 'rb').read()
    i, out = 0, []
    while i + 8 <= len(b):
        n = struct.unpack('<Q', b[i:i + 8])[0]
        if n: out.append(b[i + 8:i + 8 + n])
        i += 8 + n
    return out


def run(config, messages):
    server, engine, plugin = CONFIGS[config]; plugin = plugin.format(a.plugin); start = [messages[0]]; env = dict(os.environ)
    if server:
        start.append(json.dumps({'loadPluginLibrary': {'libraryPath': plugin, 'moduleName': a.plugin + 'Macros'}}).encode())
        env.update(environment(engine))
    t = time.perf_counter(); digest = hashlib.sha256()
    process = sp.Popen(['taskset', '-c', a.cpus, server or plugin], stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.DEVNULL, env=env)
    for i, m in enumerate(start + messages[1:]):
        process.stdin.write(frame(m)); process.stdin.flush()
        header = process.stdout.read(8)
        assert len(header) == 8, f'{config} stopped at message {i}'
        reply = process.stdout.read(struct.unpack('<Q', header)[0])
        if i >= len(start): digest.update(frame(reply))
        elif i == 1: assert json.loads(reply)['loadPluginLibraryResult']['loaded'], reply[:500]
    process.stdin.close(); assert process.wait() == 0
    return (time.perf_counter() - t) * 1e3, digest.hexdigest()


files = [load(f) for f in sorted(glob.glob(a.sessions + '/*.bin') + glob.glob(a.sessions + '/*.bin.zst'))]
configs = a.configs.split(','); total = {c: [] for c in configs}; replies = {c: set() for c in configs}
for r in range(a.rounds):
    times = dict.fromkeys(configs, 0)
    for i, m in enumerate(files):
        for c in configs if r % 2 == 0 else configs[::-1]:
            ms, digest = run(c, m); times[c] += ms; replies[c].add((i, digest))
    for c in configs: total[c].append(times[c])
print(f'{a.plugin}Macros: {len(files)} processes, {sum(len(m) - 1 for m in files)} expansions, {a.rounds} rounds, CPUs {a.cpus}')
for c in configs:
    print(f'  {c:24} {st.median(total[c]):10.0f} ms   replies {"same" if replies[c] == replies[configs[0]] else "DIFFERENT"}')
