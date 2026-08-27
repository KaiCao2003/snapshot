import Foundation

public struct SnapshotDescriptor: Hashable, Sendable, Identifiable, Comparable, Codable {
    public let token: String
    public let date: Date

    public var id: String { token }

    public init(validating token: String) throws {
        let bytes = Array(token.utf8)
        guard bytes.count == 24,
              Array(bytes[0..<5]) == Array("@GMT-".utf8),
              bytes[9] == 0x2E,
              bytes[12] == 0x2E,
              bytes[15] == 0x2D,
              bytes[18] == 0x2E,
              bytes[21] == 0x2E else {
            throw SnapshotDescriptorError.invalidToken(token)
        }

        func number(_ range: Range<Int>) -> Int? {
            var result = 0
            for index in range {
                let byte = bytes[index]
                guard (0x30...0x39).contains(byte) else { return nil }
                result = (result * 10) + Int(byte - 0x30)
            }
            return result
        }

        guard let year = number(5..<9),
              let month = number(10..<12),
              let day = number(13..<15),
              let hour = number(16..<18),
              let minute = number(19..<21),
              let second = number(22..<24) else {
            throw SnapshotDescriptorError.invalidToken(token)
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        guard let date = calendar.date(from: components) else {
            throw SnapshotDescriptorError.invalidDate(token)
        }
        let roundTrip = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: date
        )
        guard roundTrip.year == year,
              roundTrip.month == month,
              roundTrip.day == day,
              roundTrip.hour == hour,
              roundTrip.minute == minute,
              roundTrip.second == second else {
            throw SnapshotDescriptorError.invalidDate(token)
        }

        self.token = token
        self.date = date
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.date == rhs.date { return lhs.token < rhs.token }
        return lhs.date < rhs.date
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(validating: container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(token)
    }
}

public enum SnapshotDescriptorError: Error, Equatable, LocalizedError, Sendable {
    case invalidToken(String)
    case invalidDate(String)

    public var errorDescription: String? {
        switch self {
        case .invalidToken: "The server returned a malformed snapshot identifier."
        case .invalidDate: "The server returned an impossible snapshot date."
        }
    }
}
