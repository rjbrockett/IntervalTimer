#if os(iOS)
import Foundation
import HealthKit
import IntervalTimerCore

/// Reads body stats and heart-rate data from Apple Health for the profile
enum HealthProfileImporter {
    struct Values {
        var heightCm: Double?
        var weightKg: Double?
        var birthDate: Date?
        var biologicalSex: BiologicalSex?

        var isEmpty: Bool {
            heightCm == nil && weightKg == nil && birthDate == nil
                && biologicalSex == nil
        }
    }

    /// Ask for read access and fetch the latest values. Missing values (or
    /// denied permissions — HealthKit doesn't reveal which) come back as nil.
    static func fetch() async -> Values {
        guard HKHealthStore.isHealthDataAvailable() else { return Values() }
        let store = HKHealthStore()
        let read: Set<HKObjectType> = [
            HKQuantityType(.height),
            HKQuantityType(.bodyMass),
            HKCharacteristicType(.dateOfBirth),
            HKCharacteristicType(.biologicalSex),
        ]
        do {
            try await store.requestAuthorization(toShare: [], read: read)
        } catch {
            return Values()
        }

        var values = Values()
        values.heightCm = await latest(.height, unit: .meterUnit(with: .centi), in: store)
        values.weightKg = await latest(.bodyMass, unit: .gramUnit(with: .kilo), in: store)
        if let components = try? store.dateOfBirthComponents() {
            values.birthDate = Calendar.current.date(from: components)
        }
        switch (try? store.biologicalSex())?.biologicalSex {
        case .female: values.biologicalSex = .female
        case .male: values.biologicalSex = .male
        case .other: values.biologicalSex = .other
        default: break
        }
        return values
    }

    /// Heart-rate values derived from Health data (not user-entered)
    struct HeartRates {
        /// Highest heart rate recorded during any workout in the past year
        var workoutMax: Int?
        /// Latest resting heart rate
        var resting: Int?
    }

    /// Read heart-rate values from Health. Quietly returns nils if Health
    /// isn't available or access was denied.
    static func fetchHeartRates() async -> HeartRates {
        guard HKHealthStore.isHealthDataAvailable() else { return HeartRates() }
        let store = HKHealthStore()
        let read: Set<HKObjectType> = [
            HKObjectType.workoutType(),
            HKQuantityType(.heartRate),
            HKQuantityType(.restingHeartRate),
        ]
        do {
            try await store.requestAuthorization(toShare: [], read: read)
        } catch {
            return HeartRates()
        }

        var rates = HeartRates()
        if let resting = await latest(.restingHeartRate, unit: .count().unitDivided(by: .minute()), in: store) {
            rates.resting = Int(resting.rounded())
        }

        // Highest per-workout max over the last 12 months, across all apps
        let yearAgo = Calendar.current.date(byAdding: .year, value: -1, to: Date()) ?? Date()
        let workouts = HKSampleQueryDescriptor(
            predicates: [.workout(HKQuery.predicateForSamples(withStart: yearAgo, end: nil))],
            sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)]
        )
        let heartRateType = HKQuantityType(.heartRate)
        let bpm = HKUnit.count().unitDivided(by: .minute())
        let maxima = ((try? await workouts.result(for: store)) ?? []).compactMap {
            $0.statistics(for: heartRateType)?.maximumQuantity()?.doubleValue(for: bpm)
        }
        if let highest = maxima.max() {
            rates.workoutMax = Int(highest.rounded())
        }
        return rates
    }

    /// Store derived heart rates on the profile (only overwrites with real data)
    static func apply(_ rates: HeartRates, to profile: UserProfile) {
        if let workoutMax = rates.workoutMax { profile.maxHeartRate = workoutMax }
        if let resting = rates.resting { profile.restingHeartRate = resting }
    }

    /// Fill the profile with every value Health had
    static func apply(_ values: Values, to profile: UserProfile) {
        if let heightCm = values.heightCm { profile.heightCm = heightCm }
        if let weightKg = values.weightKg { profile.weightKg = weightKg }
        if let birthDate = values.birthDate { profile.birthDate = birthDate }
        if let sex = values.biologicalSex { profile.biologicalSex = sex }
    }

    private static func latest(_ identifier: HKQuantityTypeIdentifier, unit: HKUnit,
                               in store: HKHealthStore) async -> Double? {
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: HKQuantityType(identifier))],
            sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)],
            limit: 1
        )
        return (try? await descriptor.result(for: store))?.first?.quantity.doubleValue(for: unit)
    }
}
#endif
