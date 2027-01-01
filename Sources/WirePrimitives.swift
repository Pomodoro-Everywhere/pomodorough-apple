import CryptoKit
import Foundation

enum WireBounds {
    static let maxSafeInteger: Int64 = 9_007_199_254_740_991
    static let maxClockSkewMs: Int64 = 300_000
    static let maxServerTimeUncertaintyMs: Int64 = 30_000

    static func containsUnsigned(_ value: Int64) -> Bool {
        (0...maxSafeInteger).contains(value)
    }

    static func physicalMilliseconds(for date: Date) -> Int64? {
        guard abs(date.timeIntervalSinceReferenceDate) <= TimeInterval(maxSafeInteger) / 1_000 else { return nil }
        let value = truncatedUnixMilliseconds(for: date)
        return (1...maxSafeInteger).contains(value) ? value : nil
    }

    /// Built on the 2001 reference epoch that `Date` stores. A date built from
    /// 1970 seconds can land just below its millisecond, and `APIDateCodec.string`
    /// then writes it, and Core reads it, 1 ms early.
    static func date(milliseconds: Int64) -> Date? {
        guard (1...maxSafeInteger).contains(milliseconds) else { return nil }
        return Date(timeIntervalSinceReferenceDate: TimeInterval(milliseconds - 978_307_200_000) / 1_000)
    }

    static func adding(milliseconds offset: Int64, to date: Date) -> Date? {
        guard (-maxSafeInteger...maxSafeInteger).contains(offset),
              let dateMs = physicalMilliseconds(for: date) else { return nil }
        let (result, overflow) = dateMs.addingReportingOverflow(offset)
        guard !overflow else { return nil }
        return self.date(milliseconds: result)
    }

    static func nonnegativeMilliseconds(for interval: TimeInterval) -> Int64? {
        let milliseconds = interval * 1_000
        guard milliseconds.isFinite,
              let value = Int64(exactly: milliseconds.rounded(.towardZero)),
              (0...maxSafeInteger).contains(value) else { return nil }
        return value
    }

    static func isValidClock(wallMs: Int64, counter: Int64, allowsLegacySentinel: Bool = false) -> Bool {
        if allowsLegacySentinel, wallMs == 0, counter == 0 { return true }
        return (1...maxSafeInteger).contains(wallMs) && containsUnsigned(counter)
    }

    static func isWithinClockSkew(wallMs: Int64, occurredAt: Date) -> Bool {
        guard let occurredAtMs = physicalMilliseconds(for: occurredAt) else { return false }
        let skew = wallMs >= occurredAtMs ? wallMs - occurredAtMs : occurredAtMs - wallMs
        return skew <= maxClockSkewMs
    }

    static func isLegacySentinel(wallMs: Int64, counter: Int64, occurredAt: Date) -> Bool {
        wallMs == 0 && counter == 0 && occurredAt == Date(timeIntervalSince1970: 0)
    }
}

enum UUIDv7 {
    static let maxTimestampMs: Int64 = 281_474_976_710_655
    static let maxRandomHigh: UInt16 = 0x0fff
    static let maxRandomLow: UInt64 = 0x3fff_ffff_ffff_ffff

    struct Parts: Equatable, Sendable {
        let timestampMs: Int64
        let randomHigh: UInt16
        let randomLow: UInt64
    }

    static func parts(of uuid: UUID) throws -> Parts {
        let value = uuid.uuid
        guard value.6 >> 4 == 7, value.8 >> 6 == 2 else {
            throw AppError.invalidLocalClock
        }
        let timestampMs = (Int64(value.0) << 40)
            | (Int64(value.1) << 32)
            | (Int64(value.2) << 24)
            | (Int64(value.3) << 16)
            | (Int64(value.4) << 8)
            | Int64(value.5)
        guard (1...maxTimestampMs).contains(timestampMs) else {
            throw AppError.invalidLocalClock
        }
        let randomHigh = (UInt16(value.6 & 0x0f) << 8) | UInt16(value.7)
        let randomLow = (
            (UInt64(value.8) << 56)
                | (UInt64(value.9) << 48)
                | (UInt64(value.10) << 40)
                | (UInt64(value.11) << 32)
                | (UInt64(value.12) << 24)
                | (UInt64(value.13) << 16)
                | (UInt64(value.14) << 8)
                | UInt64(value.15)
        ) & maxRandomLow
        return Parts(
            timestampMs: timestampMs,
            randomHigh: randomHigh,
            randomLow: randomLow
        )
    }

