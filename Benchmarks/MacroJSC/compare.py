"""Compare WasmKit and JSC on matched warm macro requests."""

import argparse
import csv
import math
import os
from pathlib import Path
import statistics
import subprocess
import sys


CASES = ("Stringify", "Foundation", "Testing", "MMIO")
FIELDS = ("case", "mode", "median_ms", "min_ms", "samples")
ROOT = Path(__file__).resolve().parents[2]


def measure(binary, case, *, jsc, cpus):
    env = os.environ.copy()
    if jsc:
        args = [binary, "Benchmarks/MacroJSC/run.js", "--", case, "hot", "101", "1200"]
    else:
        env["WASMKIT_MACRO_HOT"] = case
        args = [binary]
    if cpus:
        args = ["taskset", "-c", cpus, *args]
    output = subprocess.check_output(args, cwd=ROOT, env=env, text=True)
    rows = list(csv.DictReader(output.splitlines()))
    if (
        len(rows) != 1
        or tuple(rows[0]) != FIELDS
        or rows[0]["case"] != f"{case}Macros.wasm"
        or rows[0]["mode"] != "hot"
        or rows[0]["samples"] != "101"
    ):
        raise ValueError(f"Unexpected replay output from {binary}: {output!r}")
    median = float(rows[0]["median_ms"])
    if not math.isfinite(median) or median <= 0:
        raise ValueError(f"Invalid replay latency from {binary}: {median}")
    return median


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("wasmkit", type=Path, help="release MacroPlugin executable")
    parser.add_argument("jsc", type=Path, help="locally built JSC shell")
    parser.add_argument("--case", choices=CASES, action="append", dest="cases", help="repeat to select multiple cases")
    parser.add_argument("--rounds", default=5, type=int)
    parser.add_argument("--wasmkit-cpus", help="optional Linux taskset CPU list")
    parser.add_argument("--jsc-cpus", help="optional Linux taskset CPU list")
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("--rounds must be positive")

    binaries = (str(args.wasmkit.resolve()), str(args.jsc.resolve()))
    cpus = (args.wasmkit_cpus, args.jsc_cpus)
    out = csv.writer(sys.stdout)
    out.writerow(("case", "round", "wasmkit_ms", "jsc_ms", "wasmkit_over_jsc"))
    for case in args.cases or CASES:
        pairs = []
        for round_index in range(args.rounds):
            values = {}
            for tier in (0, 1) if round_index % 2 == 0 else (1, 0):
                values[tier] = measure(binaries[tier], case, jsc=bool(tier), cpus=cpus[tier])
            wasmkit_ms, jsc_ms = values[0], values[1]
            pairs.append((wasmkit_ms, jsc_ms))
            out.writerow((case, round_index + 1, wasmkit_ms, jsc_ms, f"{wasmkit_ms / jsc_ms:.3f}"))
            sys.stdout.flush()
        wasmkit_ms, jsc_ms = map(statistics.median, zip(*pairs))
        out.writerow((case, "median", wasmkit_ms, jsc_ms, f"{wasmkit_ms / jsc_ms:.3f}"))
        sys.stdout.flush()


if __name__ == "__main__":
    main()
