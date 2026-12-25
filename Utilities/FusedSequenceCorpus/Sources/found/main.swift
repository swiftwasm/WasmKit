// A mix of Foundation and standard library facilities: dates, URLs, data,
// formatting, regular expressions, sorting and searching strings.
import Foundation

var seed: UInt64 = 0x0123456789ABCDEF
func rnd() -> Int { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return Int(truncatingIfNeeded: seed >> 36) }

var total = 0
let calendar = Calendar(identifier: .gregorian)
let names = ["Ada", "Grace", "Linus", "Barbara", "Édouard", "Søren", "Zoë", "Björn", "anna", "bob"]
for round in 0..<6 {
    // Dates and calendars
    var date = Date(timeIntervalSince1970: 1_700_000_000 + Double(round) * 86_400 * 31)
    for _ in 0..<60 {
        date = calendar.date(byAdding: .day, value: rnd() % 40, to: date) ?? date
        let parts = calendar.dateComponents([.year, .month, .day, .weekday, .hour], from: date)
        total &+= (parts.year ?? 0) + (parts.month ?? 0) + (parts.day ?? 0) + (parts.weekday ?? 0)
        total &+= date.ISO8601Format().utf8.count
    }
    let interval = DateInterval(start: date, duration: 3600 * 30)
    if interval.contains(date.addingTimeInterval(60)) { total &+= 1 }

    // URLs and components
    for i in 0..<80 {
        var components = URLComponents()
        components.scheme = "https"; components.host = "example\(i % 7).org"; components.path = "/api/v\(i % 3)/items/\(rnd() % 1000)"
        components.queryItems = [URLQueryItem(name: "q", value: "a b&c=\(i)"), URLQueryItem(name: "page", value: String(i))]
        guard let url = components.url else { continue }
        total &+= url.absoluteString.utf8.count + url.pathComponents.count
        total &+= url.lastPathComponent.count
        if let back = URLComponents(url: url, resolvingAgainstBaseURL: false) { total &+= back.queryItems?.count ?? 0 }
    }

    // Data and encodings
    var data = Data()
    for _ in 0..<3000 { data.append(UInt8(truncatingIfNeeded: rnd())) }
    let encoded = data.base64EncodedString()
    total &+= encoded.count
    if let decoded = Data(base64Encoded: encoded), decoded == data { total &+= 1 }
    total &+= data.reduce(0) { $0 &+ Int($1) } & 0xffff
    let slice = data[100..<400]
    total &+= slice.firstIndex(of: 0) ?? -1
    let text = names.joined(separator: ", ")
    let utf16 = text.data(using: .utf16) ?? Data()
    total &+= utf16.count + (String(data: utf16, encoding: .utf16)?.count ?? 0)

    // Strings through Foundation
    let sortedNames = names.sorted { $0.compare($1, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedAscending }
    total &+= sortedNames.first!.count + sortedNames.last!.count
    for name in names {
        total &+= name.uppercased().count + name.folding(options: .diacriticInsensitive, locale: nil).utf8.count
        total &+= name.padding(toLength: 12, withPad: ".", startingAt: 0).count
        if name.range(of: "an", options: .caseInsensitive) != nil { total &+= 1 }
        total &+= name.replacingOccurrences(of: "a", with: "aa").count
        total &+= name.components(separatedBy: CharacterSet(charactersIn: "aeiou")).count
        total &+= name.trimmingCharacters(in: .letters).count
    }
    total &+= String(format: "%05d|%8.3f|%@|%x", round, Double(rnd() % 1000) / 7, names[round % names.count], rnd()).count

    // Numbers
    for _ in 0..<200 {
        let d = Decimal(rnd() % 100000) / Decimal(100)
        total &+= "\(d * 3 + 1)".count
        let value = Double(rnd() % 1_000_000) / 1000
        total &+= value.formatted().count + Int(value.rounded(.toNearestOrEven)) & 0xf
        total &+= (rnd() % 100000).formatted().count
    }
    total &+= UUID().uuidString.count + (UUID(uuidString: "E621E1F8-C36C-495A-93FC-0C247A3E6E5F") == nil ? 0 : 1)
    total &+= Measurement(value: Double(round) + 1.5, unit: UnitLength.kilometers).converted(to: .miles).value > 0 ? 1 : 0

    // Regular expressions
    let log = (0..<120).map { i in "2024-0\(i % 9 + 1)-1\(i % 9) 12:0\(i % 6):3\(i % 10) [\(i % 3 == 0 ? "ERROR" : "INFO")] request \(rnd() % 5000) took \(rnd() % 900)ms user=\(names[i % names.count])" }.joined(separator: "\n")
    let line = try! Regex("(\\d{4})-(\\d{2})-(\\d{2}) .*\\[(ERROR|INFO)\\] request (\\d+) took (\\d+)ms user=(\\w+)")
    var errors = 0, slow = 0
    for match in log.matches(of: line) {
        if match.output[4].substring == "ERROR" { errors += 1 }
        if let ms = match.output[6].substring.flatMap({ Int($0) }), ms > 500 { slow += 1 }
    }
    total &+= errors * 3 + slow
    total &+= log.replacing(try! Regex("user=\\w+"), with: "user=?").count
    total &+= log.split(separator: "\n").filter { $0.contains("ERROR") }.count
    total &+= log.ranges(of: "took").count + (log.firstMatch(of: try! Regex("took 9\\d\\dms")) == nil ? 0 : 1)

    // Property lists and sorting with descriptors of keys
    let plist: [String: Any] = ["name": names[round % names.count], "scores": (0..<30).map { _ in rnd() % 100 }, "when": date, "nested": ["flag": true, "ratio": 0.25]]
    if let bytes = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0),
        let back = try? PropertyListSerialization.propertyList(from: bytes, options: [], format: nil) as? [String: Any]
    {
        total &+= bytes.count + back.count
    }
    var index = IndexSet(); for _ in 0..<300 { index.insert(rnd() % 2000) }
    total &+= index.count + index.rangeView.count
    var characters = CharacterSet.alphanumerics; characters.insert(charactersIn: "-_")
    total &+= log.unicodeScalars.prefix(2000).filter { characters.contains($0) }.count
}
print(total)
