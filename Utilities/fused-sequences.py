#!/usr/bin/env python3
"""Chooses the instruction sequences that WasmKit fuses into one handler.

Every instruction the interpreter runs ends with an indirect jump to the handler
of the next one. A fused sequence is a run of adjacent instructions that one
handler executes, which saves the jumps inside the run. This script picks the
sequences from dispatch profiles of real programs and writes
Utilities/Sources/VMSpec/FusedSequences.swift; `vmgen` generates the handlers.

Usage:

    # 1. Where each instruction can stand in a sequence.
    swift run --package-path Utilities WasmKitDevUtils vmgen fusion-kinds > kinds.txt
    # 2. Profiles, from a build that counts dispatches. Native regions must be
    #    off (the default), so that no instruction is fused yet.
    swift build -c release --product wasmkit-cli -Xcc -DWASMKIT_TC_PROFILE
    WASMKIT_TC_PROFILE=prog.profile wasmkit-cli run prog.wasm
    # 3. The sequences.
    Utilities/fused-sequences.py --kinds kinds.txt a.profile b.profile:2 ...

A profile may be followed by `:weight`. Every profile counts the same otherwise,
however long its program ran.

How the sequences are chosen. The translator replaces the instruction at every
position by the longest sequence that starts there, so a sequence is worth the
dispatches that this *adds* to what the sequences chosen so far already save.
The script simulates the translator on the profiles and repeatedly joins the two
matches that most often follow one another, the way byte-pair encoding grows a
vocabulary. One program site contributes at most `--cap` of its program's
dispatches to a candidate, so that a sequence is chosen because many sites use
it and not because it is the inner loop of one benchmark.

The profile has a line for every (handler left, instruction entered) pair:
`name handler next pc count`, where `name` and `handler` are the handler that was
left, `next` is the handler entered and `pc` is the address of the operands of
the instruction entered.
"""
import argparse
import collections
import os
import sys

STRAIGHT, CONDITIONAL, LAST, NEVER = "s", "c", "f", "x"


