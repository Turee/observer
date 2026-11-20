import Foundation

/// A profile identifier: a non-empty slug of `[a-z0-9-]`, at most 64 characters.
/// Construction validates, so a `ProfileID` is always safe to use as a path component.
public struct ProfileID: RawRepresentable, Hashable, Sendable, Codable, Comparable,
    CustomStringConvertible
{
    public let rawValue: String

    public init(_ value: String) throws {
        guard Self.isValid(value) else { throw ObserverError.invalidProfileID(value) }
        rawValue = value
    }

    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    /// For compile-time constants known to be valid.
    init(constant: String) {
        assert(Self.isValid(constant))
        rawValue = constant
    }

    public static func isValid(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 64
            && value.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        try self.init(value)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func < (lhs: ProfileID, rhs: ProfileID) -> Bool { lhs.rawValue < rhs.rawValue }
    public var description: String { rawValue }
}

/// A session identifier and directory name: `<yyyyMMdd-HHmmss>-<kind>-<shortid>`.
/// Validation allows only `[A-Za-z0-9-]`, so it can never escape the sessions directory.
public struct SessionID: RawRepresentable, Hashable, Sendable, Codable, Comparable,
    CustomStringConvertible
{
    public let rawValue: String

    public init(_ value: String) throws {
        guard Self.isValid(value) else { throw ObserverError.invalidSessionID(value) }
        rawValue = value
    }

    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    /// Builds a new id from a start time (local time zone), a kind and a random short id.
    public static func make(startedAt: Date, kind: SessionKind, shortID: String? = nil) -> SessionID {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let random = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased()
        let allowed = String(String.UnicodeScalarView((shortID ?? "").unicodeScalars.filter { Self.isAllowed($0) }))
        let short = allowed.isEmpty ? random : allowed
        let value = "\(formatter.string(from: startedAt))-\(kind.rawValue)-\(short)"
        return SessionID(rawValue: value) ?? SessionID(validated: "\(formatter.string(from: startedAt))-\(kind.rawValue)-\(random)")
    }

    /// Every component is built from `[A-Za-z0-9-]`, so the value is valid.
    private init(validated value: String) {
        assert(Self.isValid(value))
        rawValue = value
    }

    private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar) || scalar == "-"
    }

    public static func isValid(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 128 && !value.hasPrefix("-")
            && value.unicodeScalars.allSatisfy {
                ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "-"
            }
    }

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        try self.init(value)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func < (lhs: SessionID, rhs: SessionID) -> Bool { lhs.rawValue < rhs.rawValue }
    public var description: String { rawValue }
}
