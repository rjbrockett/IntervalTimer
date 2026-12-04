import Foundation

/// Rules for public @handles. Handles are case-insensitive and stored lowercase.
public enum HandleRules {
    public static let minLength = 3
    public static let maxLength = 20

    /// Names that would let someone impersonate the app or staff
    static let reserved: Set<String> = [
        "admin", "administrator", "support", "help", "official", "staff",
        "moderator", "intervaltimer", "interval_timer", "apple", "root", "system",
    ]

    public enum Problem: Equatable {
        case tooShort, tooLong, invalidCharacters, mustStartWithLetter
        case consecutivePeriods, endsWithPeriod, reserved

        public var message: String {
            switch self {
            case .tooShort: return "At least \(HandleRules.minLength) characters"
            case .tooLong: return "At most \(HandleRules.maxLength) characters"
            case .invalidCharacters: return "Only letters, numbers, _ and ."
            case .mustStartWithLetter: return "Must start with a letter"
            case .consecutivePeriods: return "Can't have two periods in a row"
            case .endsWithPeriod: return "Can't end with a period"
            case .reserved: return "This handle isn't available"
            }
        }
    }

    /// Lowercased, with a leading "@" and surrounding whitespace removed
    public static func normalize(_ input: String) -> String {
        var handle = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if handle.hasPrefix("@") { handle.removeFirst() }
        return handle
    }

    /// The first rule a normalized handle breaks, or nil if it's valid
    public static func problem(with handle: String) -> Problem? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789_.")
        if handle.count < minLength { return .tooShort }
        if handle.count > maxLength { return .tooLong }
        if !handle.allSatisfy(allowed.contains) { return .invalidCharacters }
        if let first = handle.first, !first.isLetter { return .mustStartWithLetter }
        if handle.contains("..") { return .consecutivePeriods }
        if handle.hasSuffix(".") { return .endsWithPeriod }
        if reserved.contains(handle) { return .reserved }
        return nil
    }

    public static func isValid(_ handle: String) -> Bool {
        problem(with: handle) == nil
    }
}
