import Foundation

/// Treat NSKeyedArchiver as a property list, never as executable object types.
/// Follow only the observed carrier transcript or ordered caption fields. No
/// recursive graph expansion, private classes, external files or audio access.
enum VoicemailText {
    private typealias Fields = [String: Any]

    static func decode(_ data: Data) -> String? {
        guard data.count <= 524_288, data.starts(with: Data("bplist00".utf8)),
              let archive = try? PropertyListSerialization.propertyList(from: data, format: nil) as? Fields,
              archive["$archiver"] as? String == "NSKeyedArchiver",
              let objects = archive["$objects"] as? [Any], objects.count <= 16_384,
              let top = archive["$top"] as? Fields else { return nil }

        // Caption dictionaries often share references to field names and words.
        // Retain each cached object so its identity stays valid during this decode.
        var references: [ObjectIdentifier: (object: AnyObject, index: Int)]?

        // Serialize only a reference to obtain its public XML plist form.
        func resolve(_ value: Any?) -> Any? {
            guard let value else { return nil }
            if value is String || value is Fields || value is [Any] { return value }
            guard !(value is Data) else { return nil }
            let object = value as AnyObject
            let key = ObjectIdentifier(object)
            if let cached = references?[key] { return objects[cached.index] }
            guard let bytes = try? PropertyListSerialization.data(fromPropertyList: [value], format: .xml, options: 0),
                  let xml = String(data: bytes, encoding: .utf8), xml.contains("<key>CF$UID</key>"),
                  let start = xml.range(of: "<integer>")?.upperBound,
                  let end = xml[start...].range(of: "</integer>")?.lowerBound,
                  let index = Int(xml[start..<end]), index > 0, objects.indices.contains(index) else { return nil }
            if let count = references?.count, count < 64 { references?[key] = (object, index) }
            return objects[index]
        }

        func field(_ name: String, _ item: Fields) -> Any? {
            if let value = item[name] { return resolve(value) }
            guard let keys = item["NS.keys"] as? [Any], let values = item["NS.objects"] as? [Any],
                  keys.count == values.count, keys.count <= 32 else { return nil }
            for (key, value) in zip(keys, values) where resolve(key) as? String == name { return resolve(value) }
            return nil
        }

        guard let root = resolve(top["root"]) as? Fields else { return nil }
        let result: String
        if let flattened = field("transcriptionString", root) as? String {
            result = flattened
        } else {
            let array = field("segments", root) as? Fields ?? root
            guard array["NS.keys"] == nil, let parts = array["NS.objects"] as? [Any], parts.count <= 2048 else {
                return nil
            }
            references = [:]
            var segments: [String] = [], size = 0
            for part in parts {
                guard let item = resolve(part) as? Fields, let text = field("text", item) as? String else { return nil }
                size += text.utf8.count
                guard size <= 131_072 else { return nil }
                segments.append(text)
            }
            result = segments.joined(separator: " ")
        }
        let text = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 131_072, !text.contains("\0") else { return nil }
        return text
    }
}
