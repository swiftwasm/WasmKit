// Protocol buffers: binary, JSON and text round-trips of the well-known types.
import SwiftProtobuf

var seed: UInt64 = 0xA5A5A5A55A5A5A5A
func rnd() -> Int { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return Int(truncatingIfNeeded: seed >> 36) }

func makeValue(_ depth: Int) -> Google_Protobuf_Value {
    let choice = depth <= 0 ? rnd() % 3 : rnd() % 6
    switch choice {
    case 0: return Google_Protobuf_Value(numberValue: Double(rnd() % 100000) / 16)
    case 1: return Google_Protobuf_Value(stringValue: "value-\(rnd() % 5000)-é")
    case 2: return Google_Protobuf_Value(boolValue: rnd() % 2 == 0)
    case 3:
        var items: [Google_Protobuf_Value] = []
        for _ in 0..<(rnd() % 6) { items.append(makeValue(depth - 1)) }
        return Google_Protobuf_Value(listValue: Google_Protobuf_ListValue(values: items))
    default:
        var fields: [String: Google_Protobuf_Value] = [:]
        for k in 0..<(rnd() % 6) { fields["field\(k)"] = makeValue(depth - 1) }
        return Google_Protobuf_Value(structValue: Google_Protobuf_Struct(fields: fields))
    }
}

var total = 0
for round in 0..<8 {
    var fields: [String: Google_Protobuf_Value] = [:]
    for k in 0..<40 { fields["key\(k)"] = makeValue(4) }
    let document = Google_Protobuf_Struct(fields: fields)
    do {
        let binary: [UInt8] = try document.serializedBytes()
        let fromBinary = try Google_Protobuf_Struct(serializedBytes: binary)
        total &+= binary.count
        if fromBinary == document { total &+= 1 }

        let json = try document.jsonString()
        let fromJSON = try Google_Protobuf_Struct(jsonString: json)
        total &+= json.utf8.count
        if fromJSON == document { total &+= 1 }

        let text = document.textFormatString()
        let fromText = try Google_Protobuf_Struct(textFormatString: text)
        total &+= text.utf8.count
        if fromText == document { total &+= 1 }

        var stamps: [Google_Protobuf_Timestamp] = []
        for i in 0..<200 { stamps.append(Google_Protobuf_Timestamp(seconds: Int64(1_600_000_000 + i * 86_399 + rnd()), nanos: Int32(rnd() % 1000) * 1000)) }
        for stamp in stamps {
            let rendered = try stamp.jsonString()
            let parsed = try Google_Protobuf_Timestamp(jsonString: rendered)
            total &+= rendered.utf8.count
            if parsed == stamp { total &+= 1 }
            let wrapped = try Google_Protobuf_Any(message: stamp)
            let bytes: [UInt8] = try wrapped.serializedBytes()
            let unwrapped = try Google_Protobuf_Any(serializedBytes: bytes)
            if unwrapped.isA(Google_Protobuf_Timestamp.self) { total &+= bytes.count }
        }
        let duration = Google_Protobuf_Duration(seconds: Int64(round * 3600 + 5), nanos: 250_000_000)
        total &+= try duration.jsonString().utf8.count
        let mask = Google_Protobuf_FieldMask(protoPaths: ["user.display_name", "photo", "settings.theme_color"])
        let maskJSON = try mask.jsonString()
        total &+= try Google_Protobuf_FieldMask(jsonString: maskJSON).paths.count + maskJSON.utf8.count
        _ = try Google_Protobuf_Struct(jsonString: "{\"a\": [1, 2,, 3]}")
    } catch {
        total &+= "\(error)".utf8.count
    }
}
print(total)
