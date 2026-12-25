# Corpus for fused sequences

`Utilities/Sources/VMSpec/FusedSequences.swift` lists the runs of instructions
that the interpreter executes with one handler. `Utilities/fused-sequences.py`
chooses them from dispatch profiles of programs. This directory holds the Swift
half of those programs; the script's documentation has the commands.

The sequences have to pay for any module, so the programs are meant to be
ordinary code and nothing else: no program that WasmKit is benchmarked on for
the sequences' sake belongs here.

## Programs

Swift, built for `wasm32-unknown-wasip1` in release mode, each profiled both as
built and after `wasm-opt -O3` (18 profiles):

| Program | What it does |
|---|---|
| `text` | Splitting, searching, case mapping and formatting of strings and Unicode scalars |
| `coll` | Arrays, dictionaries, sets, sorting, a heap and a ring buffer |
| `json` | A hand-written JSON parser and printer, and `JSONEncoder`/`JSONDecoder` |
| `lang` | A lexer, parser, constant folder, printer and tree-walking interpreter for a small language |
| `oop` | Class hierarchies, protocols with existentials and generics, closures |
| `num` | Integer and floating-point kernels: sieve, matrix product, hashing, big numbers |
| `found` | Foundation: dates, URLs, `Data`, formatting, regular expressions |
| `proto` | swift-protobuf: binary, JSON and text round-trips of the well-known types |
| `mixed` | A bit of each of the above in one program |

C, C++ and Rust (34 profiles), from `Vendor/wish-you-were-fast` and
`Vendor/coremark`: CoreMark; the libsodium benchmarks `auth2`, `box_easy`,
`chacha20`, `codecs`, `generichash`, `hash3`, `scalarmult`, `secretbox` and
`sign2`; the PolyBench kernels `atax`, `durbin`, `floyd-warshall`, `lu` and
`nussinov`; the Ostrich kernels `crc`, `fft`, `hmm`, `nqueens` and
`page-rank`; and the R3 applications that run without a replay harness for at
least 100,000 instructions.

The two halves weigh the same: each Swift profile was given the weight 34 and
each of the others the weight 18.
