"""Paired two-factor native region diagnostic for one exact Wasm guest."""

import argparse
import csv
import io
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--guest", type=Path, required=True)
    parser.add_argument("--handshake", type=Path, required=True)
    parser.add_argument("--request", type=Path, required=True)
    parser.add_argument("--runner", type=Path, required=True)
    parser.add_argument("--entry-runner", type=Path)
    parser.add_argument("--library", type=Path, required=True)
    parser.add_argument("--records", type=Path, required=True)
    parser.add_argument("--grouped-library", type=Path)
    parser.add_argument("--grouped-records", type=Path)
    parser.add_argument("--jsc", type=Path, required=True)
    parser.add_argument("--cpu", default="2")
    parser.add_argument("--warmup", type=int, default=100)
    parser.add_argument("--samples", type=int, default=61)
    parser.add_argument("--rounds", type=int, default=6)
    parser.add_argument("--count-samples", type=int, default=11)
    parser.add_argument("--count-warmup", type=int, default=10)
    parser.add_argument("--minimum-statements", type=int, default=64)
    parser.add_argument("--trace-replies", action="store_true",
                        help="verify that each native reply runs without spawning guest compilation")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.rounds < 1 or args.count_samples < 2 or args.samples < 1 or min(args.warmup, args.count_warmup) < 0:
        parser.error("invalid run, sample, or warmup counts")
    if bool(args.grouped_library) != bool(args.grouped_records):
        parser.error("supply both grouped library and records")
    args.output.mkdir(parents=True, exist_ok=True)
    variants = {"baseline": (args.runner, args.library, args.records)}
    if args.grouped_library:
        variants["fewer"] = (args.runner, args.grouped_library, args.grouped_records)
    if args.entry_runner:
        variants["cheaper"] = (args.entry_runner, args.library, args.records)
        if args.grouped_library:
            variants["both"] = (args.entry_runner, args.grouped_library, args.grouped_records)

    def invoke(mode, samples, warmup, reply=None, count=False):
        trace = None
        if mode == "jsc":
            cmd = [args.jsc.resolve(), "Benchmarks/MacroJSC/run.js", "--", "--guest",
                   args.guest.resolve(), args.handshake.resolve(), args.request.resolve(), "hot",
                   str(samples), str(warmup)]
            if reply:
                cmd += ["--reply"]
        else:
            mixed = mode != "vm"
            runner, library, records = variants[mode if mixed else "baseline"]
            cmd = [runner.resolve(), "aot-macro", args.guest.resolve(), library.resolve(),
                   "--handshake", args.handshake.resolve(), "--request", args.request.resolve(),
                   "--samples", str(samples), "--warmup", str(warmup)]
            if mixed:
                cmd += ["--typed-records", records.resolve(), "--typed-min-statements", str(args.minimum_statements)]
            else:
                cmd += ["--vm"]
            if reply:
                cmd += ["--reply-output", reply]
            if count:
                cmd += ["--typed-counts"]
            if reply and mixed and args.trace_replies:
                trace = args.output / f"{mode}.trace"
                cmd = ["strace", "-f", "-qq", "-E", "PATH=/nonexistent",
                       "-e", "trace=execve,execveat", "-o", trace, *cmd]
        completed = subprocess.run(["taskset", "-c", args.cpu, *cmd], env=os.environ.copy(),
                                   text=True, capture_output=True, timeout=240)
        if completed.returncode:
            raise RuntimeError(f"{mode} failed ({completed.returncode}): {completed.stderr}\n{completed.stdout}")
        if trace:
            launches = [line for line in trace.read_text().splitlines()
                        if "execve(" in line or "execveat(" in line]
            if len(launches) != 1 or str(runner.resolve()) not in launches[0]:
                raise RuntimeError(f"{mode} ran an unexpected executable: {launches}")
        if reply:
            return json.loads(completed.stdout if mode == "jsc" else reply.read_text())
        row, = csv.DictReader(io.StringIO(completed.stdout))
        assert row["mode"] == "hot" and int(row["samples"]) == samples, row
        if count:
            counters, = re.findall(r"typed entries (\d+), VM fallbacks (\d+)", completed.stderr)
            return tuple(map(int, counters))
        return float(row["median_ms"])

    modes = [*variants, "jsc", "vm"]
    with tempfile.TemporaryDirectory() as tmp:
        reply = Path(tmp) / "reply.json"
        reference = invoke("vm", 1, 0, reply)
        for mode in modes[:-1]:
            assert invoke(mode, 1, 0, reply) == reference, f"{mode} reply mismatch"
    crossings = {}
    for mode in variants:
        short = invoke(mode, 1, args.count_warmup, count=True)
        long = invoke(mode, args.count_samples, args.count_warmup, count=True)
        crossings[mode] = tuple((b - a) / (args.count_samples - 1) for a, b in zip(short, long))
    with (args.output / "crossings.csv").open("w") as out:
        writer = csv.writer(out)
        writer.writerow(["mode", "vm_to_native", "native_to_vm"])
        writer.writerows((mode, *counts) for mode, counts in crossings.items())

    values = {mode: [] for mode in modes}
    with (args.output / "samples.csv").open("w") as out:
        writer = csv.writer(out)
        writer.writerow(["round", "mode", "median_ms"])
        for index in range(args.rounds):
            rotation = index % len(modes)
            for mode in modes[rotation:] + modes[:rotation]:
                timing = invoke(mode, args.samples, args.warmup)
                values[mode].append(timing)
                writer.writerow([index + 1, mode, timing])
                out.flush()
                print(index + 1, mode, timing, flush=True)
    medians = {mode: statistics.median(timings) for mode, timings in values.items()}
    with (args.output / "summary.csv").open("w") as out:
        writer = csv.writer(out)
        writer.writerow(["mode", "median_ms", "over_jsc", "vm_to_native", "native_to_vm"])
        for mode, timing in medians.items():
            writer.writerow([mode, timing, timing / medians["jsc"], *crossings.get(mode, ("", ""))])
    print((args.output / "summary.csv").read_text())


if __name__ == "__main__":
    main()
