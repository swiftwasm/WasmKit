// JSON: a hand-written parser and serializer, and Foundation's coders.
import Foundation

indirect enum JSON: Equatable {
    case null, bool(Bool), number(Double), string(String), array([JSON]), object([(String, JSON)])
    static func == (a: JSON, b: JSON) -> Bool {
        switch (a, b) {
        case (.null, .null): return true
        case (.bool(let x), .bool(let y)): return x == y
        case (.number(let x), .number(let y)): return x == y
        case (.string(let x), .string(let y)): return x == y
        case (.array(let x), .array(let y)): return x == y
        case (.object(let x), .object(let y)): return x.count == y.count && zip(x, y).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        default: return false
        }
    }
}
struct ParseError: Error { var offset: Int; var message: String }

struct Parser {
    let bytes: [UInt8]; var i = 0
    init(_ s: String) { bytes = Array(s.utf8) }
    mutating func skipSpace() { while i < bytes.count, bytes[i] == 0x20 || bytes[i] == 0x0a || bytes[i] == 0x09 || bytes[i] == 0x0d { i += 1 } }
    mutating func expect(_ c: UInt8) throws { guard i < bytes.count, bytes[i] == c else { throw ParseError(offset: i, message: "expected \(UnicodeScalar(c))") }; i += 1 }
    mutating func value() throws -> JSON {
        skipSpace()
        guard i < bytes.count else { throw ParseError(offset: i, message: "eof") }
        switch bytes[i] {
        case UInt8(ascii: "{"):
            i += 1; var members: [(String, JSON)] = []; skipSpace()
            if bytes[i] == UInt8(ascii: "}") { i += 1; return .object(members) }
            while true {
                skipSpace(); let key = try string(); skipSpace(); try expect(UInt8(ascii: ":"))
                members.append((key, try value())); skipSpace()
                if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                try expect(UInt8(ascii: "}")); return .object(members)
            }
        case UInt8(ascii: "["):
            i += 1; var items: [JSON] = []; skipSpace()
            if bytes[i] == UInt8(ascii: "]") { i += 1; return .array(items) }
            while true {
                items.append(try value()); skipSpace()
                if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                try expect(UInt8(ascii: "]")); return .array(items)
            }
        case UInt8(ascii: "\""): return .string(try string())
        case UInt8(ascii: "t"): i += 4; return .bool(true)
        case UInt8(ascii: "f"): i += 5; return .bool(false)
        case UInt8(ascii: "n"): i += 4; return .null
        default: return .number(try number())
        }
    }
    mutating func string() throws -> String {
        try expect(UInt8(ascii: "\"")); var out: [UInt8] = []
        while i < bytes.count {
            let c = bytes[i]; i += 1
            if c == UInt8(ascii: "\"") { return String(decoding: out, as: UTF8.self) }
            if c == UInt8(ascii: "\\") {
                let e = bytes[i]; i += 1
                switch e {
                case UInt8(ascii: "n"): out.append(0x0a)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "u"):
                    var v: UInt32 = 0
                    for _ in 0..<4 { let h = bytes[i]; i += 1; v = v << 4 | UInt32(h <= 57 ? h - 48 : (h | 0x20) - 87) }
                    out.append(contentsOf: String(UnicodeScalar(v) ?? "?").utf8)
                default: out.append(e)
                }
            } else { out.append(c) }
        }
        throw ParseError(offset: i, message: "unterminated string")
    }
    mutating func number() throws -> Double {
        let start = i
        while i < bytes.count, (bytes[i] >= 48 && bytes[i] <= 57) || bytes[i] == 45 || bytes[i] == 43 || bytes[i] == 46 || bytes[i] | 0x20 == 101 { i += 1 }
        guard let d = Double(String(decoding: bytes[start..<i], as: UTF8.self)) else { throw ParseError(offset: start, message: "bad number") }
        return d
    }
}

func serialize(_ j: JSON, into out: inout String, indent: Int) {
    switch j {
    case .null: out += "null"
    case .bool(let b): out += b ? "true" : "false"
    case .number(let d): if d == d.rounded(), abs(d) < 1e15 { out += String(Int(d)) } else { out += String(d) }
    case .string(let s):
        out += "\""
        for u in s.unicodeScalars {
            switch u { case "\"": out += "\\\""; case "\\": out += "\\\\"; case "\n": out += "\\n"; case "\t": out += "\\t"; default: out.unicodeScalars.append(u) }
        }
        out += "\""
    case .array(let items):
        out += "["
        for (n, item) in items.enumerated() { if n > 0 { out += "," }; serialize(item, into: &out, indent: indent + 1) }
        out += "]"
    case .object(let members):
        out += "{"
        for (n, (k, v)) in members.enumerated() {
            if n > 0 { out += "," }
            out += "\n" + String(repeating: " ", count: indent + 1); serialize(.string(k), into: &out, indent: 0); out += ": "; serialize(v, into: &out, indent: indent + 1)
        }
        out += "\n" + String(repeating: " ", count: indent) + "}"
    }
}

