#if os(Linux) && (arch(x86_64) || arch(arm64)) && !hasFeature(Embedded)
    /// Which functions of a donor module ran while it handled training requests.
    package struct AcceleratorProfile: Codable {
        package struct Function: Codable {
            /// The function's accelerator key.
            package var key: [UInt64]
            /// The size of the function's body in the donor, in bytes.
            package var size: Int
            /// How many requests of each role ran the function when a new instance handled them, startup included.
            package var requests: [Int]
            /// The nanoseconds the interpreter spent in the function for each role, without its callees.
            package var time: [UInt64]

            package init(key: [UInt64], size: Int, requests: [Int], time: [UInt64]) {
                self.key = key
                self.size = size
                self.requests = requests
                self.time = time
            }
        }

        package struct Role: Codable, Equatable {
            /// The macro role the requests were for, such as `member`.
            package var name: String
            package var requests: Int

            package init(name: String, requests: Int) {
                self.name = name
                self.requests = requests
            }
        }

        package var roles: [Role]
        package var functions: [Function]

        package init(roles: [Role], functions: [Function]) {
            self.roles = roles
            self.functions = functions
        }
    }

    /// The functions worth having in a library of limited size.
    ///
    /// Two things make native code for a function worthwhile. The obvious one is the time spent in it. The
    /// other is that the interpreter translates a function before it first runs, which makes up most of a
    /// plugin's first expansion. That needs coverage of what nearly every first expansion runs, however briefly,
    /// so part of the limit is set aside for it.
    ///
    /// Every macro role counts the same in both, no matter how many of the requests were for it.
    package struct AcceleratorSelection {
        /// Native bytes per byte of Wasm, measured over the functions of the macro plugin donors on x86-64.
        static let nativeBytesPerByte = 2.4
        /// What an index entry and alignment add to a function.
        static let nativeBytesPerFunction = 48.0
        /// The part of the limit that goes to the functions with the most time per byte.
        static let timeShare = 0.6

        private let keys: Set<[UInt64]>

        package var count: Int { keys.count }

        package func contains(_ key: (UInt64, UInt64)) -> Bool { keys.contains([key.0, key.1]) }

        /// - Parameter nativeSizeLimit: The size of the library to aim for in bytes. `nil` keeps every function that ran.
        package init(_ profiles: [AcceleratorProfile], nativeSizeLimit: Int?) {
            // A plugin resembles one donor, so what counts is the donor a function matters to most. Adding
            // donors up would prefer the functions that happen to be the same in many toolchains.
            struct Candidate {
                var key: [UInt64]
                var size: Double
                var frequency = 0.0
                var time = 0.0
                var timePerByte: Double { time / size }
            }
            var candidates: [[UInt64]: Candidate] = [:]
            for profile in profiles {
                let roles = profile.roles.indices.filter { profile.roles[$0].requests > 0 }
                let totals = roles.map { role in Double(max(profile.functions.reduce(0) { $0 + $1.time[role] }, 1)) }
                for function in profile.functions {
                    var frequency = 0.0
                    var time = 0.0
                    for (role, total) in zip(roles, totals) {
                        frequency += Double(function.requests[role]) / Double(profile.roles[role].requests)
                        time += Double(function.time[role]) / total
                    }
                    let size = Double(function.size) * Self.nativeBytesPerByte + Self.nativeBytesPerFunction
                    var candidate = candidates[function.key] ?? Candidate(key: function.key, size: size)
                    candidate.frequency = max(candidate.frequency, frequency / Double(max(roles.count, 1)))
                    candidate.time = max(candidate.time, time / Double(max(roles.count, 1)))
                    candidates[function.key] = candidate
                }
            }
            guard let nativeSizeLimit else {
                keys = Set(candidates.keys)
                return
            }

            var keys: Set<[UInt64]> = []
            var size = 0.0
            func fill(to limit: Double, _ order: (Candidate, Candidate) -> Bool) {
                for candidate in candidates.values.sorted(by: order) where !keys.contains(candidate.key) {
                    guard size + candidate.size <= limit else { break }
                    size += candidate.size
                    keys.insert(candidate.key)
                }
            }
            // The key breaks ties to make the result reproducible.
            fill(to: Double(nativeSizeLimit) * Self.timeShare) {
                ($0.timePerByte, $0.key[0]) > ($1.timePerByte, $1.key[0])
            }
            fill(to: Double(nativeSizeLimit)) {
                ($0.frequency, $0.timePerByte, $0.key[0]) > ($1.frequency, $1.timePerByte, $1.key[0])
            }
            self.keys = keys
        }
    }
#endif
