import Foundation
import libxml2

enum HTMLEntity {
    /// Decode a single entity such as “&eacute;” or “&#x4e2d;”.
    static func decode(_ whole: String) -> String? {
        let body = whole.dropFirst().dropLast()
        if body.hasPrefix("#") {
            let digits = body.dropFirst()
            let value = digits.first == "x" || digits.first == "X" ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
            guard let value, value >= 32, let u = Unicode.Scalar(value) else { return " " }
            return String(Character(u))
        }
        if body == "apos" { return "'" }
        return htmlEntityLookup(String(body)).flatMap { Unicode.Scalar($0.pointee.value) }.map { String(Character($0)) }
    }
}
