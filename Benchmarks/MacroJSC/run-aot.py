"""Replay a Swift macro against a module built by wasmkit aot."""

import argparse
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("wasmkit", type=Path, help="wasmkit executable with AOT support")
    parser.add_argument("library", type=Path, help="trusted module.so built for this workload")
    parser.add_argument("case", choices=("Stringify", "Foundation", "Testing", "MMIO"))
    parser.add_argument("--warmup", type=int, default=1200)
    parser.add_argument("--samples", type=int, default=101)
    args = parser.parse_args()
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
        subprocess.run(
            [
                str(args.wasmkit.resolve()), "aot-macro", str(module), str(args.library.resolve()),
                "--handshake", str(handshake_path), "--request", str(request_path),
                "--warmup", str(args.warmup), "--samples", str(args.samples),
            ],
            cwd=ROOT, check=True,
        )


if __name__ == "__main__":
    main()
