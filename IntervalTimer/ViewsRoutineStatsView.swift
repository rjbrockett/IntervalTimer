import SwiftUI
import SwiftData
import Charts
import IntervalTimerCore

/// Navigation value for a routine's stats page. Plain values (not the model)
/// so the route stays stable while the routine screen re-renders.
struct RoutineStatsRoute: Hashable {
    let templateID: UUID
    let routineName: String
}

/// Every time one routine has been run, newest first
struct RoutineStatsView: View {
    let routineName: String
    @Environment(\.modelContext) private var modelContext
    @Query private var records: [WorkoutRecord]

    init(route: RoutineStatsRoute) {
        routineName = route.routineName
        let templateID: UUID? = route.templateID
        _records = Query(
            filter: #Predicate<WorkoutRecord> { $0.templateID == templateID },
            sort: \WorkoutRecord.startedAt,
            order: .reverse
        )
    }

    var body: some View {
        List {
            if records.isEmpty {
                ContentUnavailableView(
                    "No Workouts Yet",
                    systemImage: "figure.run",
                    description: Text("Finish a workout of this routine to see its stats here.")
                )
                .listRowBackground(Color.clear)
            } else {
                averageHeartRateSection
                recoverySection

                Section("Workouts") {
                    ForEach(records) { record in
                        NavigationLink(value: record) {
                            WorkoutRecordRow(record: record, showsRoutineName: false)
                        }
                    }
                    .onDelete(perform: delete)
                }
            }
        }
        .navigationTitle(routineName)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    /// Heart rate averaged across every workout of this routine that recorded it.
    /// Work bands and round labels come from the most recent completed workout,
    /// since that best represents the routine's current structure.
    @ViewBuilder
    private var averageHeartRateSection: some View {
        let withHeartRate = records.filter { !$0.heartRateSamples.isEmpty }
        let samples = WorkoutReport.averageHeartRateSeries(withHeartRate)
        if samples.count >= 2,
           let reference = withHeartRate.first(where: { !$0.isPartial }) ?? withHeartRate.first {
            let report = WorkoutReport(record: reference)
            Section {
                HeartRateChartCard(
                    title: "Average Heart Rate",
                    caption: withHeartRate.count == 1
                        ? "From 1 workout"
                        : "Across \(withHeartRate.count) workouts",
                    samples: samples,
                    splits: report.splits,
                    rounds: report.rounds,
                    duration: reference.activeDuration
                )
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
        }
    }

    /// Average heart rate drop per rest, one point per workout, oldest first
    @ViewBuilder
    private var recoverySection: some View {
        let points: [RecoveryTrendCard.Point] = records.reversed().compactMap { record in
            guard let date = record.startedAt,
                  let recovery = WorkoutReport.averageRecovery(record) else { return nil }
            return RecoveryTrendCard.Point(id: record.id, date: date, bpm: recovery)
        }
        if !points.isEmpty {
            Section {
                RecoveryTrendCard(points: points)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
        }
    }

    private func delete(at offsets: IndexSet) {
        for index in offsets {
            modelContext.delete(records[index])
        }
        try? modelContext.save()
    }
}

// MARK: - Recovery Trend

/// How much heart rate drops during rests, workout by workout — a bigger
/// drop over time generally means better cardio fitness
struct RecoveryTrendCard: View {
    struct Point: Identifiable {
        let id: UUID
        let date: Date
        /// Average heart rate drop per rest in that workout
        let bpm: Double
    }

    /// Oldest first
    let points: [Point]

    /// "+6 BPM since first" — latest workout compared with the first
    private var change: String? {
        guard points.count >= 2, let first = points.first, let last = points.last else { return nil }
        let delta = Int((last.bpm - first.bpm).rounded())
        return "\(delta > 0 ? "+" : "")\(delta) BPM since first"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Recovery")
                        .font(.headline)
                    Text("Avg BPM drop per rest")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let change {
                    Text(change)
                        .font(.subheadline)
                        .foregroundStyle(change.hasPrefix("+") ? .green : .secondary)
                }
            }

            Chart(points) { point in
                if points.count > 1 {
                    LineMark(
                        x: .value("Date", point.date),
                        y: .value("Drop", point.bpm)
                    )
                    .foregroundStyle(.green)
                    .interpolationMethod(.monotone)
                }
                PointMark(
                    x: .value("Date", point.date),
                    y: .value("Drop", point.bpm)
                )
                .foregroundStyle(.green)
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3))
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) {
                    AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                }
            }
            .frame(height: 160)
            .accessibilityLabel("Recovery chart")
            .accessibilityValue(points.last.map { "Latest \(Int($0.bpm.rounded())) BPM drop per rest" } ?? "")
        }
        .padding(14)
        .background(ReportFormat.cardBackground, in: RoundedRectangle(cornerRadius: 14))
    }
}
