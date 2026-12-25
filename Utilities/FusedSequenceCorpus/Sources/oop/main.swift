// Classes, protocols, generics, closures, optionals and errors.
protocol Animal: AnyObject { var name: String { get }; var legs: Int { get }; func speak() -> String }
class Base: Animal { let name: String; var legs: Int { 4 }; init(name: String) { self.name = name }; func speak() -> String { "..." }
    func describe() -> String { "\(name) (\(legs) legs) says \(speak())" } }
final class Dog: Base { override func speak() -> String { "woof" } }
final class Bird: Base { override var legs: Int { 2 }; override func speak() -> String { "tweet" }; var altitude = 0; func fly(_ by: Int) { altitude += by } }
class Cat: Base { var lives = 9; override func speak() -> String { lives > 3 ? "meow" : "hiss" } }
final class Lion: Cat { override func speak() -> String { "roar" + super.speak() } }

protocol Container { associatedtype Element; var count: Int { get }; mutating func add(_ e: Element); subscript(i: Int) -> Element { get } }
struct Stack<T>: Container { var items: [T] = []; var count: Int { items.count }; mutating func add(_ e: T) { items.append(e) }; subscript(i: Int) -> T { items[i] }; mutating func pop() -> T? { items.popLast() } }
struct Ring<T>: Container { var items: [T?]; var head = 0; var count = 0
    init(capacity: Int) { items = Array(repeating: nil, count: capacity) }
    mutating func add(_ e: T) { items[(head + count) % items.count] = e; if count < items.count { count += 1 } else { head = (head + 1) % items.count } }
    subscript(i: Int) -> T { items[(head + i) % items.count]! } }
func sum<C: Container>(_ c: C, _ f: (C.Element) -> Int) -> Int { var s = 0; for i in 0..<c.count { s &+= f(c[i]) }; return s }
func fill<C: Container>(_ c: inout C, _ n: Int, _ make: (Int) -> C.Element) { for i in 0..<n { c.add(make(i)) } }

protocol Shape { func area() -> Double; func perimeter() -> Double }
struct Circle: Shape { var r: Double; func area() -> Double { 3.141592653589793 * r * r }; func perimeter() -> Double { 2 * 3.141592653589793 * r } }
struct Square: Shape { var s: Double; func area() -> Double { s * s }; func perimeter() -> Double { 4 * s } }
struct Triangle: Shape { var a, b, c: Double; func perimeter() -> Double { a + b + c }
    func area() -> Double { let p = perimeter() / 2; return (p * (p - a) * (p - b) * (p - c)).squareRoot() } }

enum BankError: Error, Equatable { case insufficient(needed: Int), frozen, unknown(String) }
final class Account { let id: String; private(set) var balance: Int; var frozen = false; var history: [(String, Int)] = []
    weak var owner: Owner?
    init(id: String, balance: Int) { self.id = id; self.balance = balance }
    func withdraw(_ n: Int) throws { guard !frozen else { throw BankError.frozen }; guard balance >= n else { throw BankError.insufficient(needed: n - balance) }; balance -= n; history.append(("w", n)) }
    func deposit(_ n: Int) { balance += n; history.append(("d", n)) } }
final class Owner { let name: String; var accounts: [Account] = []; init(name: String) { self.name = name }
    var worth: Int { accounts.reduce(0) { $0 + $1.balance } } }
func transfer(_ a: Account, _ b: Account, _ n: Int) throws { try a.withdraw(n); defer { b.history.append(("t", n)) }; b.deposit(n) }

final class Observable<T> { private var observers: [(T) -> Void] = []; var value: T { didSet { for o in observers { o(value) } } }
    init(_ v: T) { value = v }; func observe(_ f: @escaping (T) -> Void) { observers.append(f) } }
func compose<A, B, C>(_ f: @escaping (A) -> B, _ g: @escaping (B) -> C) -> (A) -> C { { g(f($0)) } }
func memoize<K: Hashable, V>(_ f: @escaping (K) -> V) -> (K) -> V { var cache: [K: V] = [:]; return { k in if let v = cache[k] { return v }; let v = f(k); cache[k] = v; return v } }
struct Matrix2 { var a, b, c, d: Int; static func * (x: Matrix2, y: Matrix2) -> Matrix2 { Matrix2(a: x.a &* y.a &+ x.b &* y.c, b: x.a &* y.b &+ x.b &* y.d, c: x.c &* y.a &+ x.d &* y.c, d: x.c &* y.b &+ x.d &* y.d) } }
func power<T>(_ x: T, _ n: Int, _ one: T, _ mul: (T, T) -> T) -> T { var r = one, b = x, n = n; while n > 0 { if n & 1 == 1 { r = mul(r, b) }; b = mul(b, b); n >>= 1 }; return r }
final class ListNode<T> { var value: T; var next: ListNode?; init(_ v: T, _ n: ListNode?) { value = v; next = n } }
func reversed<T>(_ l: ListNode<T>?) -> ListNode<T>? { var prev: ListNode<T>?; var cur = l; while let c = cur { cur = c.next; c.next = prev; prev = c }; return prev }

