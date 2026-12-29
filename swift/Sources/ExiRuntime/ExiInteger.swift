/// An integer of any size — `xs:integer`, which has no largest value.
///
/// ISO 15118 uses it for one thing, the serial number of a certificate, and RFC 5280 allows that 20
/// octets. C#, Kotlin and TypeScript have a type for such numbers; neither Swift nor Foundation does.
/// This one is no replacement for it: it can be written to and read from EXI and decimal text and
/// compared, and nothing in this app calculates with a serial number.
public struct ExiInteger: Equatable, Hashable, Sendable {

    /// Whether the value is below zero. Never together with an empty ``digits``: there is one zero.
    let isNegative: Bool

    /// The absolute value to base 128, the lowest digit first and without zeros at the end. That base
    /// because it is the one EXI transports integers in.
    let digits: [UInt8]

    init(isNegative: Bool, digits: [UInt8]) {
        var trimmed = digits
        while trimmed.last == 0 { trimmed.removeLast() }
        self.digits     = trimmed
        self.isNegative = isNegative && !trimmed.isEmpty
    }

    public init<T: BinaryInteger>(_ value: T) {
        var rest   = value.magnitude
        var digits = [UInt8]()
        while rest != 0 {
            digits.append(UInt8(rest % 128))
            rest /= 128
        }
        self.init(isNegative: value < 0, digits: digits)
    }

    /// The magnitude EXI transports: the value itself, and `|value| - 1` below zero.
    var exiMagnitude: [UInt8] {
        guard isNegative else { return digits }
        var result = digits
        var at     = 0
        // Ends, because a negative value has a digit that is not zero.
        while result[at] == 0 { result[at] = 0x7F; at += 1 }
        result[at] -= 1
        while result.last == 0 { result.removeLast() }
        return result
    }

    /// The counterpart of ``exiMagnitude``.
    init(isNegative: Bool, exiMagnitude: [UInt8]) {
        guard isNegative else { self.init(isNegative: false, digits: exiMagnitude); return }
        var result = exiMagnitude
        var at     = 0
        while at < result.count, result[at] == 0x7F { result[at] = 0; at += 1 }
        if at == result.count { result.append(1) } else { result[at] += 1 }
        self.init(isNegative: true, digits: result)
    }
}

extension ExiInteger: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int64) { self.init(value) }
}

extension ExiInteger: LosslessStringConvertible {

    /// Decimal digits, with an optional sign before them and nothing else.
    public init?(_ text: String) {

        var characters = Array(text.utf8)
        let isNegative = characters.first == UInt8(ascii: "-")
        if isNegative || characters.first == UInt8(ascii: "+") { characters.removeFirst() }
        guard !characters.isEmpty else { return nil }

        var digits = [UInt8]()

        for character in characters {

            guard (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(character) else { return nil }

            // digits = digits * 10 + the next one
            var carry = Int(character - UInt8(ascii: "0"))
            for i in digits.indices {
                carry    += Int(digits[i]) * 10
                digits[i] = UInt8(carry & 0x7F)
                carry   >>= 7
            }
            if carry > 0 { digits.append(UInt8(carry)) }
        }

        self.init(isNegative: isNegative, digits: digits)
    }

    public var description: String {

        guard !digits.isEmpty else { return "0" }

        var rest = digits
        var text = [UInt8]()

        while !rest.isEmpty {
            // rest, remainder = rest / 10, rest % 10 — from the highest digit down
            var remainder = 0
            for i in rest.indices.reversed() {
                let value = remainder << 7 | Int(rest[i])
                rest[i]   = UInt8(value / 10)
                remainder = value % 10
            }
            while rest.last == 0 { rest.removeLast() }
            text.append(UInt8(ascii: "0") + UInt8(remainder))
        }

        if isNegative { text.append(UInt8(ascii: "-")) }
        return String(decoding: text.reversed(), as: UTF8.self)
    }
}
