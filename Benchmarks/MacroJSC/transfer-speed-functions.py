"""Transfer an AOT speed allowlist between modules by unique function name."""

import argparse
from collections import Counter
import json
from pathlib import Path
import re
import subprocess
import sys


def defined_names(module):
    dump = subprocess.check_output(["wasm-objdump", "-x", module], text=True)
    names = {}
    # Only the Function section enumerates definitions without imports or aliases.
    section = re.search(r"^Function\[(\d+)\]:\n((?: - .*\n)*)", dump, re.MULTILINE)
    if section is None:
        raise ValueError(f"cannot read definitions in {module}")
    entries = section[2].splitlines()
    if len(entries) != int(section[1]):
        raise ValueError(f"incomplete function section in {module}")
    for index, entry in enumerate(entries):
        match = re.fullmatch(r" - func\[(\d+)\] sig=\d+(?: <(.*)>)?", entry)
        if match is None:
            raise ValueError(f"unrecognized function entry in {module}: {entry}")
        if match[2]:
            names[index] = match[2]
    occurrences = Counter(names.values())
    return len(entries), {index: name for index, name in names.items() if occurrences[name] == 1}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("target", type=Path)
    parser.add_argument("speed_functions", type=Path, help="source allowlist of zero-based defined indices")
    args = parser.parse_args()
    try:
        count, source = defined_names(args.source)
        _, target = defined_names(args.target)
        indices = json.loads(args.speed_functions.read_text())
        if not isinstance(indices, list) or any(type(i) is not int or not 0 <= i < count for i in indices):
            raise ValueError("source allowlist must contain in-range defined-function indices")
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
    selected = set(indices)
    requested = {source[i] for i in selected if i in source}
    transferred = sorted(i for i, name in target.items() if name in requested)
    print(f"Transferred {len(transferred)} of {len(selected)} selected functions by unique exact name.", file=sys.stderr)
    print(json.dumps(transferred))


if __name__ == "__main__":
    main()