func depth(_ j: JSON) -> Int {
    switch j {
    case .array(let a): return 1 + (a.map(depth).max() ?? 0)
    case .object(let o): return 1 + (o.map { depth($0.1) }.max() ?? 0)
    default: return 0
    }
}

struct Address: Codable, Equatable { var street: String; var city: String; var zip: Int? }
struct Order: Codable, Equatable { var id: Int; var items: [String]; var total: Double; var paid: Bool; var notes: [String: String] }
struct Customer: Codable, Equatable { var name: String; var email: String?; var address: Address; var orders: [Order]; var kind: Kind
    enum Kind: String, Codable { case person, company, other } }

var seed: UInt64 = 0xDEADBEEFCAFEF00D
func rnd() -> Int { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return Int(truncatingIfNeeded: seed >> 35) }
func make(_ d: Int) -> JSON {
    let choice = d <= 0 ? rnd() % 4 : rnd() % 7
    switch choice {
    case 0: return .null
    case 1: return .bool(rnd() % 2 == 0)
    case 2:
        if rnd() % 3 == 0 { return .number(Double(rnd() % 1000) / 8) }
        return .number(Double(rnd() % 100000))
    case 3:
        var s = "s\(rnd() % 1000)"
        if rnd() % 5 == 0 { s += "\n\"q\"" }
        return .string(s + "é")
    case 4, 5:
        var items: [JSON] = []
        for _ in 0..<(rnd() % 6) { items.append(make(d - 1)) }
        return .array(items)
    default:
        var members: [(String, JSON)] = []
        for k in 0..<(rnd() % 6) { members.append(("k\(k)", make(d - 1))) }
        return .object(members)
    }
}
func customers(_ n: Int) -> [Customer] {
    var out: [Customer] = []
    let cities = ["Tokyo", "Paris", "Lima"]
    let kinds: [Customer.Kind] = [.person, .company, .other]
    for i in 0..<n {
        var orders: [Order] = []
        for o in 0..<(rnd() % 5) {
            var items: [String] = []
            for k in 0..<(rnd() % 4) { items.append("item\(k)") }
            let gift = rnd() % 2 == 0
            orders.append(Order(id: o + i * 10, items: items, total: Double(rnd() % 100000) / 100, paid: rnd() % 2 == 0, notes: ["gift": "\(gift)", "n": "\(i)"]))
        }
        let email: String? = i % 3 == 0 ? nil : "c\(i)@example.com"
        let zip: Int? = i % 4 == 0 ? nil : 10000 + rnd() % 80000
        let address = Address(street: "\(rnd() % 900) Main St", city: cities[i % 3], zip: zip)
        out.append(Customer(name: "Customer \(i)", email: email, address: address, orders: orders, kind: kinds[rnd() % 3]))
    }
    return out
}

var total = 0
let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
let decoder = JSONDecoder()
for _ in 0..<5 {
    var docs: [JSON] = []
    for _ in 0..<60 { docs.append(make(4)) }
    let doc = JSON.array(docs)
    var text = ""; serialize(doc, into: &text, indent: 0)
    var parser = Parser(text)
    let back = try! parser.value()
    total &+= text.utf8.count
    total &+= depth(back)
    if back == doc { total &+= 1 }
    var bad = Parser("{\"a\": [1, 2,, 3]}"); do { _ = try bad.value() } catch let e as ParseError { total &+= e.offset + e.message.count } catch {}

    let list = customers(40)
    let data = try! encoder.encode(list)
    let decoded = try! decoder.decode([Customer].self, from: data)
    total &+= data.count
    if decoded == list { total &+= 1 }
    let any = try! JSONSerialization.jsonObject(with: data) as! [[String: Any]]
    for item in any { total &+= (item["orders"] as! [Any]).count }
    total &+= any.count
    let again = try! JSONSerialization.data(withJSONObject: any, options: [.sortedKeys])
    total &+= again.count
    var mine = Parser(String(decoding: data, as: UTF8.self)); total &+= depth(try! mine.value())
}
print(total)
