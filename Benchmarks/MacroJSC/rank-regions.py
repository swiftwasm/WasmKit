"""Rank offline region templates using sampled lowered instruction prefixes.

Each input has motif,function_index,count rows from one workload. A motif is
a space-separated opcode sequence. Include every prefix of length two or
more for each sampled start. Optional replay CSV rows before samples are
ignored. The score models eliminated dispatches at sampled entries.
"""

import argparse
import collections
import csv
from pathlib import Path
import sys


def load(path):
    prefixes = collections.Counter()
    for row in csv.reader(path.open()):
        if len(row) == 3:
            motif, function_index, count = row
            if function_index.isdecimal() and count.isdecimal():
                prefixes[tuple(motif.split())] += int(count)
    exact = prefixes.copy()
    for motif, count in prefixes.items():
        if len(motif) > 2:
            exact[motif[:-1]] -= count
    if not exact or any(count < 0 for count in exact.values()):
        raise ValueError(f"{path}: expected consistent counts of all sampled prefixes")
    return +exact


def rank(profiles, limit):
    # Give each case equal weight regardless of sampling duration.
    weights = collections.Counter()
    for profile in profiles:
        for motif, count in profile.items():
            weights[motif] += count / profile.total() / len(profiles)

    children = collections.defaultdict(list)
    for motif, weight in weights.items():
        for length in range(2, len(motif) + 1):
            children[motif[:length]].append((motif, weight))

    covered = collections.Counter()
    for _ in range(min(limit, len(children))):
        def gain(prefix):
            saved = len(prefix) - 1
            return sum(weight * max(0, saved - covered[motif]) for motif, weight in children[prefix])

        prefix = max(sorted(children), key=gain)
        marginal = gain(prefix)
        if marginal <= 0:
            break
        yield prefix, marginal
        for motif, _ in children.pop(prefix):
            covered[motif] = max(covered[motif], len(prefix) - 1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", nargs="+", type=Path)
    parser.add_argument("--limit", type=int, default=16)
    args = parser.parse_args()
    if args.limit < 1:
        parser.error("--limit must be positive")
    output = csv.writer(sys.stdout)
    output.writerow(("rank", "motif", "marginal_dispatches_per_sample"))
    for index, (motif, gain) in enumerate(rank([load(path) for path in args.profile], args.limit), 1):
        output.writerow((index, " ".join(motif), f"{gain:.6f}"))


if __name__ == "__main__":
    main()
