"""Measure whole-module AOT, VM, and prebuilt catalogs on matched macro inputs."""

import argparse
import csv
import hashlib
import io
import json
import math
from pathlib import Path
import statistics
import struct
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
REPLAY = ROOT / "Benchmarks/MacroJSC/run-aot.py"


def keyed_path(value):
    label, separator, path = value.partition("=")
    if not separator or not label or not path:
        raise argparse.ArgumentTypeError("expected NAME=PATH")
    return label, Path(path).resolve()


def measure(command, module_name, cpu):
    start = time.perf_counter()
    output = subprocess.check_output(["taskset", "-c", cpu, *command], cwd=ROOT, text=True)
    process_ms = 1000 * (time.perf_counter() - start)
    rows = list(csv.DictReader(io.StringIO(output)))
    if len(rows) != 1 or rows[0]["case"] != module_name or rows[0]["mode"] != "hot":
        raise ValueError(f"invalid replay result: {output!r}")
    return rows[0], process_ms


def catalog_digest(path):
    return tuple(hashlib.sha256(file.read_bytes()).digest() for file in (catalog_manifest(path), path / "catalog.so"))


def catalog_manifest(path):
    index = path / "catalog.wkcat"
    return index if index.is_file() else path / "catalog.json"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("wasmkit", type=Path)
    parser.add_argument("jsc", type=Path, nargs="?")
    parser.add_argument("--cpu", required=True, help="single allowed logical CPU")
    parser.add_argument("--aot", action="append", type=keyed_path, default=[], help="CASE=module.so")
    parser.add_argument("--catalog", action="append", type=keyed_path, required=True, help="LABEL=directory")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--warmup", type=int, default=1200)
    parser.add_argument("--samples", type=int, default=101)
    parser.add_argument("--held-out", action="store_true", help="Measure Stringify against the final catalog after it is frozen.")
    parser.add_argument("--lazy-catalog", action="store_true", help="bind continuation entries on first execution")
    parser.add_argument("--check-replies", action="store_true", help="compare full parsed replies before each held-out timing sweep")
    parser.add_argument(
        "--max-jsc-ratio", type=float,
        help="require native catalog entries and a median strictly below this multiple of JSC on each held-out guest",
    )
    guest = parser.add_mutually_exclusive_group()
    guest.add_argument("--case", choices=("Stringify", "Foundation"), action="append", help="vendored held-out guest")
    guest.add_argument("--guest", type=Path, help="external held-out Wasm plugin")
    parser.add_argument("--handshake", type=Path, help="capability JSON for --guest")
    parser.add_argument("--request", type=Path, help="macro request JSON for --guest")
    args = parser.parse_args()
    if args.rounds < 1 or args.samples < 1 or args.warmup < 0:
        parser.error("invalid replay counts")
    if args.held_out and len(args.catalog) != 1:
        parser.error("pass exactly one frozen catalog for the held-out replay")
    labels = [label for label, _ in args.catalog]
    if len(set(labels)) != len(labels) or {"vm", "jsc", "whole-aot"}.intersection(labels):
        parser.error("catalog labels must be distinct and cannot use the built-in engine labels")
    if args.max_jsc_ratio is not None and (
        not math.isfinite(args.max_jsc_ratio) or args.max_jsc_ratio <= 0
        or not (args.held_out and args.jsc and args.check_replies and args.warmup)
    ):
        parser.error("--max-jsc-ratio requires a positive finite ratio, JSC, --held-out, --check-replies, and warmup requests")
    if args.check_replies and not args.held_out:
        parser.error("--check-replies requires --held-out")
    if not args.held_out and (args.case or args.guest or not args.jsc):
        parser.error("select guest inputs in --held-out mode, or provide JSC for the training comparison")
    if args.guest and not (args.handshake and args.request):
        parser.error("--guest requires --handshake and --request")
    if not args.guest and (args.handshake or args.request):
        parser.error("--handshake and --request require --guest")
    cases = ("Testing", "MMIO")
    if args.held_out:
        cases = (args.guest.stem,) if args.guest else args.case or ("Stringify",)
        frozen_path = args.catalog[0][1]
        frozen_digest = catalog_digest(frozen_path)
    aot = dict(args.aot)
    if not args.held_out and not all(case in aot for case in cases):
        parser.error("supply both Testing and MMIO whole-module libraries")

    def jsc_replay(case, reply=False):
        command = [str(args.jsc.resolve()), "Benchmarks/MacroJSC/run.js", "--"]
        if args.guest:
            command += ["--guest", str(args.guest.resolve()), str(args.handshake.resolve()), str(args.request.resolve())]
        else:
            command.append(case)
        return command + (["hot", "1", "0", "--reply"] if reply else ["hot", str(args.samples), str(args.warmup)])

    def wasmkit(case, mode, library, reply=None):
        timing = ["--warmup", str(args.warmup), "--samples", str(args.samples)]
        if reply:
            timing = ["--warmup", "0", "--samples", "1", "--reply-output", str(reply)]
        if args.lazy_catalog and mode == "continuation":
            timing.append("--lazy-catalog")
        if args.guest:
            mode_flag = {"vm": ["--vm"], "continuation": ["--continuation"], "aot": []}[mode]
            return [
                str(args.wasmkit.resolve()), "aot-macro", str(args.guest.resolve()), str(library),
                "--handshake", str(args.handshake.resolve()), "--request", str(args.request.resolve()),
                *mode_flag, *timing,
            ]
        return [
            sys.executable, str(REPLAY), str(args.wasmkit.resolve()), str(library), case,
            "--mode", mode, *timing,
        ]

    def binary_sizes(library):
        sections = subprocess.check_output(["size", "-A", library], text=True)
        text_bytes = next(int(line.split()[1]) for line in sections.splitlines() if line.startswith(".text "))
        return library.stat().st_size, text_bytes

    def catalog_sizes(path):
        manifest = catalog_manifest(path)
        if manifest.suffix == ".wkcat":
            with manifest.open("rb") as file:
                magic, _, entry_count = struct.unpack("<4sII", file.read(12))
            if magic != b"WKCI":
                raise ValueError(f"invalid continuation index: {manifest}")
        else:
            entry_count = len(json.loads(manifest.read_text())["entries"])
        return entry_count, *binary_sizes(path / "catalog.so")

    out = csv.writer(sys.stdout)
    out.writerow((
        "case", "round", "engine", "median_ms", "min_ms", "samples", "native_functions",
        "catalog_fallbacks", "catalog_entries", "catalog_library_bytes", "native_text_bytes", "process_ms",
    ))
    misses = []
    for case in cases:
        module_name = args.guest.name if args.guest else f"{case}Macros.wasm"
        if args.check_replies:
            with tempfile.TemporaryDirectory(prefix="wasmkit-catalog-replies-") as directory:
                reference = Path(directory) / "vm.json"
                accelerated = Path(directory) / "catalog.json"
                measure(wasmkit(case, "vm", "/dev/null", reference), module_name, args.cpu)
                measure(wasmkit(case, "continuation", frozen_path, accelerated), module_name, args.cpu)
                if json.loads(reference.read_bytes()) != json.loads(accelerated.read_bytes()):
                    raise ValueError(f"catalog changed the expansion reply for {case}")
                if case in aot:
                    whole = Path(directory) / "whole.json"
                    measure(wasmkit(case, "aot", aot[case], whole), module_name, args.cpu)
                    if json.loads(reference.read_bytes()) != json.loads(whole.read_bytes()):
                        raise ValueError(f"whole-module AOT changed the expansion reply for {case}")
                if args.jsc:
                    jsc_reply = subprocess.check_output(["taskset", "-c", args.cpu, *jsc_replay(case, reply=True)], cwd=ROOT)
                    if json.loads(reference.read_bytes()) != json.loads(jsc_reply):
                        raise ValueError(f"JSC produced a different expansion reply for {case}")
        variants = [("vm", wasmkit(case, "vm", "/dev/null"), ("", "", ""))]
        if case in aot:
            variants.append(("whole-aot", wasmkit(case, "aot", aot[case]), ("", *binary_sizes(aot[case]))))
        if args.jsc:
            variants.append(("jsc", jsc_replay(case), ("", "", "")))
        variants.extend(
            (label, wasmkit(case, "continuation", path), catalog_sizes(path)) for label, path in args.catalog
        )
        medians = {label: [] for label, _, _ in variants}
        processes = {label: [] for label, _, _ in variants}
        for round_index in range(args.rounds):
            order = variants if round_index % 2 == 0 else reversed(variants)
            for label, command, sizes in order:
                row, process_ms = measure(command, module_name, args.cpu)
                if args.max_jsc_ratio is not None and label == labels[0] and int(row.get("native_functions") or 0) <= 0:
                    misses.append(f"{case} round {round_index + 1} installed no native catalog entries")
                medians[label].append(float(row["median_ms"]))
                processes[label].append(process_ms)
                out.writerow((
                    case, round_index + 1, label, row["median_ms"], row["min_ms"],
                    row["samples"], row.get("native_functions", ""), row.get("catalog_fallbacks", ""), *sizes, round(process_ms, 3),
                ))
                sys.stdout.flush()
        for label, _, sizes in variants:
            out.writerow((case, "median", label, statistics.median(medians[label]), "", "", "", "", *sizes, round(statistics.median(processes[label]), 3)))
        if args.max_jsc_ratio is not None:
            baseline = statistics.median(medians["jsc"])
            if not math.isfinite(baseline) or baseline <= 0:
                raise ValueError(f"invalid JSC median for {case}: {baseline}")
            ratio = statistics.median(medians[labels[0]]) / baseline
            if not ratio < args.max_jsc_ratio:
                misses.append(f"{case} reached {ratio:.2f}× JSC, target <{args.max_jsc_ratio:g}×")
        sys.stdout.flush()
    if args.held_out and catalog_digest(frozen_path) != frozen_digest:
        raise ValueError(f"catalog changed during the held-out comparison: {frozen_path}")
    if misses:
        for miss in misses:
            print(miss, file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
