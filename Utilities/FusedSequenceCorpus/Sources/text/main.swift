// Text processing: Unicode iteration, searching, splitting, formatting.
var seed: UInt64 = 0x2545F4914F6CDD1D
func rnd() -> Int { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return Int(truncatingIfNeeded: seed >> 33) }

let words = ["alpha", "Beta", "gamma", "δέλτα", "epsilon", "Zeta", "eta", "théta", "iota", "kappa", "λάμδα", "mu", "nu", "xi", "omicron", "pi", "rho", "sigma", "tau", "ύψιλον", "phi", "chi", "psi", "omega", "naïve", "café", "日本語", "한국어", "emoji😀", "x1", "y22", "z333"]
func sentence(_ n: Int) -> String {
    var s = ""
    for i in 0..<n {
        if i > 0 { s += i % 7 == 0 ? ". " : i % 5 == 0 ? ", " : " " }
        s += words[rnd() % words.count]
        if rnd() % 9 == 0 { s += String(rnd() % 1000) }
    }
    return s
}

func wordFrequencies(_ text: String) -> [(String, Int)] {
    var counts: [String: Int] = [:]
    var current = ""
    for c in text {
        if c.isLetter || c.isNumber { current.append(c) } else if !current.isEmpty { counts[current.lowercased(), default: 0] += 1; current = "" }
    }
    if !current.isEmpty { counts[current.lowercased(), default: 0] += 1 }
    return counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
}

func caesar(_ s: String, _ k: UInt8) -> String {
    var out = [UInt8](); out.reserveCapacity(s.utf8.count)
    for b in s.utf8 {
        switch b {
        case UInt8(ascii: "a")...UInt8(ascii: "z"): out.append((b - 97 + k) % 26 + 97)
        case UInt8(ascii: "A")...UInt8(ascii: "Z"): out.append((b - 65 + k) % 26 + 65)
        default: out.append(b)
        }
    }
    return String(decoding: out, as: UTF8.self)
}

func findAll(_ haystack: Substring, _ needle: String) -> Int {
    var n = 0; var rest = haystack
    while let r = rest.firstRange(of: needle) { n += 1; rest = rest[r.upperBound...] }
    return n
}

func wrap(_ text: String, width: Int) -> [String] {
    var lines: [String] = []; var line = ""
    for word in text.split(separator: " ", omittingEmptySubsequences: true) {
        if line.count + word.count + 1 > width, !line.isEmpty { lines.append(line); line = "" }
        if !line.isEmpty { line += " " }
        line += word
    }
    if !line.isEmpty { lines.append(line) }
    return lines
}

func escape(_ s: String) -> String {
    var out = "\""
    for u in s.unicodeScalars {
        switch u {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case _ where u.value < 0x20 || u.value > 0x7e: out += "\\u{" + String(u.value, radix: 16) + "}"
        default: out.unicodeScalars.append(u)
        }
    }
    return out + "\""
}

func isPalindrome(_ s: String) -> Bool {
    let cs = Array(s.lowercased().filter { $0.isLetter })
    var i = 0, j = cs.count - 1
    while i < j { if cs[i] != cs[j] { return false }; i += 1; j -= 1 }
    return true
}

var total = 0
for round in 0..<12 {
    let text = sentence(700)
    let freq = wordFrequencies(text)
    let top: [String] = freq.prefix(10).map { "\($0.0):\($0.1)" }
    total &+= top.joined(separator: ";").utf8.count
    total &+= caesar(text, UInt8(round + 1)).hashValue & 0xff
    total &+= findAll(text[...], "ta")
    total &+= findAll(text[...], "é")
    let lines = wrap(text, width: 60)
    total &+= lines.count
    total &+= lines.map(\.count).max() ?? 0
    total &+= escape(text).utf8.count
    total &+= words.filter(isPalindrome).count
    let upper = text.uppercased(), parts = upper.split(whereSeparator: { $0 == "." || $0 == "," })
    total &+= parts.count
    for part in parts { total &+= part.trimmingPrefix(" ").count }
    var scalarSum = 0
    for u in text.unicodeScalars { scalarSum &+= Int(u.value) }
    total &+= scalarSum & 0xffff
    total &+= text.utf16.count
    if text.hasPrefix("alpha") { total &+= 1 }
    if text.contains("omega") { total &+= 1 }
    let numbers = (0..<300).map { _ in rnd() % 100000 }
    var rendered: [String] = []
    for n in numbers {
        var s = String(n)
        s += "/"; s += String(n, radix: 16); s += "/"; s += String(Double(n) / 7)
        rendered.append(s)
    }
    for r in rendered { total &+= r.utf8.count }
    var parsed = 0
    for r in rendered { if let v = Int(r.prefix(while: { $0 != "/" })) { parsed &+= v } }
    total &+= parsed & 0xffff
    total &+= rendered.sorted().first!.count
    total &+= rendered.joined(separator: "\n").split(separator: "\n").count
    var description = ""
    print(freq.prefix(5), numbers.prefix(5), separator: " | ", to: &description)
    total &+= description.count
}
print(total)
