"""Attribute perf samples to JSC jitdump code loads on little-endian Linux."""

import argparse
from bisect import bisect_right
from collections import Counter
import csv
from pathlib import Path
import struct
import sys


def code_loads(path):
    data = path.read_bytes()
    magic, version, offset, _, _, pid, _, _ = struct.unpack_from("<IIIIIIQQ", data)
    if magic != 0x4A695444 or version != 1 or not 40 <= offset <= len(data):
        raise ValueError("Expected a little-endian version 1 jitdump")

    loads = []
    while offset + 16 <= len(data):
        kind, size, timestamp = struct.unpack_from("<IIQ", data, offset)
        end = offset + size
        if size < 16 or end > len(data):
            raise ValueError("Invalid jitdump record size")
        if kind == 0:
            _, _, _, address, code_size, _ = struct.unpack_from("<IIQQQQ", data, offset + 16)
            name_end = data.index(0, offset + 56, end)
            name = data[offset + 56 : name_end].decode("utf-8", errors="replace")
            loads.append((address, address + code_size, timestamp, name))
        offset = end

    loads.sort()
    return pid, loads


def attribute(loads, samples):
    starts = []
    high_water_marks = []
    high_water_mark = 0
    for start, end, _, _ in loads:
        starts.append(start)
        high_water_mark = max(high_water_mark, end)
        high_water_marks.append(high_water_mark)

    cycles = Counter()
    for timestamp, period, ip, symbol in samples:
        best_timestamp = -1
        index = bisect_right(starts, ip) - 1
        while index >= 0 and high_water_marks[index] > ip:
            _, end, loaded_at, name = loads[index]
            if ip < end and best_timestamp < loaded_at <= timestamp:
                symbol, best_timestamp = name, loaded_at
            index -= 1
        cycles[symbol] += period
    return cycles


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dump", type=Path)
    parser.add_argument("--last-half", action="store_true", help="Use the latter half by elapsed time")
    args = parser.parse_args()
    pid, loads = code_loads(args.dump)

    samples = []
    for line in sys.stdin:
        parts = line.strip().split(maxsplit=4)
        if not parts or parts[0] != str(pid):
            continue
        _, time, period, ip, symbol = parts
        seconds, nanos = time.rstrip(":").split(".")
        timestamp = int(seconds) * 1_000_000_000 + int(nanos.ljust(9, "0"))
        ip = int(ip, 16)
        if ip < 1 << 63:
            samples.append((timestamp, int(period), ip, symbol))

    if args.last_half and samples:
        midpoint = (samples[0][0] + samples[-1][0]) // 2
        samples = [sample for sample in samples if sample[0] >= midpoint]
    if not samples:
        parser.error("no matching user-space samples for the jitdump process")

    cycles = attribute(loads, samples)
    total = sum(cycles.values())
    output = csv.writer(sys.stdout)
    output.writerow(["percent", "cycles", "symbol"])
    for name, period in cycles.most_common():
        output.writerow([f"{100 * period / total:.3f}", period, name])


if __name__ == "__main__":
    main()
