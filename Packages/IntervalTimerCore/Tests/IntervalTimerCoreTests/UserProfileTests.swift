import Testing
import Foundation
import SwiftData
import IntervalTimerCore

@Suite("UserProfile")
struct UserProfileTests {

    private func makeContext() throws -> ModelContext {
        let container = try ModelContainer(for: Schema(versionedSchema: SchemaV5.self),
                                           configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        return ModelContext(container)
    }

    @Test("current(in:) creates one profile and returns the same one afterwards")
    func createsOnce() throws {
        let context = try makeContext()
        let first = try UserProfile.current(in: context)
        let second = try UserProfile.current(in: context)
        #expect(first.id == second.id)
        #expect(try context.fetch(FetchDescriptor<UserProfile>()).count == 1)
    }

    @Test("Duplicate profiles from sync are merged into the oldest")
    func mergesDuplicates() throws {
        let context = try makeContext()
        let older = UserProfile(createdAt: Date(timeIntervalSince1970: 100))
        older.profileName = "Roger"
        older.handle = "roger"
        let newer = UserProfile(createdAt: Date(timeIntervalSince1970: 200))
        newer.profileName = "Someone Else"
        newer.weightKg = 80
        newer.maxHeartRate = 188
        context.insert(newer)
        context.insert(older)
        try context.save()

        let profile = try UserProfile.current(in: context)
        #expect(profile.id == older.id)
        #expect(profile.profileName == "Roger")   // keeps the oldest's values
        #expect(profile.handle == "roger")
        #expect(profile.weightKg == 80)           // fills gaps from the newer copy
        #expect(profile.maxHeartRate == 188)
        #expect(try context.fetch(FetchDescriptor<UserProfile>()).count == 1)
    }

    @Test("Max heart rate: recorded value unless missing or below 220 − age")
    func effectiveMaxHeartRate() throws {
        let calendar = Calendar(identifier: .gregorian)
        let today = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 3)))
        let profile = UserProfile()
        #expect(profile.maxHeartRateForZones(on: today) == nil)

        // Only a birthday: estimate
        profile.birthDate = calendar.date(from: DateComponents(year: 1990, month: 6, day: 1))
        #expect(profile.age(on: today, calendar: calendar) == 36)
        #expect(profile.maxHeartRateForZones(on: today)?.bpm == 184)
        #expect(profile.maxHeartRateForZones(on: today)?.source == .estimated)

        // Recorded max above the estimate wins
        profile.maxHeartRate = 192
        #expect(profile.maxHeartRateForZones(on: today)?.bpm == 192)
        #expect(profile.maxHeartRateForZones(on: today)?.source == .recorded)

        // Recorded max below the estimate (only easy workouts so far): estimate
        profile.maxHeartRate = 160
        #expect(profile.effectiveMaxHeartRate(on: today) == 184)

        // Recorded max with no birthday
        profile.birthDate = nil
        #expect(profile.maxHeartRateForZones(on: today)?.bpm == 160)
        #expect(profile.maxHeartRateForZones(on: today)?.source == .recorded)
    }

    @Test("Initials come from up to two words of the profile name",
          arguments: [("Roger Brockett", "RB"), ("roger", "R"), ("Mary Jane Watson", "MJ"), ("", "?")])
    func initials(name: String, expected: String) {
        let profile = UserProfile()
        profile.profileName = name
        #expect(profile.initials == expected)
    }

    @Test("Units follow the region unless overridden")
    func units() {
        let us = Locale(identifier: "en_US")
        let uk = Locale(identifier: "en_GB")
        let de = Locale(identifier: "de_DE")
        #expect(!UnitsPreference.system.usesMetric(locale: us))
        #expect(UnitsPreference.system.usesMetric(locale: de))
        #expect(UnitsPreference.metric.usesMetric(locale: us))
        #expect(!UnitsPreference.imperial.usesMetric(locale: de))
        // The UK's system is mixed; anything other than the US system counts as metric
        #expect(UnitsPreference.system.usesMetric(locale: uk))
    }

    @Test("Biological sex and units round-trip through their raw storage")
    func typedAccessors() {
        let profile = UserProfile()
        #expect(profile.biologicalSex == nil)
        profile.biologicalSex = .female
        #expect(profile.biologicalSexRaw == "female")
        #expect(profile.unitsPreference == .system)
        profile.unitsPreference = .metric
        #expect(profile.unitsPreferenceRaw == "metric")
    }
}

@Suite("HandleRules")
struct HandleRulesTests {
    @Test("Normalizing lowercases and strips @ and whitespace")
    func normalize() {
        #expect(HandleRules.normalize("  @Roger_B ") == "roger_b")
    }

    @Test("Valid handles", arguments: ["rog", "roger", "roger_b", "roger.b", "r2d2", "abcdefghijklmnopqrst"])
    func valid(handle: String) {
        #expect(HandleRules.problem(with: handle) == nil)
    }

    @Test("Invalid handles report the broken rule", arguments: [
        ("ro", HandleRules.Problem.tooShort),
        ("abcdefghijklmnopqrstu", .tooLong),
        ("roger-b", .invalidCharacters),
        ("roger b", .invalidCharacters),
        ("rogér", .invalidCharacters),
        ("1roger", .mustStartWithLetter),
        ("_roger", .mustStartWithLetter),
        ("roger..b", .consecutivePeriods),
        ("roger.", .endsWithPeriod),
        ("admin", .reserved),
    ])
    func invalid(handle: String, expected: HandleRules.Problem) {
        #expect(HandleRules.problem(with: handle) == expected)
    }
}

@Suite("UnitsFormatting")
struct UnitsFormattingTests {
    @Test("Height formats in cm or feet and inches")
    func height() {
        #expect(UnitsFormatting.height(cm: 180.3, metric: true) == "180 cm")
        #expect(UnitsFormatting.height(cm: 180.3, metric: false) == "5′ 11″")
        #expect(UnitsFormatting.centimeters(feet: 5, inches: 11) == 180.34)
    }

    @Test("Weight converts between kg and lb")
    func weight() {
        #expect(UnitsFormatting.weight(kg: 80, metric: true) == "80 kg")
        #expect(UnitsFormatting.weight(kg: 80, metric: false) == "176 lb")
        let kg = UnitsFormatting.kilograms(fromDisplayValue: 176.37, metric: false)
        #expect(abs(kg - 80) < 0.01)
    }

    @Test("Distance and pace use km or miles")
    func distance() {
        #expect(UnitsFormatting.distance(meters: 1609.344, metric: false) == "1.00 mi")
        #expect(UnitsFormatting.distance(meters: 1200, metric: true) == "1.20 km")
        #expect(UnitsFormatting.meters(fromDisplayValue: 0.5, metric: false) == 804.672)
        #expect(UnitsFormatting.pace(meters: 1000, duration: 312, metric: true) == "5:12/km")
        #expect(UnitsFormatting.pace(meters: 0, duration: 312, metric: true) == nil)
    }
}
