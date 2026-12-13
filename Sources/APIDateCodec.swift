import Foundation

enum APIDateCodec {
    private static let standard = Date.ISO8601FormatStyle()
    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let unixToReferenceSeconds: Int64 = 978_307_200
    private static let gregorianFastStartReferenceSeconds: Int64 = -13_197_600_000
    private static let maxSupportedReferenceSeconds: Int64 = 252_423_993_600
    private static let maxExactDoubleInteger: Int64 = 1 << 53
    private static let powersOfTen: [Int64] = [
        1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000, 100_000_000, 1_000_000_000
    ]

    static func parse(_ value: String) -> Date? {
        switch parseFast(value) {
        case .parsed(let date):
            return date
        case .invalid:
            return nil
        case .fallback:
            return parseWithFoundation(value)
        }
    }

    static func string(from date: Date) -> String? {
        let interval = date.timeIntervalSinceReferenceDate
        // Foundation's four-digit ISO8601 years, measured from its 2001 reference epoch.
        guard interval.isFinite, (-63_145_699_200..<252_423_993_600).contains(interval) else { return nil }
        let nearest = (interval * 1_000).rounded()
        // Floor against representable millisecond boundaries, not arbitrary submillisecond rounding.
        let milliseconds = Int64(interval < nearest / 1_000 ? nearest - 1 : nearest)
        let wholeSeconds = milliseconds >= 0 ? milliseconds / 1_000 : (milliseconds - 999) / 1_000
        let remainder = Int(milliseconds - wholeSeconds * 1_000)
        return formatUTC(referenceSeconds: wholeSeconds, millisecond: remainder)
    }

    static func formatUTC(unixSeconds: Int64, millisecond: Int) -> String {
        formatUTC(referenceSeconds: unixSeconds - unixToReferenceSeconds, millisecond: millisecond)
    }

    static func formatUTC(referenceSeconds: Int64, millisecond: Int) -> String {
        guard referenceSeconds >= gregorianFastStartReferenceSeconds,
              referenceSeconds < maxSupportedReferenceSeconds else {
            let prefix = standard.format(Date(timeIntervalSinceReferenceDate: Double(referenceSeconds))).dropLast()
            return prefix + String(format: ".%03dZ", millisecond)
        }
        let unixSeconds = referenceSeconds + unixToReferenceSeconds
        let unixDays = unixSeconds >= 0 ? unixSeconds / 86_400 : (unixSeconds - 86_399) / 86_400
        let daySeconds = Int(unixSeconds - unixDays * 86_400)
        let (year, month, day) = civilFromDays(unixDays)
        let hour = daySeconds / 3_600
        let minute = (daySeconds % 3_600) / 60
        let second = daySeconds % 60
        return formatISO8601Buffer(
            year: year, month: month, day: day,
            hour: hour, minute: minute, second: second,
            millisecond: millisecond
        )
    }

    private enum FastParseResult {
        case parsed(Date)
        case invalid
        case fallback
    }

    private static func parseFast(_ value: String) -> FastParseResult {
        let utf8 = value.utf8
        guard utf8.count >= 20 else { return .invalid }
        return value.utf8.withContiguousStorageIfAvailable { bytes in
            parseFastBytes(bytes)
        } ?? parseFastBytes(Array(utf8))
    }

    private static func parseFastBytes<C: RandomAccessCollection>(
        _ bytes: C
    ) -> FastParseResult where C.Element == UInt8, C.Index == Int {
        guard bytes.count >= 20,
              bytes[4] == 0x2D, bytes[7] == 0x2D,
              bytes[10] == 0x54 || bytes[10] == 0x74,
              bytes[13] == 0x3A, bytes[16] == 0x3A,
              let year = parseDigits(bytes, start: 0, count: 4),
              let month = parseDigits(bytes, start: 5, count: 2),
              let day = parseDigits(bytes, start: 8, count: 2),
              let hour = parseDigits(bytes, start: 11, count: 2),
              let minute = parseDigits(bytes, start: 14, count: 2),
              let second = parseDigits(bytes, start: 17, count: 2) else {
            return .fallback
        }
        if year < 1583 || second == 60 { return .fallback }
        guard (1...12).contains(month),
              (1...daysInMonth(year: year, month: month)).contains(day),
              hour <= 23, minute <= 59, second <= 59 else {
            return .invalid
        }
        guard let (numerator, digitCount, tzIndex) = parseFraction(bytes, start: 19),
              let tzOffsetSeconds = parseTimezone(bytes, start: tzIndex) else {
            return .invalid
        }
        let unixDays = daysFromCivil(year: year, month: month, day: day)
        let wholeUnixSeconds = unixDays * 86_400 + Int64(hour * 3_600 + minute * 60 + second) - tzOffsetSeconds
        let referenceSeconds = wholeUnixSeconds - unixToReferenceSeconds
        return .parsed(dateFrom(referenceSeconds: referenceSeconds, numerator: numerator, digitCount: digitCount))
    }

    private static func parseFraction<C: RandomAccessCollection>(
        _ bytes: C,
        start: Int
    ) -> (numerator: Int64, digitCount: Int, nextIndex: Int)? where C.Element == UInt8, C.Index == Int {
        guard start < bytes.count, bytes[start] == 0x2E else { return (0, 0, start) }
        var index = start + 1
        var numerator: Int64 = 0
        var count = 0
        while index < bytes.count {
            let byte = bytes[index]
            guard byte >= 0x30 && byte <= 0x39 else { break }
            count += 1
            if count > 9 { return nil }
            numerator = numerator * 10 + Int64(byte - 0x30)
            index += 1
        }
        guard count >= 1 else { return nil }
        return (numerator, count, index)
    }

