import SwiftUI
import SwiftData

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

    private func delete(at offsets: IndexSet) {
        for index in offsets {
            modelContext.delete(records[index])
        }
        try? modelContext.save()
    }
}