var seed: UInt64 = 0x1234567887654321
func rnd() -> Int { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return Int(truncatingIfNeeded: seed >> 36) }
var total = 0
for round in 0..<10 {
    var zoo: [Base] = []
    for i in 0..<600 { switch rnd() % 4 { case 0: zoo.append(Dog(name: "d\(i)")); case 1: zoo.append(Bird(name: "b\(i)")); case 2: zoo.append(Cat(name: "c\(i)")); default: zoo.append(Lion(name: "l\(i)")) } }
    var noise = 0
    for animal in zoo { noise += animal.legs; noise += animal.speak().count }
    total &+= noise
    for case let bird as Bird in zoo { bird.fly(rnd() % 10) }
    let altitudes: [Int] = zoo.compactMap { ($0 as? Bird)?.altitude }
    total &+= altitudes.reduce(0, +)
    total &+= zoo.filter { $0 is Cat }.count
    let animals: [any Animal] = zoo
    let nameLengths: [Int] = animals.prefix(50).map { $0.name.count }
    total &+= nameLengths.reduce(0, +)
    total &+= zoo[rnd() % zoo.count].describe().count
    var stack = Stack<Int>(); fill(&stack, 500) { $0 &* 3 }; var ring = Ring<String>(capacity: 32); fill(&ring, 100) { "r\($0)" }
    total &+= sum(stack) { $0 }
    total &+= sum(ring) { $0.count }
    total &+= stack.pop() ?? 0
    var shapes: [any Shape] = []
    for i in 0..<300 {
        if i % 3 == 0 { shapes.append(Circle(r: Double(i % 9 + 1))) } else if i % 3 == 1 { shapes.append(Square(s: Double(i % 5 + 1))) } else { shapes.append(Triangle(a: 3, b: 4, c: 5)) }
    }
    var areas = 0.0
    for shape in shapes { areas += shape.area(); areas -= shape.perimeter() }
    total &+= Int(areas)
    let owner = Owner(name: "o\(round)"); for i in 0..<20 { let a = Account(id: "a\(i)", balance: rnd() % 1000); a.owner = owner; owner.accounts.append(a) }
    owner.accounts[3].frozen = true; var failures = 0
    for _ in 0..<800 { let a = owner.accounts[rnd() % 20], b = owner.accounts[rnd() % 20]
        do { try transfer(a, b, rnd() % 400) } catch BankError.insufficient(let needed) { failures += needed & 1 } catch BankError.frozen { failures += 2 } catch { failures += 100 } }
    total &+= owner.worth + failures
    for account in owner.accounts { total &+= account.history.count }
    total &+= owner.accounts[0].owner?.name.count ?? 0
    let observed = Observable(0); var seen = 0; observed.observe { seen &+= $0 }; observed.observe { [round] in seen ^= $0 &+ round }
    for i in 0..<500 { observed.value = i }
    total &+= seen
    let f: (Int) -> String = compose({ (x: Int) -> Int in x &* 2 }, { (y: Int) -> String in String(y) })
    let g: (Int) -> Int = compose(f, { (s: String) -> Int in s.count })
    let slow = memoize { (n: Int) -> Int in (0..<(n % 50)).reduce(0, +) }
    for i in 0..<2000 { total &+= g(i); total &+= slow(i % 100) }
    total &+= power(Matrix2(a: 1, b: 1, c: 1, d: 0), 60 + round, Matrix2(a: 1, b: 0, c: 0, d: 1), *).b & 0xffff
    var list: ListNode<Int>?; for i in 0..<1000 { list = ListNode(i, list) }; list = reversed(list)
    var n = 0, node = list; while let c = node { n &+= c.value; node = c.next }; total &+= n
    let optional: [Int?] = (0..<1000).map { $0 % 7 == 0 ? nil : $0 }
    for o in optional { total &+= o ?? -1 }
    total &+= optional.compactMap { $0 }.count
    if optional.contains(where: { $0 == nil }) { total &+= 1 }
    var lookup: [String: Int] = [:]
    for i in 0..<500 { lookup[String(i % 37)] = max(lookup[String(i % 37)] ?? 0, i) }
    total &+= lookup.count
    total &+= lookup["5"] ?? 0
}
print(total)
