// Numeric kernels: integer and floating-point loops over arrays.
func sieve(_ n: Int) -> Int {
    var composite = [Bool](repeating: false, count: n + 1); var count = 0
    for i in 2...n where !composite[i] { count += 1; if i > 30000 { continue }; var j = i * i; while j <= n { composite[j] = true; j += i } }
    return count
}
func fnv1a(_ bytes: [UInt8]) -> UInt64 { var h: UInt64 = 0xcbf29ce484222325; for b in bytes { h = (h ^ UInt64(b)) &* 0x100000001b3 }; return h }
func crc32(_ bytes: [UInt8], _ table: [UInt32]) -> UInt32 { var c: UInt32 = ~0; for b in bytes { c = table[Int((c ^ UInt32(b)) & 0xff)] ^ (c >> 8) }; return ~c }
func matmul(_ a: [Double], _ b: [Double], _ n: Int) -> [Double] {
    var c = [Double](repeating: 0, count: n * n)
    for i in 0..<n { for k in 0..<n { let x = a[i * n + k]; for j in 0..<n { c[i * n + j] += x * b[k * n + j] } } }
    return c
}
func gcd(_ a: Int, _ b: Int) -> Int { var a = a, b = b; while b != 0 { (a, b) = (b, a % b) }; return a }
func collatz(_ n: Int) -> Int { var n = n, steps = 0; while n != 1 { n = n % 2 == 0 ? n / 2 : 3 * n + 1; steps += 1 }; return steps }
func isqrt(_ n: UInt64) -> UInt64 { var x = n, y = (x + 1) / 2; while y < x { x = y; y = (x + n / x) / 2 }; return x }
struct Vec3 { var x, y, z: Double
    static func + (a: Vec3, b: Vec3) -> Vec3 { Vec3(x: a.x + b.x, y: a.y + b.y, z: a.z + b.z) }
    static func * (a: Vec3, s: Double) -> Vec3 { Vec3(x: a.x * s, y: a.y * s, z: a.z * s) }
    var length: Double { (x * x + y * y + z * z).squareRoot() } }
struct BigUInt { var limbs: [UInt32] = [1]
    mutating func multiply(by m: UInt32) { var carry: UInt64 = 0; for i in limbs.indices { let v = UInt64(limbs[i]) * UInt64(m) + carry; limbs[i] = UInt32(truncatingIfNeeded: v); carry = v >> 32 }; if carry > 0 { limbs.append(UInt32(carry)) } }
    var bitCount: Int { limbs.reduce(0) { $0 + $1.nonzeroBitCount } } }

var table = [UInt32](repeating: 0, count: 256)
for i in 0..<256 { var c = UInt32(i); for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }; table[i] = c }
var seed: UInt64 = 0x9E3779B97F4A7C15
func rnd() -> UInt64 { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return seed }
var total: UInt64 = 0
for round in 0..<6 {
    total &+= UInt64(sieve(60000 + round))
    let bytes = (0..<20000).map { _ in UInt8(truncatingIfNeeded: rnd()) }
    total &+= fnv1a(bytes) & 0xffff; total &+= UInt64(crc32(bytes, table) & 0xffff)
    let n = 28
    let a: [Double] = (0..<(n * n)).map { Double($0 % 13) / 3 }
    let b: [Double] = (0..<(n * n)).map { Double($0 % 7) - 2.5 }
    total &+= UInt64(abs(matmul(a, b, n).reduce(0, +)))
    var gcds = 0
    for i in 1..<1500 { gcds += gcd(i * 7919, 360360 + round) }
    total &+= UInt64(gcds)
    total &+= UInt64((1..<400).map(collatz).max()!)
    for i in 0..<2000 { total &+= isqrt(rnd() >> 20) & 0xff; total &+= UInt64(i & 1) }
    var bodies: [(Vec3, Vec3)] = []
    for i in 0..<60 { bodies.append((Vec3(x: Double(i), y: Double(i * 2 % 7), z: 1), Vec3(x: 0.5, y: -0.25, z: Double(i % 3)))) }
    for _ in 0..<40 { for i in bodies.indices { bodies[i].0 = bodies[i].0 + bodies[i].1 * 0.01; if bodies[i].0.length > 50 { bodies[i].1 = bodies[i].1 * -1 } } }
    var lengths = 0.0
    for b in bodies { lengths += b.0.length }
    total &+= UInt64(lengths)
    var big = BigUInt(); for i in 1...120 { big.multiply(by: UInt32(i)) }; total &+= UInt64(big.bitCount)
    var hist = [Int](repeating: 0, count: 64); for _ in 0..<20000 { hist[Int(rnd() % 64)] += 1 }
    total &+= UInt64(hist.max()! - hist.min()!)
    var bits: UInt64 = 0
    for _ in 0..<5000 {
        let v = rnd()
        let counted = v.leadingZeroBitCount + v.trailingZeroBitCount + (v &>> 7).nonzeroBitCount
        bits &+= UInt64(counted) ^ (v.byteSwapped & 0xf)
    }
    total &+= bits & 0xffff
    let floats = (0..<4000).map { Double($0) * 0.37 }
    var roots = 0.0
    for f in floats { roots += (f * f + 1).squareRoot().rounded() }
    total &+= UInt64(roots) & 0xffff
    total &+= UInt64(floats.filter { $0.truncatingRemainder(dividingBy: 3) < 1 }.count)
    var i16s: [Int16] = []
    for i in 0..<3000 { i16s.append(Int16(truncatingIfNeeded: i &* 7919)) }
    i16s.sort(); total &+= UInt64(UInt16(bitPattern: i16s[1500]))
}
print(total)