    static func make(
        timestampMs: Int64,
        randomHigh: UInt16,
        randomLow: UInt64
    ) throws -> UUID {
        guard (1...maxTimestampMs).contains(timestampMs),
              randomHigh <= maxRandomHigh,
              randomLow <= maxRandomLow else {
            throw AppError.invalidLocalClock
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        var timestamp = UInt64(timestampMs)
        for index in (0...5).reversed() {
            bytes[index] = UInt8(timestamp & 0xff)
            timestamp >>= 8
        }
        bytes[6] = 0x70 | UInt8(randomHigh >> 8)
        bytes[7] = UInt8(randomHigh & 0xff)
        bytes[8] = 0x80 | UInt8((randomLow >> 56) & 0x3f)
        for index in 9...15 {
            bytes[index] = UInt8((randomLow >> UInt64((15 - index) * 8)) & 0xff)
        }
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    static func reserve(
        timestampMs: Int64,
        count: Int = 1,
        previous: UUID?,
        entropy: () throws -> [UInt8] = secureEntropy
    ) throws -> [UUID] {
        guard (1...maxTimestampMs).contains(timestampMs), count > 0 else {
            throw AppError.invalidLocalClock
        }
        if let previous {
            let previousParts = try parts(of: previous)
            if timestampMs <= previousParts.timestampMs {
                return try sequential(
                    timestampMs: previousParts.timestampMs,
                    count: count,
                    afterHigh: previousParts.randomHigh,
                    afterLow: previousParts.randomLow
                )
            }
        }
        for _ in 0..<16 {
            let random = try entropy()
            guard random.count == 10 else { throw AppError.invalidLocalClock }
            let randomHigh = (
                UInt16(random[0]) << 8 | UInt16(random[1])
            ) & maxRandomHigh
            let randomLow = random[2...9].reduce(UInt64(0)) {
                ($0 << 8) | UInt64($1)
            } & maxRandomLow
            if let reserved = try? sequence(
                timestampMs: timestampMs,
                count: count,
                firstHigh: randomHigh,
                firstLow: randomLow
            ) {
                return reserved
            }
        }
        throw AppError.invalidLocalClock
    }

    static func payload(from identifier: String) -> UUID? {
        let stripped: Substring
        if identifier.hasPrefix("command-") {
            stripped = identifier.dropFirst(8)
        } else if identifier.hasPrefix("task-operation-") {
            stripped = identifier.dropFirst(15)
        } else if identifier.hasPrefix("duration-operation-") {
            stripped = identifier.dropFirst(19)
        } else {
            stripped = identifier[...]
        }
        guard let uuid = UUID(uuidString: String(stripped)), isValid(uuid) else {
            return nil
        }
        return uuid
    }

    static func isValid(_ uuid: UUID) -> Bool {
        (try? parts(of: uuid)) != nil
    }

    static func isLess(_ lhs: UUID, than rhs: UUID) -> Bool {
        let (lhsHigh, lhsLow) = words(of: lhs)
        let (rhsHigh, rhsLow) = words(of: rhs)
        return lhsHigh != rhsHigh ? lhsHigh < rhsHigh : lhsLow < rhsLow
    }

    private static func sequential(
        timestampMs: Int64,
        count: Int,
        afterHigh: UInt16,
        afterLow: UInt64
    ) throws -> [UUID] {
        var high = afterHigh
        var low = afterLow
        var result: [UUID] = []
        result.reserveCapacity(count)
        for _ in 0..<count {
            (high, low) = try increment(high: high, low: low)
            result.append(try make(
                timestampMs: timestampMs,
                randomHigh: high,
                randomLow: low
            ))
        }
        return result
    }

    private static func sequence(
        timestampMs: Int64,
        count: Int,
        firstHigh: UInt16,
        firstLow: UInt64
    ) throws -> [UUID] {
        var high = firstHigh
        var low = firstLow
        var result = [try make(
            timestampMs: timestampMs,
            randomHigh: high,
            randomLow: low
        )]
        result.reserveCapacity(count)
        for _ in 1..<count {
            (high, low) = try increment(high: high, low: low)
            result.append(try make(
                timestampMs: timestampMs,
                randomHigh: high,
                randomLow: low
            ))
        }
        return result
    }

    private static func increment(high: UInt16, low: UInt64) throws -> (UInt16, UInt64) {
        if low < maxRandomLow { return (high, low + 1) }
        guard high < maxRandomHigh else { throw AppError.invalidLocalClock }
        return (high + 1, 0)
    }

    static func secureEntropy() -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<10).map { _ in
            UInt8.random(in: .min ... .max, using: &generator)
        }
    }

    private static func words(of uuid: UUID) -> (UInt64, UInt64) {
        let value = uuid.uuid
        let high = (UInt64(value.0) << 56) | (UInt64(value.1) << 48)
            | (UInt64(value.2) << 40) | (UInt64(value.3) << 32)
            | (UInt64(value.4) << 24) | (UInt64(value.5) << 16)
            | (UInt64(value.6) << 8) | UInt64(value.7)
        let low = (UInt64(value.8) << 56) | (UInt64(value.9) << 48)
            | (UInt64(value.10) << 40) | (UInt64(value.11) << 32)
            | (UInt64(value.12) << 24) | (UInt64(value.13) << 16)
            | (UInt64(value.14) << 8) | UInt64(value.15)
        return (high, low)
    }
}
