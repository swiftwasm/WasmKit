"""Replay a Swift macro through WasmKit with the requested execution mode."""

import argparse
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("wasmkit", type=Path, help="wasmkit executable with AOT support")
    parser.add_argument("library", type=Path, help="trusted module.so, catalog directory, or placeholder for VM mode")
    parser.add_argument("case", choices=("Stringify", "Foundation", "Testing", "MMIO"))
    parser.add_argument("--mode", choices=("aot", "continuation", "vm"), default="aot")
    parser.add_argument("--lazy-catalog", action="store_true", help="bind continuation entries on first execution")
    parser.add_argument("--continuation-counts", type=Path, help="write counts from an instrumented catalog")
    parser.add_argument("--vm-self-profile", type=Path, help="write a separate VM self-time profile")
    parser.add_argument("--reply-output", type=Path, help="write the final expansion reply")
    parser.add_argument("--warmup", type=int, default=1200)
    parser.add_argument("--samples", type=int, default=101)
    args = parser.parse_args()
    if args.lazy_catalog and args.mode != "continuation":
        parser.error("--lazy-catalog requires --mode continuation")
    source = (ROOT / "Benchmarks/Benchmarks/MacroPlugin/MacroPlugin.swift").read_text()
    handshake = re.search(r'let handshakeMessage = """\n(.*?)\n {4}"""', source, re.S)
    name = f"{args.case}Macros.wasm"
    request = re.search(r'"' + re.escape(name) + r'": #?"""\n(.*?)\n {8}"""#?', source, re.S)
    if handshake is None or request is None:
        raise ValueError(f"Missing macro inputs for {name}")
    module = ROOT / "Vendor/swift-stringify-macro.wasm/Sources" / name
    with tempfile.TemporaryDirectory(prefix="wasmkit-aot-replay-") as directory:
        path = Path(directory)
        handshake_path = path / "handshake.json"
        request_path = path / "request.json"
        handshake_path.write_text(re.sub(r"^ {4}", "", handshake[1], flags=re.M))
        request_path.write_text(re.sub(r"^ {8}", "", request[1], flags=re.M))
        mode = [] if args.mode == "aot" else ["--" + args.mode]
        if args.lazy_catalog:
            mode.append("--lazy-catalog")
        if args.continuation_counts:
            mode += ["--continuation-counts", str(args.continuation_counts.resolve())]
        if args.vm_self_profile:
            mode += ["--vm-self-profile", str(args.vm_self_profile.resolve())]
        if args.reply_output:
            mode += ["--reply-output", str(args.reply_output.resolve())]
        subprocess.run(
            [
                str(args.wasmkit.resolve()), "aot-macro", str(module), str(args.library.resolve()),
                "--handshake", str(handshake_path), "--request", str(request_path),
                "--warmup", str(args.warmup), "--samples", str(args.samples),
            ] + mode,
            cwd=ROOT, check=True,
        )


if __name__ == "__main__":
    main()
