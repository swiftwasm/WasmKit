// Collections and generic algorithms.
var seed: UInt64 = 88172645463325252
func rnd() -> Int { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return Int(truncatingIfNeeded: seed >> 34) }

struct Point: Hashable, Comparable { var x: Int, y: Int; static func < (a: Point, b: Point) -> Bool { (a.x, a.y) < (b.x, b.y) } }
struct Employee { var name: String; var age: Int; var dept: String; var salary: Double; var tags: Set<String> }

struct Heap<T: Comparable> {
    var items: [T] = []
    mutating func push(_ x: T) {
        items.append(x); var i = items.count - 1
        while i > 0 { let p = (i - 1) / 2; if items[p] <= items[i] { break }; items.swapAt(p, i); i = p }
    }
    mutating func pop() -> T? {
        guard !items.isEmpty else { return nil }
        items.swapAt(0, items.count - 1); let top = items.removeLast(); var i = 0
        while true {
            let l = 2 * i + 1, r = l + 1; var m = i
            if l < items.count, items[l] < items[m] { m = l }
            if r < items.count, items[r] < items[m] { m = r }
            if m == i { break }
            items.swapAt(m, i); i = m
        }
        return top
    }
}

struct LRU<K: Hashable, V> {
    var capacity: Int; var order: [K] = []; var store: [K: V] = [:]
    mutating func get(_ k: K) -> V? {
        guard let v = store[k] else { return nil }
        if let i = order.firstIndex(of: k) { order.remove(at: i); order.append(k) }
        return v
    }
    mutating func put(_ k: K, _ v: V) {
        if store.updateValue(v, forKey: k) == nil { order.append(k); if order.count > capacity { store[order.removeFirst()] = nil } }
    }
}

func mergeSort<T: Comparable>(_ a: [T]) -> [T] {
    guard a.count > 1 else { return a }
    let l = mergeSort(Array(a[..<(a.count / 2)])), r = mergeSort(Array(a[(a.count / 2)...]))
    var out: [T] = []; out.reserveCapacity(a.count); var i = 0, j = 0
    while i < l.count, j < r.count { if l[i] <= r[j] { out.append(l[i]); i += 1 } else { out.append(r[j]); j += 1 } }
    out.append(contentsOf: l[i...]); out.append(contentsOf: r[j...])
    return out
}

func bfs(_ grid: [[Bool]], from: Point, to: Point) -> Int? {
    var seen: Set<Point> = [from]; var queue = [from]; var head = 0; var dist: [Point: Int] = [from: 0]
    while head < queue.count {
        let p = queue[head]; head += 1
        if p == to { return dist[p] }
        for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
            let q = Point(x: p.x + dx, y: p.y + dy)
            guard q.y >= 0, q.y < grid.count, q.x >= 0, q.x < grid[q.y].count, !grid[q.y][q.x], seen.insert(q).inserted else { continue }
            dist[q] = dist[p]! + 1; queue.append(q)
        }
    }
    return nil
}

let depts = ["eng", "ops", "sales", "legal", "design"], allTags = ["a", "b", "c", "d", "e", "f"]
var total = 0
for round in 0..<10 {
    var people: [Employee] = []
    for i in 0..<400 {
        var tags = Set<String>()
        for _ in 0..<(rnd() % 4) { tags.insert(allTags[rnd() % allTags.count]) }
        let name = "p\(i)_\(rnd() % 97)"
        people.append(Employee(name: name, age: 20 + rnd() % 45, dept: depts[rnd() % depts.count], salary: Double(30000 + rnd() % 90000), tags: tags))
    }
    let byDept = Dictionary(grouping: people, by: \.dept)
    for key in byDept.keys.sorted() {
        let group = byDept[key]!
        var salaries = 0.0
        for e in group { salaries += e.salary }
        total &+= group.count
        total &+= Int(salaries / Double(group.count))
        total &+= group.map(\.age).max() ?? 0
    }
    let senior = people.lazy.filter { $0.age > 50 }.map(\.name).sorted()
    total &+= senior.count
    total &+= senior.first?.count ?? 0
    let tagCounts = people.flatMap(\.tags).reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
    total &+= tagCounts.values.reduce(0, +)
    let ranked = people.sorted { (a: Employee, b: Employee) -> Bool in
        if a.dept != b.dept { return a.dept < b.dept }
        if a.salary != b.salary { return a.salary > b.salary }
        return a.name < b.name
    }
    for e in ranked.prefix(3) { total &+= e.age }

    var heap = Heap<Int>(); for _ in 0..<1500 { heap.push(rnd() % 100000) }
    var last = -1; var ordered = true; while let x = heap.pop() { if x < last { ordered = false }; last = x }
    total &+= ordered ? last : -1

    var cache = LRU<Int, String>(capacity: 64); var hits = 0
    for _ in 0..<2000 { let k = rnd() % 200; if cache.get(k) != nil { hits += 1 } else { cache.put(k, String(k)) } }
    total &+= hits

    let values = (0..<2500).map { _ in rnd() % 50000 }
    let sorted = mergeSort(values); total &+= sorted[sorted.count / 2]
    let points = (0..<800).map { _ in Point(x: rnd() % 64, y: rnd() % 64) }
    let unique = Set(points)
    total &+= unique.count
    total &+= unique.min()?.x ?? 0
    total &+= points.sorted().last?.y ?? 0
    total &+= zip(values, values.dropFirst()).filter { $0 < $1 }.count
    total &+= values.indices.filter { values[$0] % 3 == 0 }.count
    total &+= values.firstIndex(of: sorted.last!) ?? 0
    var deque = ArraySlice(values); var acc = 0
    while deque.count > 1 { acc &+= deque.removeFirst() &- deque.removeLast() }
    total &+= acc & 0xffff
    var matrix: [[Bool]] = []
    for r in 0..<24 { var row: [Bool] = []; for c in 0..<24 { row.append((r * 31 + c * 17 + round) % 11 == 0) }; matrix.append(row) }
    total &+= bfs(matrix, from: Point(x: 1, y: 0), to: Point(x: 22, y: 23)) ?? -1
    let strings = values.prefix(600).map { "k\($0 % 300)" }
    var index: [String: [Int]] = [:]
    for (i, s) in strings.enumerated() { index[s, default: []].append(i) }
    total &+= index.values.map(\.count).max()!
    total &+= index.count
    let a = Set(values.prefix(1000)), b = Set(values.suffix(1000))
    total &+= a.intersection(b).count
    total &+= a.union(b).count
    total &+= a.symmetricDifference(b).count
    if a.isSubset(of: b) { total &+= 1 }
    var strided = 0
    for i in stride(from: 0, to: values.count, by: 7) { strided &+= values[i] }
    total &+= strided & 0xfff
    var chunks: [[Int]] = []; var it = values.makeIterator(); var chunk: [Int] = []
    while let v = it.next() { chunk.append(v); if chunk.count == 16 { chunks.append(chunk); chunk.removeAll(keepingCapacity: true) } }
    var maxima = 0
    for c in chunks { maxima &+= c.max()! }
    total &+= maxima & 0xfff
}
print(total)
