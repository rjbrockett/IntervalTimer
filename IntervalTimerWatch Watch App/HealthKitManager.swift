import Foundation
import HealthKit
import Observation
import IntervalTimerCore

@Observable
final class HealthKitManager: NSObject {
    private let healthStore = HKHealthStore()
    private var workoutSession: HKWorkoutSession?
    private var workoutBuilder: HKLiveWorkoutBuilder?

    private(set) var isAuthorized = false
    private(set) var currentHeartRate: Int = 0
    private(set) var activeEnergyBurned: Double = 0
    private(set) var distanceWalkingRunning: Double = 0  // in meters
    /// Max heart rate for zones: the profile's value (measured, or 220 − age
    /// from the profile birthday) when set, otherwise 220 − age from Health
    var maxHeartRate: Int { maxHeartRateOverride ?? healthMaxHeartRate }
    /// From the user's profile; set before the workout starts
    var maxHeartRateOverride: Int?
    private var healthMaxHeartRate: Int = 0  // 220 - age, or 0 if unavailable
    /// Messages from the iPhone over the mirrored session (group workouts)
    @ObservationIgnored var onRemoteData: (([Data]) -> Void)?

    // Request authorization
    func requestAuthorization() async throws {
        guard HKHealthStore.isHealthDataAvailable() else {
            throw HealthKitError.notAvailable
        }

        let typesToShare: Set<HKSampleType> = [
            HKObjectType.workoutType()
        ]

        let typesToRead: Set<HKObjectType> = [
            HKObjectType.quantityType(forIdentifier: .heartRate)!,
            HKObjectType.quantityType(forIdentifier: .activeEnergyBurned)!,
            HKObjectType.quantityType(forIdentifier: .distanceWalkingRunning)!,
            HKObjectType.characteristicType(forIdentifier: .dateOfBirth)!
        ]

        try await healthStore.requestAuthorization(toShare: typesToShare, read: typesToRead)
        isAuthorized = true
        loadMaxHeartRate()
    }

    /// Calculates max heart rate from user's date of birth using the formula: 220 - age
    private func loadMaxHeartRate() {
        guard let dateOfBirth = try? healthStore.dateOfBirthComponents(),
              let birthDate = Calendar.current.date(from: dateOfBirth) else {
            return
        }
        let age = Calendar.current.dateComponents([.year], from: birthDate, to: Date()).year ?? 0
        if age > 0 {
            healthMaxHeartRate = 220 - age
        }
    }

    /// Returns the current heart rate zone (1-5) based on percentage of max heart rate.
    /// Returns nil if max heart rate is unavailable or heart rate is 0.
    var currentHeartRateZone: HeartRateZone? {
        guard maxHeartRate > 0, currentHeartRate > 0 else { return nil }
        let percentage = Double(currentHeartRate) / Double(maxHeartRate) * 100
        return HeartRateZone.from(percentage: percentage)
    }

    // Start workout session
    func startWorkout(activityType: HKWorkoutActivityType = .running) throws {
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = activityType
        configuration.locationType = .outdoor

        let session = try HKWorkoutSession(healthStore: healthStore, configuration: configuration)
        let builder = session.associatedWorkoutBuilder()

        builder.dataSource = HKLiveWorkoutDataSource(
            healthStore: healthStore,
            workoutConfiguration: configuration
        )

        session.delegate = self
        builder.delegate = self

        self.workoutSession = session
        self.workoutBuilder = builder

        let startDate = Date()
        session.startActivity(with: startDate)
        builder.beginCollection(withStart: startDate) { success, error in
            if let error = error {
                print("Failed to begin collection: \(error.localizedDescription)")
            }
        }
    }

    /// Mirror the running session to the iPhone so the two can exchange
    /// messages (group workouts)
    func startMirroring() async throws {
        try await workoutSession?.startMirroringToCompanionDevice()
    }

    func sendToPhone(_ data: Data) async {
        try? await workoutSession?.sendToRemoteWorkoutSession(data: data)
    }

    /// End without saving to Health (a late watch in a group workout: the
    /// iPhone's workout is the Health entry)
    func discardWorkout() {
        workoutSession?.end()
        workoutBuilder?.discardWorkout()
        workoutSession = nil
        workoutBuilder = nil
    }

    func pauseWorkout() {
        workoutSession?.pause()
    }

    func resumeWorkout() {
        workoutSession?.resume()
    }

    func endWorkout() async throws {
        guard let session = workoutSession, let builder = workoutBuilder else {
            return
        }

        session.end()

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            builder.endCollection(withEnd: Date()) { success, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            builder.finishWorkout { workout, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }

        workoutSession = nil
        workoutBuilder = nil
    }
}

// MARK: - HKWorkoutSessionDelegate

extension HealthKitManager: HKWorkoutSessionDelegate {
    func workoutSession(_ workoutSession: HKWorkoutSession,
                       didChangeTo toState: HKWorkoutSessionState,
                       from fromState: HKWorkoutSessionState,
                       date: Date) {
        // Handle state changes if needed
    }

    func workoutSession(_ workoutSession: HKWorkoutSession,
                       didFailWithError error: Error) {
        print("Workout session failed: \(error.localizedDescription)")
    }

    func workoutSession(_ workoutSession: HKWorkoutSession,
                        didReceiveDataFromRemoteWorkoutSession data: [Data]) {
        onRemoteData?(data)
    }
}

// MARK: - HKLiveWorkoutBuilderDelegate

extension HealthKitManager: HKLiveWorkoutBuilderDelegate {
    func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder,
                       didCollectDataOf collectedTypes: Set<HKSampleType>) {
        for type in collectedTypes {
            guard let quantityType = type as? HKQuantityType else { continue }

            if quantityType == HKQuantityType.quantityType(forIdentifier: .heartRate) {
                if let statistics = workoutBuilder.statistics(for: quantityType),
                   let mostRecentQuantity = statistics.mostRecentQuantity() {
                    let heartRateUnit = HKUnit.count().unitDivided(by: .minute())
                    let value = mostRecentQuantity.doubleValue(for: heartRateUnit)
                    currentHeartRate = Int(value)
                }
            }

            if quantityType == HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned) {
                if let statistics = workoutBuilder.statistics(for: quantityType),
                   let sumQuantity = statistics.sumQuantity() {
                    activeEnergyBurned = sumQuantity.doubleValue(for: .kilocalorie())
                }
            }

            if quantityType == HKQuantityType.quantityType(forIdentifier: .distanceWalkingRunning) {
                if let statistics = workoutBuilder.statistics(for: quantityType),
                   let sumQuantity = statistics.sumQuantity() {
                    distanceWalkingRunning = sumQuantity.doubleValue(for: .meter())
                }
            }
        }
    }

    func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {
        // Handle workout events if needed
    }
}

// MARK: - Error

enum HealthKitError: Error {
    case notAvailable
}
