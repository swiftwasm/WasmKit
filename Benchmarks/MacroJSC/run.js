// Run from the repository root with the JavaScriptCore shell.
"use strict";

const [selector = "", ...args] = globalThis.arguments;
const external = selector === "--guest";
const [modulePath, capabilityPath, requestPath] = external ? args.slice(0, 3) : [];
const [mode = "expand", countArg = "20", warmupArg = "1000", replyFlag] = external ? args.slice(3) : args;
const count = Number(countArg);
const warmup = Number(warmupArg);
if (!["startup", "cold", "expand", "hot"].includes(mode) ||
    !Number.isSafeInteger(count) || count < 1 ||
    !Number.isSafeInteger(warmup) || warmup < 0 ||
    (external && !(modulePath && capabilityPath && requestPath)) ||
    (replyFlag !== undefined && replyFlag !== "--reply"))
    throw new Error("Usage: jsc Benchmarks/MacroJSC/run.js -- [case filter | --guest module handshake request] [startup|cold|expand|hot] [samples] [hot warmup] [--reply]");

// Read the Swift benchmark's JSON literals so both drivers send the same requests.
let handshake, cases;
if (external) {
    handshake = readFile(capabilityPath);
    cases = [[modulePath.split("/").pop(), modulePath, readFile(requestPath)]];
} else {
    const source = readFile("Benchmarks/Benchmarks/MacroPlugin/MacroPlugin.swift");
    handshake = source.match(/let handshakeMessage = """\n([\s\S]*?)\n {4}"""/)[1].replace(/^ {4}/gm, "");
    cases = [...source.matchAll(/"([^"]+\.wasm)": #?"""\n([\s\S]*?)\n {8}"""#?/g)]
        .filter(([, name]) => name.includes(selector))
        .map(([, name, json]) => [name, "Vendor/swift-stringify-macro.wasm/Sources/" + name, json.replace(/^ {8}/gm, "")]);
}
if (cases.length === 0)
    throw new Error("No matching macro cases");
if (replyFlag === "--reply" && cases.length !== 1)
    throw new Error("Select one guest to print its expansion reply");

function frame(json) {
    // All current requests contain ASCII only.
    JSON.parse(json);
    const bytes = new Uint8Array(8 + json.length);
    new DataView(bytes.buffer).setBigUint64(0, BigInt(json.length), true);
    for (let i = 0; i < json.length; ++i) {
        const byte = json.charCodeAt(i);
        if (byte > 127)
            throw new Error("Non-ASCII request");
        bytes[8 + i] = byte;
    }
    return bytes;
}

const now = () => $262.agent.monotonicNow();
const capability = frame(handshake);

function plugin(module) {
    let memory;
    let input;
    let offset = 0;
    const output = new Uint8Array(65536);
    let written = 0;
    const view = () => new DataView(memory.buffer);
    const put = (ptr, value) => view().setUint32(ptr, value, true);
    const wasi = {
        args_get: () => 0,
        args_sizes_get(argc, size) { put(argc, 0); put(size, 0); return 0; },
        environ_get: () => 0,
        environ_sizes_get(count, size) { put(count, 0); put(size, 0); return 0; },
        clock_res_get(id, ptr) {
            if (id > 1) return 28; // EINVAL
            view().setBigUint64(ptr, 1000000n, true);
            return 0;
        },
        clock_time_get(id, _precision, ptr) {
            if (id > 1) return 28;
            const milliseconds = id === 0 ? Date.now() : now();
            view().setBigUint64(ptr, BigInt(Math.floor(milliseconds * 1000)) * 1000n, true);
            return 0;
        },
        fd_close: () => 0,
        fd_fdstat_get(fd, ptr) {
            if (fd > 2) return 8; // EBADF
            new Uint8Array(memory.buffer, ptr, 24).fill(0); // File type UNKNOWN for pipes.
            view().setBigUint64(ptr + 8, fd === 0 ? 2n : 64n, true);
            return 0;
        },
        fd_prestat_get: () => 8,
        fd_prestat_dir_name: () => 8,
        fd_read(fd, iov, count, result) {
            if (fd !== 0) return 8;
            const start = offset;
            const data = view();
            for (let i = 0; i < count; ++i, iov += 8) {
                const ptr = data.getUint32(iov, true);
                const length = Math.min(data.getUint32(iov + 4, true), input.length - offset);
                new Uint8Array(memory.buffer, ptr, length).set(input.subarray(offset, offset + length));
                offset += length;
            }
            put(result, offset - start);
            return 0;
        },
        fd_write(fd, iov, count, result) {
            if (fd !== 1 && fd !== 2) return 8;
            const start = written;
            const data = view();
            for (let i = 0; i < count; ++i, iov += 8) {
                const chunk = new Uint8Array(memory.buffer, data.getUint32(iov, true), data.getUint32(iov + 4, true));
                if (fd === 2)
                    throw new Error("Guest stderr: " + String.fromCharCode(...chunk));
                output.set(chunk, written);
                written += chunk.length;
            }
            put(result, written - start);
            return 0;
        },
        fd_seek: () => 70, // ESPIPE
        path_open: () => 8,
        proc_exit(code) { throw new Error("Guest exited with " + code); },
        random_get(ptr, length) {
            const bytes = new Uint8Array(memory.buffer, ptr, length);
            for (let i = 0; i < length; ++i)
                bytes[i] = Math.random() * 256;
            return 0;
        },
    };
    const imports = Object.create(null);
    for (const {name} of WebAssembly.Module.imports(module))
        imports[name] = wasi[name] ?? (() => { throw new Error("Unexpected WASI call: " + name); });
    const instance = new WebAssembly.Instance(module, {wasi_snapshot_preview1: imports});
    memory = instance.exports.memory;
    instance.exports._start();
    return {
        pump(request) {
            input = request;
            offset = written = 0;
            instance.exports.swift_wasm_macro_v1_pump();
            if (offset !== input.length || written < 8 ||
                new DataView(output.buffer).getBigUint64(0, true) !== BigInt(written - 8))
                throw new Error("Invalid macro exchange");
        },
        check(key) {
            // Inspect the ASCII protocol key. Non-ASCII payload bytes need no decoding here.
            const reply = JSON.parse(String.fromCharCode(...output.subarray(8, written)));
            if (!Object.hasOwn(reply, key))
                throw new Error("Unexpected reply: " + JSON.stringify(reply));
        },
        reply() {
            return decodeURIComponent(Array.from(output.subarray(8, written),
                byte => "%" + byte.toString(16).padStart(2, "0")).join(""));
        },
    };
}

if (replyFlag !== "--reply") print("case,mode,median_ms,min_ms,samples");
for (const [name, path, json] of cases) {
    const request = frame(json);
    const resultKey = "expandMacroResult";
    const bytes = readFile(path, "binary");
    const compile = () => new WebAssembly.Module(bytes);
    const setup = () => {
        const guest = plugin(compile());
        guest.pump(capability);
        guest.check("getCapabilityResult");
        return guest;
    };
    if (replyFlag === "--reply") {
        const guest = setup();
        guest.pump(request);
        guest.check(resultKey);
        print(guest.reply());
        continue;
    }
    const shared = mode === "expand" || mode === "hot" ? setup() : null;
    const warmupCount = mode === "expand" ? 2 : warmup;
    for (let i = 0; shared && i < warmupCount; ++i)
        shared.pump(request);
    if (shared && warmupCount > 0)
        shared.check(resultKey);
    const samples = [];
    for (let i = 0; i < count; ++i) {
        let guest = shared ?? (mode === "cold" ? setup() : null);
        const start = now();
        if (mode === "startup") {
            guest = plugin(compile());
            guest.pump(capability);
        }
        guest.pump(request);
        samples.push(now() - start);
        guest.check(resultKey);
    }
    samples.sort((a, b) => a - b);
    const median = (samples[Math.floor((count - 1) / 2)] + samples[Math.floor(count / 2)]) / 2;
    print([name, mode, median.toFixed(6), samples[0].toFixed(6), count].join(","));
}
