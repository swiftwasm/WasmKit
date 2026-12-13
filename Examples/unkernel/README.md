# unkernel on WasmKit

Boots [unkernel](https://github.com/pithings/unkernel) on WasmKit. unkernel
is a real Linux kernel (7.3) compiled to a single WebAssembly module with an
MMU, running unmodified aarch64 user space through kwemu, a software CPU
linked into the kernel. This example is a WasmKit host for that module: it
boots the kernel's bundled base system, or Alpine Linux from a distro image,
on your terminal.

```sh
sudo apt-get install libslirp-dev   # or: brew install libslirp
./fetch-kernel.sh                   # pinned unkernel.wasm and alpine.erofs into ./kernel
swift run -c release unkernel-wasmkit kernel/unkernel.wasm --distro kernel/alpine.erofs --net
```

```
Welcome to Alpine Linux v3.24 on unkernel (aarch64)
~ ⇒ uname -a
Linux unkernel 7.3.8+ #bdb9ff8723eb Tue Dec  8 09:12:39 UTC 2026 aarch64 Linux
```

Press Ctrl-] to quit, or run `poweroff`. Without `--distro`, the kernel boots
its bundled busybox base shell. `--help` lists the options (`--mem`,
`--disk`, `--append`, `--verbose`).

With `--net` the guest gets a network through libslirp, a user-mode network
stack that needs no root: `eth0` gets 10.0.2.15 by DHCP, the gateway is
10.0.2.2, and DNS at 10.0.2.3 goes to the host's resolver, so `apk add`,
`wget` and `curl` work. `--forward 8080:80` forwards the host's
127.0.0.1:8080 to port 80 in the guest.

## How the host works

The kernel imports its memory, a WASI preview 1 subset and about 80
functions of module `unkernel`. The host side follows the kernel's
JavaScript host (`js/core/` in the unkernel repository):

| Kernel expects | This host |
| --- | --- |
| Each kernel task on its own Wasm stack, switched by the JSPI-suspending import `wasm_switch_to`; new tasks start at the export `ret_from_fork` | One OS thread per kernel task, each running its own WasmKit invocation. A switch hands a baton to the next thread and blocks the current one inside the host function ([TaskSwitcher.swift](Sources/unkernel-wasmkit/TaskSwitcher.swift)) |
| `poll_oneoff` suspends when idle | Blocks the kernel thread on a condition until a deadline or console input |
| Host IRQs ORed into the exported `wasm_host_irqs` word | Other host threads queue the bits, and the kernel thread applies them in `clock_time_get` and after an idle wait, so only one thread ever touches guest memory |
| The command line (`argv[1]`) and initramfs (`/initrd` in a preopened `/`) over WASI | Read from the bundle's `unkernel.cmdline` and `unkernel.initrd` custom sections |
| kwnet (Ethernet frames, IRQ 2) | libslirp, with its sockets polled on a thread of its own ([NetworkHost.swift](Sources/unkernel-wasmkit/NetworkHost.swift)). kwnet claims checksum offload, so the host fills in the TCP and UDP checksums of each frame the guest sends, which libslirp checks |
| kwblk disks | Files, served synchronously with `pread`/`pwrite` ([BlockHost.swift](Sources/unkernel-wasmkit/BlockHost.swift)); the distro image is `/dev/wda`, read-only |
| Display, sound, vsock, virtio-gpu, USB, ... | Absent: each probe answers `-ENODEV`, so the kernel registers no device |
| kwemu's JIT tier (`kw_host_jit_*`): hot aarch64 blocks compiled to small Wasm modules, installed into the kernel's function table | Each module is parsed and instantiated in the kernel's store against its memory and table, and `f.reference` goes into the slot ([JitHost.swift](Sources/unkernel-wasmkit/JitHost.swift)). Offered with tail-call chaining; `--no-jit` turns it off |

Only one thread runs guest code at a time, and the semaphore handoff orders
one thread's memory accesses before the next one's, so the kernel sees the
single CPU it was built for (the UP kernel, with a non-shared memory).

## Numbers

Measured 2026-12-13 on Linux x86-64 with unkernel 0.3.0-261211-8c60aa6,
256 MiB guest memory. The reference is the same kernel under unkernel's own
CLI on Node 26 with kwemu's JIT off (`--no-jit`), so both run the same
interpreter compiled to Wasm. Both columns here are without the JIT:

| | WasmKit | Node (V8), `--no-jit` |
| --- | --- | --- |
| Launch to the Alpine prompt | 1.5 s | 0.3 s |
| `sh` loop of 100000 `i=$((i+1))` | 122 s | 9.9 s |
| `seq 20000 \| sort -r \| md5sum` | 19.5 s | 0.95 s |

Kernel work (boot, syscalls, page faults) is compiled kernel code, so it is
only a few times slower than V8. User programs pay twice: WasmKit
interprets kwemu, which interprets aarch64.

kwemu's JIT takes out the inner interpreter for hot code. On WasmKit
(same day and machine; `time` in the guest, with `--net`):

| | `--no-jit` | JIT (default) |
| --- | --- | --- |
| `sh` loop of 20000 `i=$((i+1))` | 26.5 s | 15.2 s |
| `seq 20000 \| sort -r \| md5sum` | 20.3 s | 9.3 s |
| `apk update` | 23.7 s | 14.7 s |
| `wget https://example.com/` | 7.8 s | 6.1 s |

The JIT compiled about 360 blocks (2.5 MiB of Wasm) in about 12 ms in
these runs. Offering SIMD (`UNKERNEL_JIT_CAPS`, bit 5) or wide multiplies
(bit 10) made no measurable difference. An HTTPS handshake spends about
4 s of guest CPU in busybox's `ssl_client`, which the JIT speeds up least.

## Limits

- One CPU (the UP kernel); no display or sound; IPv4 only.
- A kernel task holds an OS thread, parked or not: about 100 threads for an
  Alpine boot. Stack switching in the engine would remove the threads.
- Starting or unwinding an invocation writes the store's
  `isSuspendable` flag (used by `ResumableCall`) while another thread may
  be running guest code. It always writes `false` here, but it is a data
  race in the strict sense.
- Changes to the root file system live in guest memory and are gone at
  exit.
- Every JIT-compiled module stays in the store after kwemu frees its slot:
  WasmKit frees a store's instances only with the store.
