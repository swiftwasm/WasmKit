"""Keep the shortest function list covering the desired share of VM self CPU time."""

import argparse
from decimal import Decimal
import json
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", type=Path, help="JSON emitted by --vm-self-profile")
    budget = parser.add_mutually_exclusive_group()
    budget.add_argument("--percent", type=Decimal, default=Decimal(99))
    budget.add_argument("--count", type=int, help="keep exactly this many profiled functions")
    args = parser.parse_args()
    if not args.percent.is_finite() or not 0 < args.percent <= 100:
        parser.error("percent must be in (0, 100]")

    data = json.loads(args.profile.read_text())
    if not isinstance(data, dict) or any(
        not label.isascii() or not label.isdecimal() or type(time) is not int or time < 0
        for label, time in data.items()
    ):
        parser.error("expected a map from defined-function indices to CPU nanoseconds")
    times = {int(index): time for index, time in data.items()}
    total = sum(times.values())
    if not total:
        parser.error("profile has no attributed time")

    retained = []
    cumulative = 0
    ranked = sorted(times.items(), key=lambda pair: (-pair[1], pair[0]))
    if args.count is not None:
        if not 0 <= args.count <= len(ranked):
            parser.error("count exceeds the profiled function range")
        print(json.dumps(sorted(index for index, _ in ranked[:args.count])))
        return
    for index, time in ranked:
        retained.append(index)
        cumulative += time
        if cumulative * 100 >= total * args.percent:
            break
    print(json.dumps(sorted(retained)))


if __name__ == "__main__":
    main()
