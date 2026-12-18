# WasmKit call setup in Testing and MMIO

The release WasmKit build with native regions enabled was sampled while
replaying the existing macro requests. The diagnostic used Linux x86-64
`ptrace` interrupts at randomized 1–2 ms intervals on the benchmark worker.
For samples inside the warmed internal call handlers, the callee pointer came
from the original call operand before its native register load and from the
callee register thereafter. The frame initializer size came from that callee's
compiled instruction sequence. Function indices were resolved against the
shipped guest modules.

These samples describe where execution spends time inside the call handlers.
They are not dynamic call counts. The diagnostic run's timings include
sampling overhead.

| Expense sampled in call handlers | Testing | MMIO |
| --- | ---: | ---: |
| Attributed samples | 679 | 983 |
| Empty frame initialization image | 21% | 32% |
| Frame initialization image of at most 32 bytes | 68% | 75% |
| Callee is `swift_release` | 5% | 10% |
| Callee is `swift_retain` | 4% | 8% |

The most sampled callee in both modules is `swift_release`. Its ten-byte
guest body forwards its argument to `swift_nonatomic_release` and returns.
The existing call-site native region covers calls into the latter function.
A call into the forwarding wrapper still sets up a WasmKit frame. The wrapper
is the next candidate for applying the existing native region from the
original caller. Both original stack limits and the slow-path call frames
matter for this shape.

The size distribution also supports testing fixed frame-initialization paths
across all compiled callees. At most 32 bytes covers about two thirds of the
Testing call-handler samples and three quarters of MMIO's.
