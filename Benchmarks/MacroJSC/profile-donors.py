"""Record which functions of the donor plugins run, to build an accelerator of limited size.

The requests come from the Swift snippets in the donor fixture, none of which is
taken from a plugin an accelerator is measured with. They carry the build
configuration that compilers send along with each request. Decoding it takes
code of its own, which a library chosen without it would lack.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

REQUESTS = Path(__file__).resolve().parent / "Fixtures/AcceleratorDonor/Requests"
HANDSHAKE = {"getCapability": {"capability": {"protocolVersion": 8}}}


def snippets(name):
    return (REQUESTS / f"{name}.txt").read_text().removesuffix("\n").split("\n----\n")


class Requests(list):
    def __init__(self, module):
        self.module = module
        self.configuration = (REQUESTS / "build-configuration.json").read_text().strip()

    @staticmethod
    def syntax(kind, source):
        location = {"fileID": "Train/File.swift", "fileName": "/src/Train/File.swift", "line": 1, "column": 1, "offset": 0}
        return {"kind": kind, "source": source, "location": location}

    def add(self, message, macro, role, fields):
        self.append({message: {
            "macro": {"moduleName": self.module, "typeName": macro, "name": macro[0].lower() + macro[1:]},
            "macroRole": role, "discriminator": f"$s5Train{len(self)}xfM_", "lexicalContext": [],
            "staticBuildConfiguration": self.configuration, **fields}})

    def attached(self, macro, role, declaration, attribute=None, parent=None, extended=None, conformances=None):
        attribute = attribute or f"@{macro}"
        fields = {
            "attributeSyntax": self.syntax("attribute", attribute),
            "declSyntax": self.syntax("declaration", f"{attribute}\n{declaration}"),
        }
        if len(self) % 3 == 0:
            fields["lexicalContext"] = [self.syntax("declaration", "struct Outer {}")]
        if parent:
            fields["parentDeclSyntax"] = self.syntax("declaration", parent)
        if extended:
            fields["extendedTypeSyntax"] = self.syntax("type", extended)
        if conformances:
            fields["conformanceListSyntax"] = self.syntax("declaration", conformances)
        self.add("expandAttachedMacro", macro, role, fields)

    def freestanding(self, macro, role, source):
        kind = "expression" if role == "expression" else "declaration"
        self.add("expandFreestandingMacro", macro, role, {"syntax": self.syntax(kind, source)})


def quoted(source):
    pounds = "#"
    while f'"{pounds}' in source or f"\\{pounds}" in source:
        pounds += "#"
    return f'{pounds}"""\n{source}\n"""{pounds}'


def full_requests():
    requests = Requests("DonorPlugin")
    declarations = snippets("declarations")
    for declaration in declarations:
        requests.attached("Members", "member", declaration)
        requests.attached("Members", "member", f"  // leading\n  {declaration}", "@Members(x: 1)")
        requests.attached(
            "Members", "extension", declaration, extended="Outer.Name<Int>", conformances="struct Placeholder: Sendable {}")
        requests.attached("Around", "peer", declaration)
    for index, member in enumerate(snippets("members")):
        requests.attached("Around", "peer", member)
        requests.attached("Around", "accessor", member, '@Around(key: "k", 2)')
        requests.attached("Members", "memberAttribute", member, parent=declarations[index % 4])
    for expression in snippets("expressions"):
        requests.freestanding("Describe", "expression", f"#describe({expression})")
        requests.freestanding("Describe", "codeItem", f"#describe(a: {expression}, {expression})")
    for source in snippets("sources"):
        requests.freestanding("Declare", "declaration", f"#declare({quoted(source)})")
    # Mistakes in the use of a macro.
    requests.freestanding("Declare", "declaration", "#declare(x)")
    requests.freestanding("Describe", "expression", "#describe")
    requests.freestanding("Missing", "expression", "#missing(1)")
    requests.attached("Missing", "member", declarations[0])
    requests.attached("Around", "member", declarations[0])
    return requests


def minimal_requests():
    requests = Requests("MinimalDonorPlugin")
    for expression in snippets("expressions"):
        requests.freestanding("CountArguments", "expression", f"#countArguments({expression}, {expression})")
    requests.freestanding("CountArguments", "expression", "#countArguments")
    requests.freestanding("Missing", "expression", "#missing(1)")
    return requests


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("wasmkit", type=Path)
    parser.add_argument("output", type=Path, help="directory for the profiles")
    parser.add_argument("donors", type=Path, nargs="+", help="plugins from build-donors.py")
    parser.add_argument("--jobs", type=int, default=os.cpu_count())
    parser.add_argument("--timeout", type=float, default=1800, help="seconds to allow per donor")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory() as directory:
        directory = Path(directory)
        (directory / "handshake.json").write_text(json.dumps(HANDSHAKE))
        # Compilers send text as it is. Some versions of the plugins' JSON decoder reject escaped surrogate pairs.
        for kind, requests in (("full", full_requests()), ("minimal", minimal_requests())):
            (directory / f"{kind}.jsonl").write_text("\n".join(json.dumps(request, ensure_ascii=False) for request in requests))

        def profile(donor):
            kind = donor.name.split("-")[0]
            if kind not in ("full", "minimal"):
                return f"{donor}: not named like a donor from build-donors.py"
            # Donors for different toolchains have the same file names.
            output = args.output / f"{donor.resolve().parent.name}-{donor.stem}.json"
            command = [
                args.wasmkit.resolve(), "profile-accelerator", donor, "--handshake", directory / "handshake.json",
                "--requests", directory / f"{kind}.jsonl", "--output", output]
            try:
                result = subprocess.run(command, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=args.timeout)
            except subprocess.TimeoutExpired:
                return f"{donor}: timed out"
            print(result.stdout, end="", flush=True)
            return f"{donor}: {result.stderr.strip()[-500:]}" if result.returncode else None

        with ThreadPoolExecutor(args.jobs) as pool:
            failures = [failure for failure in pool.map(profile, args.donors) if failure]
    if failures:
        sys.exit("\n".join(failures))


if __name__ == "__main__":
    main()
