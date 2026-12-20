"""Compare an accelerator with the interpreter and JavaScriptCore on macro plugins.

Every engine must produce the same parsed reply before anything is timed. Each
measurement is a new process pinned to one CPU, and the engine order rotates
between rounds. The ratio reported is between medians of the per-process medians.
"""

import argparse
import csv
import io
import json
from pathlib import Path
import re
import statistics
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
VENDORED = ("Stringify", "Foundation", "Testing", "MMIO")


def vendored_guest(name, directory):
    source = (ROOT / "Benchmarks/Benchmarks/MacroPlugin/MacroPlugin.swift").read_text()
    handshake = re.search(r'let handshakeMessage = """\n(.*?)\n {4}"""', source, re.S)
    request = re.search(r'"' + name + r'Macros\.wasm": #?"""\n(.*?)\n {8}"""#?', source, re.S)
    paths = (directory / f"{name}.handshake.json", directory / f"{name}.request.json")
    paths[0].write_text(re.sub(r"^ {4}", "", handshake[1], flags=re.M))
    paths[1].write_text(re.sub(r"^ {8}", "", request[1], flags=re.M))
    return (name, ROOT / f"Vendor/swift-stringify-macro.wasm/Sources/{name}Macros.wasm", *paths)


def with_configuration(guest, configuration, directory):
    name, _, _, request = guest
    message = json.loads(request.read_text())
    for fields in message.values():
        fields["staticBuildConfiguration"] = configuration
    path = directory / f"{name}.configured.json"
    path.write_text(json.dumps(message, ensure_ascii=False))
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("wasmkit", type=Path)
    parser.add_argument("jsc", type=Path)
    parser.add_argument("accelerator", type=Path)
    parser.add_argument("--cpu", required=True, help="logical CPU to run on")
    parser.add_argument("--case", choices=VENDORED, action="append", default=[], help="vendored plugin")
    parser.add_argument(
        "--guest", nargs=4, action="append", default=[], metavar=("NAME", "WASM", "HANDSHAKE", "REQUEST"), help="any other plugin")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--warmup", type=int, default=1200)
    parser.add_argument("--samples", type=int, default=101)
    parser.add_argument("--skip-vm", action="store_true", help="time only the accelerator and JavaScriptCore")
    parser.add_argument(
        "--build-configuration", type=Path,
        help="JSON build configuration to add to every request, as current compilers do")
    parser.add_argument("--max-jsc-ratio", type=float, help="fail unless every plugin is strictly below this ratio")
    args = parser.parse_args()
    wasmkit, jsc, accelerator = args.wasmkit.resolve(), args.jsc.resolve(), args.accelerator.resolve()

    def command(engine, guest, warmup, samples, reply=None):
        _, wasm, handshake, request = guest
        if engine == "jsc":
            return [str(jsc), "Benchmarks/MacroJSC/run.js", "--", "--guest", str(wasm), str(handshake), str(request),
                    "hot", str(samples), str(warmup), *(["--reply"] if reply else [])]
        return [str(wasmkit), "aot-macro", str(wasm), str(accelerator), f"--{engine}",
                "--handshake", str(handshake), "--request", str(request),
                "--warmup", str(warmup), "--samples", str(samples), *(["--reply-output", str(reply)] if reply else [])]

    def run(arguments):
        return subprocess.run(
            ["taskset", "-c", args.cpu, *arguments], cwd=ROOT, text=True, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    writer = csv.writer(sys.stdout)
    writer.writerow(("case", "round", "engine", "median_ms", "min_ms"))
    failed = []
    with tempfile.TemporaryDirectory(prefix="wasmkit-accelerator-") as directory:
        directory = Path(directory)
        guests = [vendored_guest(name, directory) for name in args.case]
        guests += [(name, *(Path(path).resolve() for path in paths)) for name, *paths in args.guest]
        if not guests:
            parser.error("select a plugin with --case or --guest")
        if args.build_configuration:
            configuration = args.build_configuration.read_text().strip()
            guests = [(*guest[:3], with_configuration(guest, configuration, directory)) for guest in guests]
        for guest in guests:
            name = guest[0]
            replies = {"jsc": json.loads(run(command("jsc", guest, 0, 1, reply=True)).stdout)}
            for engine in ("vm", "accelerator"):
                path = directory / f"{name}.{engine}.json"
                run(command(engine, guest, 0, 1, reply=path))
                replies[engine] = json.loads(path.read_text())
            if not replies["vm"] == replies["jsc"] == replies["accelerator"]:
                raise SystemExit(f"{name}: the engines disagree about the reply")

            engines = ["accelerator", "jsc"] + ([] if args.skip_vm else ["vm"])
            medians = {engine: [] for engine in engines}
            for index in range(args.rounds):
                shift = index % len(engines)
                for engine in engines[shift:] + engines[:shift]:
                    # The interpreter has nothing to warm up beyond translation.
                    result = run(command(engine, guest, min(args.warmup, 50) if engine == "vm" else args.warmup, args.samples))
                    row = next(csv.DictReader(io.StringIO(result.stdout)))
                    medians[engine].append(float(row["median_ms"]))
                    writer.writerow((name, index + 1, engine, row["median_ms"], row["min_ms"]))
                    sys.stdout.flush()
            summary = {engine: statistics.median(values) for engine, values in medians.items()}
            ratio = summary["accelerator"] / summary["jsc"]
            times = ", ".join(f"{engine} {value:.3f} ms" for engine, value in summary.items())
            print(f"{name}: {ratio:.2f}x JSC ({times})", file=sys.stderr, flush=True)
            if args.max_jsc_ratio is not None and ratio >= args.max_jsc_ratio:
                failed.append(name)
    if failed:
        raise SystemExit(f"not below {args.max_jsc_ratio}x JSC: {', '.join(failed)}")


if __name__ == "__main__":
    main()
