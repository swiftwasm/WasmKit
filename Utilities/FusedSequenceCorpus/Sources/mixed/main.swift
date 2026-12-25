// A general Swift workload unrelated to macros: strings, collections, classes,
// existentials, enums and closures.
struct Token { enum Kind { case word, number, space, other }; var kind: Kind; var text: String }
func tokenize(_ s: String) -> [Token] {
    var out: [Token] = []; var i = s.startIndex
    func kind(_ c: Character) -> Token.Kind { c.isLetter ? .word : c.isNumber ? .number : c.isWhitespace ? .space : .other }
    while i < s.endIndex {
        let k = kind(s[i]); var j = s.index(after: i)
        while j < s.endIndex, kind(s[j]) == k { j = s.index(after: j) }
        out.append(Token(kind: k, text: String(s[i..<j]))); i = j
    }
    return out
}
protocol Shape { var area: Double { get }; func scaled(_ f: Double) -> any Shape }
struct Circle: Shape { var r: Double; var area: Double { 3.14159 * r * r }; func scaled(_ f: Double) -> any Shape { Circle(r: r * f) } }
struct Rect: Shape { var w, h: Double; var area: Double { w * h }; func scaled(_ f: Double) -> any Shape { Rect(w: w * f, h: h * f) } }
final class Node { var key: Int; var left: Node?; var right: Node?; init(_ k: Int) { key = k } }
func insert(_ n: Node?, _ k: Int) -> Node { guard let n else { return Node(k) }; if k < n.key { n.left = insert(n.left, k) } else { n.right = insert(n.right, k) }; return n }
func sum(_ n: Node?) -> Int { n.map { $0.key + sum($0.left) + sum($0.right) } ?? 0 }
indirect enum Expr { case num(Int), add(Expr, Expr), mul(Expr, Expr), neg(Expr) }
func build(_ d: Int) -> Expr { d == 0 ? .num(d + 3) : d % 3 == 0 ? .neg(build(d - 1)) : d % 2 == 0 ? .add(build(d - 1), build(d - 2)) : .mul(build(d - 1), .num(d)) }
func eval(_ e: Expr) -> Int { switch e { case .num(let n): n; case .add(let a, let b): eval(a) &+ eval(b); case .mul(let a, let b): eval(a) &* eval(b); case .neg(let a): 0 &- eval(a) } }
var seed: UInt64 = 88172645463325252
func rnd() -> Int { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return Int(truncatingIfNeeded: seed >> 34) }
let text = String(repeating: "The quick brown fox jumps over 13 lazy dogs, naïve café 42 times. ", count: 30)
var total = 0
for round in 0..<20 {
    var counts: [String: Int] = [:]
    for t in tokenize(text) where t.kind == .word { counts[t.text.lowercased(), default: 0] += 1 }
    total &+= counts.sorted { ($0.value, $0.key) > ($1.value, $1.key) }.map { "\($0.key)=\($0.value)" }.joined(separator: ",").utf8.count
    var shapes: [any Shape] = []; for i in 0..<500 { shapes.append(i % 2 == 0 ? Circle(r: Double(i)) : Rect(w: Double(i), h: 2)) }
    total &+= Int(shapes.map { $0.scaled(1.5) }.filter { $0.area > 100 }.reduce(0) { $0 + $1.area })
    var root: Node?; for _ in 0..<1500 { root = insert(root, rnd() & 0xffff) }; total &+= sum(root)
    total &+= eval(build(18 + round % 3))
    var a = (0..<3000).map { _ in rnd() }; a.sort(); total &+= a[1000]; let s = Set(a.map { $0 % 1000 }); total &+= s.count
}
print(total)