def load_profile(path, kinds):
    """Returns the program as runs of adjacent instructions.

    A run is a list of [name, count, link, fall] in address order. `link` says
    how the instruction reaches the next one of the run: STRAIGHT always,
    CONDITIONAL when a branch is not taken (`fall` times), None not at all.
    """
    rows = [line.split() for line in open(path)]
    names = {int(handler, 16): name for name, handler, _, _, _ in rows}
    executed = {}  # address -> [name, count]
    arrivals = collections.defaultdict(collections.Counter)  # address -> name left -> count
    for left, _, entered, pc, count in rows:
        name = names.get(int(entered, 16))
        if name is None:
            # Entered a handler that never dispatched: a trap or the end.
            continue
        address = int(pc, 16) - 8
        entry = executed.setdefault(address, [name, 0])
        entry[1] += int(count)
        arrivals[address][left] += int(count)
    addresses = sorted(executed)
    # The profile does not have the widths of the instructions. The smallest
    # distance from an instruction to the next executed one is its width.
    width = {}
    for address, following in zip(addresses, addresses[1:]):
        name = executed[address][0]
        width[name] = min(width.get(name, 1 << 30), (following - address) // 8)
    runs, run = [], []
    for index, address in enumerate(addresses):
        name, count = executed[address]
        kind = kinds.get(name, NEVER)
        if kind == NEVER:
            if run:
                runs.append(run)
                run = []
            continue
        link, fall = None, 0
        if index + 1 < len(addresses) and kind in (STRAIGHT, CONDITIONAL):
            following = addresses[index + 1]
            adjacent = following - address == 8 * width.get(name, 1 << 30)
            if adjacent and kinds.get(executed[following][0], NEVER) != NEVER:
                link = kind
                if kind == CONDITIONAL:
                    fall = min(count, arrivals[following][name])
        run.append([name, count, link, fall])
        if link is None:
            runs.append(run)
            run = []
    if run:
        runs.append(run)
    return runs


class Chooser:
    def __init__(self, max_length, cap):
        self.max_length = max_length
        self.cap = cap
        self.trie = {}
        self.sequences = []

    def add(self, names):
        node = self.trie
        for name in names:
            node = node.setdefault(name, {})
        node[None] = True
        self.sequences.append(names)

    def match(self, run, start):
        """The length of the longest sequence at `start`, or 1."""
        node, position, best = self.trie, start, 1
        while True:
            node = node.get(run[position][0])
            if node is None:
                break
            if None in node:
                best = position - start + 1
            if run[position][2] is None or position + 1 >= len(run) or position - start + 1 >= self.max_length:
                break
            position += 1
        return best

    def simulate(self, runs, candidates=None, total=1, weight=1.0):
        """Returns the dispatches left, and counts the pairs of matches that
        follow one another in `candidates`."""
        dispatches = 0
        for run in runs:
            # How often each instruction runs inside a sequence that starts earlier.
            inside = [0] * (len(run) + 1)
            for start in range(len(run)):
                entered = run[start][1] - inside[start]
                if entered <= 0:
                    continue
                dispatches += entered
                length = self.match(run, start)
                through = entered
                for position in range(start, start + length - 1):
                    if run[position][2] == CONDITIONAL:
                        through = min(through, max(0, min(run[position][3], run[position + 1][1] - inside[position + 1])))
                    inside[position + 1] += through
                end = start + length
                if candidates is None or end >= len(run) or run[end - 1][2] is None:
                    continue
                if run[end - 1][2] == CONDITIONAL:
                    through = min(through, max(0, run[end - 1][3]))
                following = self.match(run, end)
                if length + following <= self.max_length and through > 0:
                    share = through / total
                    if self.cap:
                        share = min(share, self.cap)
                    candidates[tuple(entry[0] for entry in run[start:end + following])] += share * weight
        return dispatches


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--kinds", required=True, help="output of `vmgen fusion-kinds`")
    parser.add_argument("--count", type=int, default=1000, help="number of sequences")
    parser.add_argument("--max-length", type=int, default=8, help="longest sequence, in instructions")
    parser.add_argument("--cap", type=float, default=1e-4, help="most that one site adds to a candidate, as a share of its program")
    parser.add_argument("--min-dispatches", type=int, default=100_000, help="profiles of shorter runs are left out")
    parser.add_argument("--evaluate", action="append", default=[], help="a profile to report on and not to choose from")
    parser.add_argument(
        "--output", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "Sources", "VMSpec", "FusedSequences.swift"))
    parser.add_argument("profiles", nargs="+", metavar="profile[:weight]")
    arguments = parser.parse_args()

    kinds = dict(line.split() for line in open(arguments.kinds))
    training = []
    for argument in arguments.profiles:
        path, _, weight = argument.partition(":")
        runs = load_profile(path, kinds)
        total = sum(entry[1] for run in runs for entry in run)
        if total < arguments.min_dispatches:
            # A program that stopped at once says nothing, and would count as
            # much as the others.
            print(f"warning: {path} is left out: {total} dispatches", file=sys.stderr)
            continue
        training.append((path, runs, total, float(weight or 1)))

    chooser = Chooser(arguments.max_length, arguments.cap)
    while len(chooser.sequences) < arguments.count:
        candidates = collections.Counter()
        for _, runs, total, weight in training:
            chooser.simulate(runs, candidates, total, weight)
        # Several at a time: a simulation of every profile for each sequence
        # would take hours and chooses nearly the same ones.
        remaining = arguments.count - len(chooser.sequences)
        batch = 8 if len(chooser.sequences) < 40 else max(1, min(remaining, arguments.count // 20))
        best = [names for names, _ in candidates.most_common(min(batch, remaining))]
        if not best:
            break
        for names in best:
            chooser.add(names)

    plain = Chooser(arguments.max_length, 0)
    evaluated = [(path, runs) for path, runs, _, _ in training]
    evaluated += [(path, load_profile(path, kinds)) for path in arguments.evaluate]
    for path, runs in evaluated:
        before, after = plain.simulate(runs), chooser.simulate(runs)
        note = " (not chosen from)" if path in arguments.evaluate else ""
        print(f"{os.path.basename(path)}: {1 - after / max(before, 1):.1%} fewer dispatches{note}", file=sys.stderr)

    with open(arguments.output, "w") as output:
        output.write("// swift-format-ignore-file\n")
        output.write("//// Automatically generated by Utilities/fused-sequences.py\n")
        output.write("//// DO NOT EDIT DIRECTLY\n\n")
        output.write("extension VMGen {\n")
        output.write("    /// Runs of adjacent instructions that one handler executes, the most\n")
        output.write("    /// valuable first. See `fusedInstructions`.\n")
        output.write("    static let fusedSequences: [[String]] = [\n")
        for names in chooser.sequences:
            output.write("        [" + ", ".join(f'"{name}"' for name in names) + "],\n")
        output.write("    ]\n}\n")
    print(f"{len(chooser.sequences)} sequences written to {arguments.output}", file=sys.stderr)


if __name__ == "__main__":
    main()
