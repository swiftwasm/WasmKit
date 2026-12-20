#if os(Linux) && (arch(x86_64) || arch(arm64))
    import CLICommands
    import Foundation
    import Testing
    import WAT
    import WasmKit

    @Suite(.enabled(if: EngineConfiguration().threadingModel == .direct))
    struct AcceleratorProfileTests {
        /// Replies `{}` to each message. The first byte of a message picks the function that runs: `s` is a
        /// short one, `l` a loop, and `t` traps after another function.
        private static let plugin = """
            (module
                (import "wasi_snapshot_preview1" "fd_read" (func $read (param i32 i32 i32 i32) (result i32)))
                (import "wasi_snapshot_preview1" "fd_write" (func $write (param i32 i32 i32 i32) (result i32)))
                (memory (export "memory") 1)
                (data (i32.const 100) "\\02\\00\\00\\00\\00\\00\\00\\00{}")
                (func $startup (result i32) (i32.const 1))
                (func $short (result i32) (i32.const 2))
                (func $loop (result i32) (local i32)
                    (loop $again
                        (local.set 0 (i32.add (local.get 0) (i32.const 1)))
                        (br_if $again (i32.lt_u (local.get 0) (i32.const 200000))))
                    (local.get 0))
                (func $beforeTrap (result i32) (i32.const 4))
                (func $unused (result i32) (i32.const 5))
                (func (export "_start") (drop (call $startup)))
                (func (export "swift_wasm_macro_v1_pump")
                    (i32.store (i32.const 0) (i32.const 1000))
                    (i32.store (i32.const 4) (i32.const 8))
                    (drop (call $read (i32.const 0) (i32.const 0) (i32.const 1) (i32.const 16)))
                    (i32.store (i32.const 4) (i32.load (i32.const 1000)))
                    (drop (call $read (i32.const 0) (i32.const 0) (i32.const 1) (i32.const 16)))
                    (if (i32.eq (i32.load8_u (i32.const 1000)) (i32.const 115)) (then (drop (call $short))))
                    (if (i32.eq (i32.load8_u (i32.const 1000)) (i32.const 108)) (then (drop (call $loop))))
                    (if (i32.eq (i32.load8_u (i32.const 1000)) (i32.const 116)) (then (drop (call $beforeTrap)) (unreachable)))
                    (i32.store (i32.const 0) (i32.const 100))
                    (i32.store (i32.const 4) (i32.const 10))
                    (drop (call $write (i32.const 1) (i32.const 0) (i32.const 1) (i32.const 16))))
            )
            """

        @Test func profileCountsRequestsAndTime() throws {
            let module = try parseWasm(bytes: wat2wasm(Self.plugin))
            let requests = ["s", "l", "t", "s", "l", "s"].map { Data($0.utf8) }
            let (profile, trapped) = try ProfileAccelerator.profile(module, handshake: Data("h".utf8), requests: requests)
            #expect(trapped == [2])
            #expect(profile.roles == [.init(name: "", requests: 6)])

            let emitter = try CEmitter(module: module)
            func function(_ index: Int) throws -> AcceleratorProfile.Function? {
                let key = try #require(try emitter.acceleratorKey(index))
                return profile.functions.first { $0.key == [key.0, key.1] }
            }
            let counts = try (0..<7).map { try function($0)?.requests[0] }
            #expect(counts == [6, 3, 2, 1, nil, 6, 6])
            let loop = try #require(try function(2))
            #expect(loop.time[0] * 2 > profile.functions.map { $0.time[0] }.reduce(0, +))
            #expect(loop.size == emitter.bodySize(2))
        }

        private static func function(_ id: UInt64, size: Int = 1000, requests: Int, time: UInt64) -> AcceleratorProfile.Function {
            .init(key: [id, 0], size: size, requests: [requests], time: [time])
        }

        private static func selected(_ functions: [[AcceleratorProfile.Function]], roles: [Int] = [10], limit: Int?) -> [UInt64] {
            let roles = roles.map { AcceleratorProfile.Role(name: "", requests: $0) }
            let selection = AcceleratorSelection(functions.map { .init(roles: roles, functions: $0) }, nativeSizeLimit: limit)
            return (0..<100).filter { selection.contains(($0, 0)) }
        }

        @Test func selectionBalancesTimeAndFrequency() {
            // Each function is about 2,450 bytes, so ten thousand fit four: two for their time and two for how
            // often they run.
            let functions = [
                Self.function(0, requests: 1, time: 5), Self.function(1, requests: 1, time: 2),
                Self.function(2, requests: 1, time: 1), Self.function(3, requests: 10, time: 0),
                Self.function(4, requests: 9, time: 0), Self.function(5, requests: 2, time: 0),
            ]
            #expect(Self.selected([functions], limit: 10_000) == [0, 1, 3, 4])
            #expect(Self.selected([functions], limit: nil) == [0, 1, 2, 3, 4, 5])
            #expect(Self.selected([functions], limit: 10) == [])
        }

        @Test func selectionPrefersTimePerByte() {
            let functions = [Self.function(0, size: 2000, requests: 1, time: 5), Self.function(1, size: 100, requests: 1, time: 1)]
            #expect(Self.selected([functions], limit: 1000) == [1])
        }

        @Test func selectionWeighsRolesEqually() {
            // Running for both requests of one role says more than running for half the requests of another.
            let functions = [
                AcceleratorProfile.Function(key: [0, 0], size: 1000, requests: [50, 0], time: [60, 0]),
                AcceleratorProfile.Function(key: [1, 0], size: 1000, requests: [0, 2], time: [0, 3]),
                AcceleratorProfile.Function(key: [2, 0], size: 1000, requests: [100, 2], time: [0, 0]),
                AcceleratorProfile.Function(key: [3, 0], size: 1000, requests: [10, 0], time: [40, 0]),
            ]
            #expect(Self.selected([functions], roles: [100, 2], limit: 4200) == [1])
            #expect(Self.selected([functions], roles: [100, 2], limit: 5000) == [1, 2])
        }

        /// A function that matters to one donor is not worth less because the others lack it.
        @Test func selectionUsesTheDonorAFunctionMattersToMost() {
            let shared = Self.function(0, requests: 1, time: 2)
            let rest = { Self.function(2, size: 100_000, requests: 1, time: $0) }
            let donors = [[shared, rest(8)], [shared, rest(8)], [shared, Self.function(1, requests: 1, time: 3), rest(5)]]
            #expect(Self.selected(donors, limit: 4200) == [1])
        }
    }
#endif
