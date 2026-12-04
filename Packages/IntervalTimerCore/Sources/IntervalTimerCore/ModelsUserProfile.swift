import Foundation
import SwiftData

/// The user's own profile: public identity (profile name, @handle) plus private
/// health stats and preferences. Stored in the private SwiftData/CloudKit store,
/// so it syncs to the user's other devices (including the watch) but nobody else.
/// The public parts are mirrored to the CloudKit public database separately.
///
/// There should be one per user. Devices can each create one before iCloud
/// sync catches up, so always read it through `UserProfile.current(in:)`,
/// which keeps the oldest and merges/deletes extras.
@Model
public final class UserProfile {
    // CloudKit requires every attribute to be optional or have a default value.
    public var id: UUID = UUID()
    public var createdAt: Date?

    // MARK: Public identity
    /// Display name, not unique (e.g. "Roger Brockett")
    public var profileName: String = ""
    /// Claimed unique handle without the "@" (nil until set up)
    public var handle: String?
    /// Whether others can find this profile by searching
    public var isSearchable: Bool = true

    // MARK: Private health stats (all optional)
    public var heightCm: Double?
    public var weightKg: Double?
    public var birthDate: Date?
    /// Highest heart rate Apple Health recorded during a workout in the past
    /// 12 months (refreshed automatically; not user-entered)
    public var maxHeartRate: Int?
    /// Latest resting heart rate from Apple Health (refreshed automatically)
    public var restingHeartRate: Int?
    /// `BiologicalSex` raw value
    public var biologicalSexRaw: String?

    // MARK: Preferences
    /// `UnitsPreference` raw value
    public var unitsPreferenceRaw: String = UnitsPreference.system.rawValue

    public init(createdAt: Date? = Date()) {
        self.createdAt = createdAt
    }

    // MARK: - Typed accessors

    public var biologicalSex: BiologicalSex? {
        get { biologicalSexRaw.flatMap(BiologicalSex.init(rawValue:)) }
        set { biologicalSexRaw = newValue?.rawValue }
    }

    public var unitsPreference: UnitsPreference {
        get { UnitsPreference(rawValue: unitsPreferenceRaw) ?? .system }
        set { unitsPreferenceRaw = newValue.rawValue }
    }

    public var hasPublicIdentity: Bool {
        handle != nil
    }

    /// Up to two initials from the profile name ("Roger Brockett" → "RB")
    public var initials: String {
        let letters = profileName
            .split(whereSeparator: \.isWhitespace)
            .prefix(2)
            .compactMap(\.first)
        return letters.isEmpty ? "?" : String(letters).uppercased()
    }

    /// Age in whole years at `date`, if a birthday is set
    public func age(on date: Date = Date(), calendar: Calendar = .current) -> Int? {
        guard let birthDate else { return nil }
        return calendar.dateComponents([.year], from: birthDate, to: date).year
    }

    public enum MaxHeartRateSource: Equatable {
        /// Highest heart rate recorded in workouts over the past year
        case recorded
        /// 220 − age
        case estimated
    }

    /// Max heart rate to use for zones and where it came from: the recorded
    /// workout max, unless there's none or it's below the 220 − age estimate
    public func maxHeartRateForZones(on date: Date = Date()) -> (bpm: Int, source: MaxHeartRateSource)? {
        let estimate = age(on: date).flatMap { $0 > 0 ? 220 - $0 : nil }
        let recorded = maxHeartRate.flatMap { $0 > 0 ? $0 : nil }
        switch (recorded, estimate) {
        case let (recorded?, estimate?):
            return recorded >= estimate ? (recorded, .recorded) : (estimate, .estimated)
        case let (recorded?, nil):
            return (recorded, .recorded)
        case let (nil, estimate?):
            return (estimate, .estimated)
        case (nil, nil):
            return nil
        }
    }

    /// Max heart rate to use for zones (see `maxHeartRateForZones`)
    public func effectiveMaxHeartRate(on date: Date = Date()) -> Int? {
        maxHeartRateForZones(on: date)?.bpm
    }

    // MARK: - Single profile per user

    /// The user's profile, creating it if needed. If iCloud sync has produced
    /// more than one (e.g. iPhone and watch each made one), keeps the oldest,
    /// fills its empty fields from the others, and deletes the extras.
    @discardableResult
    public static func current(in context: ModelContext) throws -> UserProfile {
        let all = try context.fetch(FetchDescriptor<UserProfile>())
            .sorted { ($0.createdAt ?? .distantFuture) < ($1.createdAt ?? .distantFuture) }
        guard let primary = all.first else {
            let profile = UserProfile()
            context.insert(profile)
            try context.save()
            return profile
        }
        for extra in all.dropFirst() {
            primary.absorb(extra)
            context.delete(extra)
        }
        if all.count > 1 {
            try context.save()
        }
        return primary
    }

    /// The user's profile if one exists, without creating or merging anything
    /// (for read-only use, e.g. on the watch)
    public static func existing(in context: ModelContext) -> UserProfile? {
        (try? context.fetch(FetchDescriptor<UserProfile>()))?
            .min { ($0.createdAt ?? .distantFuture) < ($1.createdAt ?? .distantFuture) }
    }

    /// Fill this profile's empty fields from another copy
    private func absorb(_ other: UserProfile) {
        if profileName.isEmpty { profileName = other.profileName }
        if handle == nil { handle = other.handle }
        if heightCm == nil { heightCm = other.heightCm }
        if weightKg == nil { weightKg = other.weightKg }
        if birthDate == nil { birthDate = other.birthDate }
        if maxHeartRate == nil { maxHeartRate = other.maxHeartRate }
        if restingHeartRate == nil { restingHeartRate = other.restingHeartRate }
        if biologicalSexRaw == nil { biologicalSexRaw = other.biologicalSexRaw }
    }
}

public enum BiologicalSex: String, CaseIterable, Codable {
    case female, male, other

    public var displayName: String {
        switch self {
        case .female: return "Female"
        case .male: return "Male"
        case .other: return "Other"
        }
    }
}

public enum UnitsPreference: String, CaseIterable, Codable {
    /// Follow the device region (imperial in the US, metric elsewhere)
    case system, imperial, metric

    public var displayName: String {
        switch self {
        case .system: return "Automatic"
        case .imperial: return "Imperial (mi, ft, lb)"
        case .metric: return "Metric (km, cm, kg)"
        }
    }

    /// Whether to show metric units, resolving `.system` from the locale
    public func usesMetric(locale: Locale = .current) -> Bool {
        switch self {
        case .metric: return true
        case .imperial: return false
        case .system: return locale.measurementSystem != .us
        }
    }
}
