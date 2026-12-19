#if os(Linux) && (arch(x86_64) || arch(arm64))
    import CLICommands
    import Foundation
    import Testing
    import WASTRunner
    import WAT
    import WasmKit
    import WasmParser

    /// Whether the C compiler that builds accelerators is installed.
    private let hasClang: Bool = {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["clang", "--version"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }()

    @Suite(.enabled(if: hasClang && EngineConfiguration().threadingModel == .direct))
    struct AcceleratorTests {
        private struct HostError: Error, Equatable { var code: Int32 }

        private static let directory = FileManager.default.temporaryDirectory.appending(path: "wasmkit-accelerator-tests-\(UUID().uuidString)")

        private static func accelerator(donors: [Module]) throws -> Accelerator {
            let directory = directory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            var builder = try AcceleratorBuilder(directory: directory)
            for donor in donors { try builder.add(donor) }
            let library = directory.appending(path: "library.so").path
            try builder.finish(output: library, flags: ["-O1"])
            return try Accelerator(path: library)
        }

        private static func module(_ text: String) throws -> Module { try parseWasm(bytes: wat2wasm(text)) }

        private static func reason(_ body: () throws -> [Value]) -> String {
            do { return "\(try body())" } catch let trap as Trap { return "\(trap.reason)" } catch { return "\(error)" }
        }

        // MARK: Mixed execution

        /// Functions that the guests below share with their donor.
        private static let shared = """
            (func $leaf (param i32 i32) (result i32) (i32.sub (i32.mul (local.get 0) (i32.const 3)) (local.get 1)))
            (func $wide (param i64 f32 f64 i32) (result f64)
                (f64.add (f64.add (f64.convert_i64_s (local.get 0)) (f64.promote_f32 (local.get 1)))
                    (f64.add (local.get 2) (f64.convert_i32_s (local.get 3)))))
            (func $apply (param i32 i32 i32) (result i32)
                (call_indirect (type $binary) (local.get 0) (local.get 1) (local.get 2)))
            (func $store (param i32 i32) (i32.store offset=4096 (local.get 0) (local.get 1)))
            (func $load (param i32) (result i32) (i32.load offset=4096 (local.get 0)))
            (func $divide (param i32 i32) (result i32) (i32.div_s (local.get 0) (local.get 1)))
            (func $count (result i32)
                (global.set $counter (i32.add (global.get $counter) (i32.const 1)))
                (global.get $counter))
            """

        private static let donor = """
            (module
                (type $binary (func (param i32 i32) (result i32)))
                (memory 1) (table 4 funcref) (global $counter (mut i32) (i32.const 0))
                \(shared)
                (elem declare func $leaf $wide $apply $store $load $divide $count)
            )
            """

        /// A module that numbers everything differently from the donor, and whose own functions are
        /// not in the library.
        private static let guest = """
            (module
                (type $unused (func (param f64 f64 f64)))
                (type $binary (func (param i32 i32) (result i32)))
                (import "host" "fail" (func $fail (param i32) (result i32)))
                (import "host" "again" (func $again (param i32) (result i32)))
                (memory (export "memory") 1 4)
                (table (export "table") 6 funcref)
                (global (mut i64) (i64.const -1))
                (global $counter (mut i32) (i32.const 40))
                (elem (i32.const 1) $leaf $viaVM $divide $viaHost)
                (func $viaVM (type $binary)
                    (local i64)
                    (local.set 2 (i64.extend_i32_u (call $leaf (local.get 1) (local.get 0))))
                    (i32.add (i32.wrap_i64 (local.get 2)) (i32.const 1000)))
                (func $viaHost (type $binary) (i32.add (call $fail (local.get 0)) (local.get 1)))
                \(shared)
                (func (export "apply") (param i32 i32 i32) (result i32)
                    (i32.xor (call $apply (local.get 0) (local.get 1) (local.get 2)) (i32.const 0)))
                (func (export "wide") (param i64 f32 f64 i32) (result f64)
                    (f64.neg (call $wide (local.get 0) (local.get 1) (local.get 2) (local.get 3))))
                (func (export "grow") (param i32) (result i32)
                    (call $store (i32.const 8) (i32.const 77))
                    (drop (memory.grow (local.get 0)))
                    (call $store (i32.const 65532) (i32.const 88))
                    (i32.add (call $load (i32.const 8)) (call $load (i32.const 65532))))
                (func (export "load") (param i32) (result i32) (i32.or (call $load (local.get 0)) (i32.const 0)))
                (func (export "patch") (param i32 i32) (result i32)
                    (table.set (local.get 0) (table.get (local.get 1)))
                    (call $apply (i32.const 9) (i32.const 4) (local.get 0)))
                (func (export "count") (result i32)
                    (drop (call $count))
                    (global.set $counter (i32.mul (global.get $counter) (i32.const 2)))
                    (call $count))
                (func $down (export "down") (param i32 i32) (result i32)
                    (if (result i32) (i32.eqz (local.get 0))
                        (then (call $apply (i32.const 7) (local.get 1) (i32.const 3)))
                        (else (i32.add (call $down (i32.sub (local.get 0) (i32.const 1)) (local.get 1)) (i32.const 1)))))
                (func (export "again") (param i32) (result i32) (i32.add (call $again (local.get 0)) (i32.const 1)))
            )
            """

        private static func instantiate(_ module: Module, accelerator: Accelerator?) throws -> Instance {
            var configuration = EngineConfiguration()
            configuration.threadingModel = .direct
            let store = Store(engine: Engine(configuration: configuration))
            var imports = Imports()
            imports.define(
                module: "host", name: "fail",
                Function(store: store, parameters: [.i32], results: [.i32]) { _, arguments in
                    if arguments[0].i32 > 100 { throw HostError(code: Int32(bitPattern: arguments[0].i32)) }
                    return arguments
                })
            imports.define(
                module: "host", name: "again",
                Function(store: store, parameters: [.i32], results: [.i32]) { caller, arguments in
                    let apply = caller.instance!.exports[function: "apply"]!
                    // A trap that the host recovers from must not disturb the calls around it.
                    _ = try? apply([.i32(1), .i32(0), .i32(3)])
                    return try apply([arguments[0], .i32(5), .i32(2)])
                })
            guard let accelerator else { return try module.instantiate(store: store, imports: imports) }
            return try module.instantiate(store: store, imports: imports, accelerator: accelerator)
        }

        @Test func guestWithUnknownFunctionsBehavesLikeTheInterpreter() throws {
            let accelerator = try Self.accelerator(donors: [Self.module(Self.donor)])
            let module = try Self.module(Self.guest)
            let calls: [(String, [Value])] = [
                ("apply", [.i32(10), .i32(4), .i32(1)]),  // native to native
                ("apply", [.i32(10), .i32(4), .i32(2)]),  // native to the VM and back
                ("apply", [.i32(10), .i32(4), .i32(3)]),
                ("apply", [.i32(10), .i32(0), .i32(3)]),  // divide by zero
                ("apply", [.i32(0x8000_0000), .i32(0xffff_ffff), .i32(3)]),  // overflow
                ("apply", [.i32(10), .i32(4), .i32(0)]),  // null element
                ("apply", [.i32(10), .i32(4), .i32(60)]),  // past the end
                ("apply", [.i32(10), .i32(4), .i32(4)]),  // to the host
                ("apply", [.i32(101), .i32(4), .i32(4)]),  // a host error
                ("apply", [.i32(10), .i32(4), .i32(2)]),
                ("wide", [.i64(UInt64(bitPattern: -5)), .f32(Float(1.5).bitPattern), .f64(Double(2.25).bitPattern), .i32(3)]),
                ("count", []), ("count", []),
                ("load", [.i32(61436)]), ("load", [.i32(61440)]), ("load", [.i32(0xffff_fff0)]),
                ("grow", [.i32(0)]),  // out of bounds
                ("grow", [.i32(1)]), ("load", [.i32(65532)]), ("grow", [.i32(9)]),
                ("patch", [.i32(5), .i32(1)]), ("patch", [.i32(5), .i32(2)]), ("patch", [.i32(5), .i32(0)]), ("patch", [.i32(3), .i32(1)]),
                ("down", [.i32(50), .i32(2)]),
                ("again", [.i32(6)]),
                ("down", [.i32(100_000_000), .i32(2)]),  // stack exhaustion
                ("apply", [.i32(10), .i32(4), .i32(2)]),
            ]
            let reference = try Self.instantiate(module, accelerator: nil)
            let instance = try Self.instantiate(module, accelerator: accelerator)
            for (index, (name, arguments)) in calls.enumerated() {
                let expected = Self.reason { try reference.exports[function: name]!(arguments) }
                let actual = Self.reason { try instance.exports[function: name]!(arguments) }
                #expect(actual == expected, "call \(index): \(name)\(arguments)")
            }
            #expect(instance.exports[memory: "memory"]!.data == reference.exports[memory: "memory"]!.data)
            let statistics = try #require(Accelerator.statistics(of: instance))
            #expect(statistics.nativeFunctions == 7)
            #expect(statistics.entries > 0)
            #expect(statistics.calls > 0)
        }

        @Test func hostWritesToTheTableReachNativeCode() throws {
            let accelerator = try Self.accelerator(donors: [Self.module(Self.donor)])
            let instance = try Self.instantiate(Self.module(Self.guest), accelerator: accelerator)
            let apply = try #require(instance.exports[function: "apply"])
            let table = try #require(instance.exports[table: "table"])
            #expect(try apply([.i32(10), .i32(4), .i32(1)]) == [.i32(26)])
            table[1] = .function(nil)
            #expect(throws: Trap.self) { try apply([.i32(10), .i32(4), .i32(1)]) }
        }

        /// A body is shared only if every detail of it agrees.
        /// Function addresses are table indices, and the donor's and the guest's can be on either side of where
        /// constants start to look like addresses.
        @Test func smallFunctionAddressesMatch() throws {
            func module(_ addresses: [Int], flag: Int = 5) throws -> Module {
                try Self.module(
                    """
                    (module
                        (type $unary (func (param i32) (result i32)))
                        (table 400 funcref)
                        (elem (i32.const \(addresses[0])) $a) (elem (i32.const \(addresses[1])) $b) (elem (i32.const \(addresses[2])) $c)
                        (func $a (type $unary) (i32.mul (local.get 0) (i32.const 3)))
                        (func $b (type $unary) (i32.add (local.get 0) (i32.const 11)))
                        (func $c (type $unary) (i32.xor (local.get 0) (i32.const 7)))
                        (func $call (param i32 i32) (result i32) (call_indirect (type $unary) (local.get 0) (local.get 1)))
                        (func (export "run") (param i32) (result i32)
                            (call $call
                                (call $call
                                    (call $call (i32.add (local.get 0) (i32.const \(flag))) (i32.const \(addresses[0])))
                                    (i32.const \(addresses[1])))
                                (i32.const \(addresses[2]))))
                    )
                    """)
            }
            let accelerator = try Self.accelerator(donors: [try module([300, 301, 302])])
            for (guest, interpreted) in [(try module([1, 2, 5]), 0), (try module([9, 320, 3]), 0), (try module([1, 2, 3], flag: 6), 1)] {
                #expect(try accelerator.hasCode(forFunction: 4, in: guest) == (interpreted == 0))
                let expected = try Self.instantiate(guest, accelerator: nil).exports[function: "run"]!([.i32(8)])
                let instance = try Self.instantiate(guest, accelerator: accelerator)
                #expect(try instance.exports[function: "run"]!([.i32(8)]) == expected)
                #expect(try #require(Accelerator.statistics(of: instance)).nativeFunctions == 5 - interpreted)
            }
        }

        @Test func differentBodiesDoNotMatch() throws {
            func text(_ body: String, type: String = "(param i32) (result i32)") -> String {
                "(module (memory 1) (func $f (export \"f\") \(type) \(body)))"
            }
            let accelerator = try Self.accelerator(donors: [Self.module(text("(i32.add (local.get 0) (i32.const 7))"))])
            func native(_ text: String) throws -> Int {
                let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
                let instance = try Self.module(text).instantiate(store: store, accelerator: accelerator)
                _ = try instance.exports[function: "f"]!([.i32(1)])
                return try #require(Accelerator.statistics(of: instance)).nativeFunctions
            }
            #expect(try native(text("(i32.add (local.get 0) (i32.const 7))")) == 1)
            #expect(try native(text("(i32.add (local.get 0) (i32.const 8))")) == 0)
            #expect(try native(text("(i32.sub (local.get 0) (i32.const 7))")) == 0)
            #expect(try native(text("(local i32) (i32.add (local.get 0) (i32.const 7))")) == 0)
            #expect(try native(text("(i32.add (local.get 0) (i32.const 7))", type: "(param i32) (result i32) (local i64)")) == 0)
        }

        /// The interpreter validates a function when it translates it. Native code must not hide errors that would find.
        @Test func invalidGuestsAreStillRejected() throws {
            let accelerator = try Self.accelerator(donors: [
                Self.module("(module (memory 1) (func (export \"f\") (param i32) (result i32) (i32.load (local.get 0))))")
            ])
            // The same body with an alignment of 2**3, and in a module without a memory.
            let body: [UInt8] = [0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x28]
            let head: [UInt8] = [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, 1, 6, 1, 0x60, 1, 0x7f, 1, 0x7f, 3, 2, 1, 0]
            let memory: [UInt8] = [5, 3, 1, 0, 1]
            let export: [UInt8] = [7, 5, 1, 1, 0x66, 0, 0]
            func run(_ bytes: [UInt8]) throws {
                let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
                let instance = try parseWasm(bytes: bytes).instantiate(store: store, accelerator: accelerator)
                _ = try instance.exports[function: "f"]!([.i32(0)])
            }
            try run(head + memory + export + body + [2, 0, 0x0b])
            #expect(throws: (any Error).self) { try run(head + memory + export + body + [3, 0, 0x0b]) }
            #expect(throws: (any Error).self) { try run(head + export + body + [2, 0, 0x0b]) }
        }

        @Test func unsupportedEnginesAndLibrariesAreRejected() throws {
            let accelerator = try Self.accelerator(donors: [Self.module(Self.donor)])
            var configuration = EngineConfiguration(threadingModel: .direct)
            configuration.fuelMetering = true
            let store = Store(engine: Engine(configuration: configuration))
            let instance = try Self.module("(module (memory 1) (func (export \"f\") (result i32) (i32.const 1)))")
                .instantiate(store: store, accelerator: accelerator)
            #expect(Accelerator.statistics(of: instance) == nil)

            #expect(throws: (any Error).self) { try Accelerator(path: "/nonexistent/accelerator.so") }
            #expect(throws: (any Error).self) { try Accelerator(path: "libm.so.6") }
        }

        // MARK: Specification tests

        private static let suite = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path: "Vendor/testsuite")

        /// Runs the specification tests with every function the accelerator supports compiled.
        @Test(.enabled(if: FileManager.default.fileExists(atPath: suite.path)))
        func specificationTests() throws {
            let tests = try SpectestDiscovery(path: [Self.suite.path]).discover()
            var configuration = EngineConfiguration()
            configuration.threadingModel = .direct
            let reporter = NullSpectestProgressReporter()

            let directory = Self.directory.appending(path: "spec")
            defer { try? FileManager.default.removeItem(at: directory) }
            var builder = try AcceleratorBuilder(directory: directory)
            var runner = try SpectestRunner(configuration: configuration)
            runner.instantiate = { module, store, imports in
                let instance = try module.instantiate(store: store, imports: imports)
                // Donors have to be valid, and the suite has modules that are not.
                let isValid = (try? instance.handle.withValue { try $0.compileAllFunctions(store: store) }) != nil
                if isValid { _ = try? builder.add(module) }
                return instance
            }
            let expected = tests.map { try? runner.evaluate(test: $0, reporter: reporter) }
            let library = directory.appending(path: "library.so").path
            try builder.finish(output: library, flags: ["-O1"])

            let accelerator = try Accelerator(path: library)
            var instances: [Instance] = []
            var nativeFunctions = 0
            runner.instantiate = { module, store, imports in
                let instance = try module.instantiate(store: store, imports: imports, accelerator: accelerator)
                instances.append(instance)
                return instance
            }
            for (test, expected) in zip(tests, expected) {
                let actual = try? runner.evaluate(test: test, reporter: reporter)
                let difference = Set(actual?.failures.map(\.reason) ?? []).subtracting(expected?.failures.map(\.reason) ?? []).prefix(5)
                #expect(actual?.passed == expected?.passed, "\(test): \(difference)")
                #expect(actual?.failed == expected?.failed, "\(test): \(difference)")
                for instance in instances { nativeFunctions += Accelerator.statistics(of: instance)?.nativeFunctions ?? 0 }
                instances = []
            }
            print("ran \(nativeFunctions) functions natively")
            #expect(nativeFunctions > 2000)
        }
    }
#endif
