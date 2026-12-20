"""Build the donor plugins for one Swift release and swift-syntax version, in the forms plugins are distributed in.

A function matches only if its whole body does, so a donor has to go through the
same steps as the plugins it stands for. Clang runs `wasm-opt` after linking when
there is one on PATH, and projects often run it again, so each donor is written
unoptimized, optimized once and optimized twice.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import subprocess

FIXTURE = Path(__file__).resolve().parent / "Fixtures/AcceleratorDonor"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("output", type=Path, help="directory for the donors and their build files")
    parser.add_argument("--toolchain", type=Path, required=True, help="the toolchain's usr directory")
    parser.add_argument("--sdk", required=True, help="Swift SDK identifier")
    parser.add_argument("--sdks-path", type=Path, help="directory with the Swift SDK bundle")
    parser.add_argument("--swift-syntax", type=Path, required=True, help="swift-syntax checkout")
    parser.add_argument("--wasm-opt", type=Path, action="append", default=[], help="wasm-opt to use. May be repeated.")
    parser.add_argument("--optimization", action="append", choices=("-O", "-Osize"), help="default: both")
    parser.add_argument("--jobs", type=int, default=os.cpu_count())
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)

    # Keep wasm-opt out of the link. Its runs are explicit below.
    path = [str(args.toolchain.resolve() / "bin"), "/usr/bin", "/bin"]
    if shutil.which("wasm-opt", path=":".join(path[1:])):
        parser.error("wasm-opt is in a system directory, where the linker driver would run it")
    environment = dict(os.environ, PATH=":".join(path))
    # Function addresses are table indices. Below 256 they can't be told from other
    # constants and would become part of a function's identity, so start higher.
    linker = args.toolchain / "bin/wasm-ld"
    has_table_base = "--table-base" in subprocess.run([linker, "--help"], text=True, check=True, stdout=subprocess.PIPE).stdout
    table = ["-Xlinker", "--table-base=1024"] if has_table_base else []
    # swift-syntax can overflow the default stack of 64 KiB, which corrupts the plugin's data without a trap.
    # Where the stack ends is not part of any function's body.
    stack = ["-Xlinker", "-z", "-Xlinker", "stack-size=8388608"]
    versions = []
    for tool in args.wasm_opt:
        text = subprocess.run([tool, "--version"], text=True, check=True, stdout=subprocess.PIPE).stdout
        versions.append((text.split()[2], tool))

    for level in args.optimization or ("-O", "-Osize"):
        name = level[1:]
        package = output / f"package-{name}"
        shutil.copytree(FIXTURE, package, dirs_exist_ok=True)
        link = output / "swift-syntax"
        if not link.exists():
            link.symlink_to(args.swift_syntax.resolve(), target_is_directory=True)
        command = [
            "swift", "build", "--package-path", package, "--swift-sdk", args.sdk, "-c", "release",
            "--jobs", str(args.jobs), *(["-Xswiftc", level] if level != "-O" else []), *table, *stack]
        if args.sdks_path:
            command += ["--swift-sdks-path", args.sdks_path.resolve()]
        for product in ("DonorPlugin", "MinimalDonorPlugin"):
            subprocess.run([*command, "--product", product], check=True, env=environment)
        binaries = subprocess.run([*command, "--show-bin-path"], check=True, env=environment, text=True, stdout=subprocess.PIPE).stdout

        def optimize(job):
            kind, version, tool = job
            once, twice = (output / f"{kind}-{name}-{version}{suffix}.wasm" for suffix in ("", "x2"))
            subprocess.run([tool, "-Os", output / f"{kind}-{name}-raw.wasm", "-o", once], check=True)
            subprocess.run([tool, "-Os", once, "-o", twice], check=True)

        kinds = {"full": "DonorPlugin", "minimal": "MinimalDonorPlugin"}
        for kind, product in kinds.items():
            shutil.copyfile(Path(binaries.strip()) / f"{product}.wasm", output / f"{kind}-{name}-raw.wasm")
        with ThreadPoolExecutor(4) as pool:
            list(pool.map(optimize, [(kind, *version) for kind in kinds for version in versions]))
    print("\n".join(str(file) for file in sorted(output.glob("*.wasm"))))


if __name__ == "__main__":
    main()
