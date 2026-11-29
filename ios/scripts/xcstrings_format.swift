// Rewrites string catalogs in Xcode's own on-disk format (#397 step 2): 2-space indent, " : ",
// an empty object as "{\n\n<indent>}", and keys in `localizedStandardCompare` order, which is the
// order Xcode writes. Used after a script edits a catalog's JSON (l10n_plurals.py, a translation
// import), so the file diffs only where its content changed and a later refresh stays a zero diff.
//
//     swift scripts/xcstrings_format.swift <catalog.xcstrings>...
import Foundation

func quote(_ s: String) -> String {
    var out = "\""
    for u in s.unicodeScalars {
        switch u {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        case "\u{08}": out += "\\b"
        case "\u{0C}": out += "\\f"
        default:
            if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
        }
    }
    return out + "\""
}

func dump(_ value: Any, _ level: Int) -> String {
    let pad = String(repeating: "  ", count: level)
    if let d = value as? [String: Any] {
        if d.isEmpty { return "{\n\n\(pad)}" }
        let keys = d.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return "{\n" + keys.map { "\(pad)  \(quote($0)) : \(dump(d[$0]!, level + 1))" }.joined(separator: ",\n") + "\n\(pad)}"
    }
    if let a = value as? [Any] {
        if a.isEmpty { return "[\n\n\(pad)]" }
        return "[\n" + a.map { "\(pad)  \(dump($0, level + 1))" }.joined(separator: ",\n") + "\n\(pad)]"
    }
    if let s = value as? String { return quote(s) }
    if let n = value as? NSNumber {
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
        return n.stringValue
    }
    fatalError("unexpected JSON value \(value)")
}

for path in CommandLine.arguments.dropFirst() {
    let url = URL(fileURLWithPath: path)
    let data = try Data(contentsOf: url)
    let json = try JSONSerialization.jsonObject(with: data)
    let text = dump(json, 0)   // Xcode writes no final newline
    if text.data(using: .utf8) != data {
        try text.write(to: url, atomically: true, encoding: .utf8)
        print("formatted \(path)")
    }
}