    private static func parseTimezone<C: RandomAccessCollection>(
        _ bytes: C,
        start: Int
    ) -> Int64? where C.Element == UInt8, C.Index == Int {
        guard start < bytes.count else { return nil }
        let marker = bytes[start]
        if marker == 0x5A || marker == 0x7A {
            return start + 1 == bytes.count ? 0 : nil
        }
        guard (marker == 0x2B || marker == 0x2D),
              start + 6 == bytes.count,
              bytes[start + 3] == 0x3A,
              let tzHour = parseDigits(bytes, start: start + 1, count: 2),
              let tzMinute = parseDigits(bytes, start: start + 4, count: 2),
              tzHour <= 23, tzMinute <= 59 else {
            return nil
        }
        let offset = Int64(tzHour * 3_600 + tzMinute * 60)
        return marker == 0x2B ? offset : -offset
    }

    private static func dateFrom(referenceSeconds: Int64, numerator: Int64, digitCount: Int) -> Date {
        guard numerator != 0 else {
            return Date(timeIntervalSinceReferenceDate: Double(referenceSeconds))
        }
        let divisor = powersOfTen[digitCount]
        let (product, overflow) = referenceSeconds.multipliedReportingOverflow(by: divisor)
        if !overflow {
            let (scaled, addOverflow) = product.addingReportingOverflow(numerator)
            if !addOverflow, scaled >= -maxExactDoubleInteger, scaled <= maxExactDoubleInteger {
                return Date(timeIntervalSinceReferenceDate: Double(scaled) / Double(divisor))
            }
        }
        let integral = referenceSeconds >= 0 ? String(referenceSeconds) : "-" + String(-(referenceSeconds + 1))
        let remainderValue = referenceSeconds >= 0 ? numerator : divisor - numerator
        let remainder = String(remainderValue)
        let padding = String(repeating: "0", count: digitCount - remainder.count)
        let interval = Double(integral + "." + padding + remainder) ?? (Double(referenceSeconds) + Double(numerator) / Double(divisor))
        return Date(timeIntervalSinceReferenceDate: interval)
    }

    private static func parseWithFoundation(_ value: String) -> Date? {
        guard let parsed = try? fractional.parse(value) else { return try? standard.parse(value) }
        guard let separator = value.firstIndex(of: ".") else { return parsed }
        let start = value.index(after: separator)
        let digits = value[start...].prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count <= 9, let numerator = Int64(digits) else { return parsed }
        let end = value.index(start, offsetBy: digits.count)
        guard let whole = try? standard.parse(String(value[..<separator]) + value[end...]),
              let seconds = Int64(exactly: whole.timeIntervalSinceReferenceDate) else { return parsed }
        return dateFrom(referenceSeconds: seconds, numerator: numerator, digitCount: digits.count)
    }

    private static func parseDigits<C: RandomAccessCollection>(
        _ bytes: C,
        start: Int,
        count: Int
    ) -> Int? where C.Element == UInt8, C.Index == Int {
        var result = 0
        for offset in 0..<count {
            let byte = bytes[start + offset]
            guard byte >= 0x30 && byte <= 0x39 else { return nil }
            result = result * 10 + Int(byte - 0x30)
        }
        return result
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 2: (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)) ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let adjustedYear = Int64(month <= 2 ? year - 1 : year)
        let era = (adjustedYear >= 0 ? adjustedYear : adjustedYear - 399) / 400
        let yearOfEra = adjustedYear - era * 400
        let dayOfYear = Int64((153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1)
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    private static func civilFromDays(_ unixDays: Int64) -> (year: Int, month: Int, day: Int) {
        let shifted = unixDays + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let adjustedYear = yearOfEra + era * 400
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let marchMonth = (5 * dayOfYear + 2) / 153
        let day = Int(dayOfYear - (153 * marchMonth + 2) / 5 + 1)
        let month = Int(marchMonth < 10 ? marchMonth + 3 : marchMonth - 9)
        let year = Int(adjustedYear + (month <= 2 ? 1 : 0))
        return (year, month, day)
    }

    private static func formatISO8601Buffer(
        year: Int, month: Int, day: Int,
        hour: Int, minute: Int, second: Int,
        millisecond: Int
    ) -> String {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 24) { buffer in
            let zero: UInt8 = 0x30
            buffer[0] = zero + UInt8((year / 1_000) % 10)
            buffer[1] = zero + UInt8((year / 100) % 10)
            buffer[2] = zero + UInt8((year / 10) % 10)
            buffer[3] = zero + UInt8(year % 10)
            buffer[4] = 0x2D
            buffer[5] = zero + UInt8(month / 10)
            buffer[6] = zero + UInt8(month % 10)
            buffer[7] = 0x2D
            buffer[8] = zero + UInt8(day / 10)
            buffer[9] = zero + UInt8(day % 10)
            buffer[10] = 0x54
            buffer[11] = zero + UInt8(hour / 10)
            buffer[12] = zero + UInt8(hour % 10)
            buffer[13] = 0x3A
            buffer[14] = zero + UInt8(minute / 10)
            buffer[15] = zero + UInt8(minute % 10)
            buffer[16] = 0x3A
            buffer[17] = zero + UInt8(second / 10)
            buffer[18] = zero + UInt8(second % 10)
            buffer[19] = 0x2E
            buffer[20] = zero + UInt8((millisecond / 100) % 10)
            buffer[21] = zero + UInt8((millisecond / 10) % 10)
            buffer[22] = zero + UInt8(millisecond % 10)
            buffer[23] = 0x5A
            return String(decoding: buffer, as: UTF8.self)
        }
    }
}
