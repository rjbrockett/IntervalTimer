import SwiftUI
import SwiftData
import IntervalTimerCore

struct WorkoutSessionView: View {
    let template: WorkoutTemplate
    /// Set for a group workout: the timer follows the group via the iPhone
    let group: WatchGroupSession?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.usesMetric) private var usesMetric

    @State private var player: WorkoutPlayer
    @State private var healthKit: HealthKitManager
    @State private var recorder: WorkoutRecorder
    /// Set when the workout ends and its report was saved; shows the summary
    @State private var finishedRecord: WorkoutRecord?
    @State private var showingPauseOverlay = false
    @State private var showingAuthError = false
    /// Distance covered in the current interval
    @State private var distanceTracker = IntervalDistanceTracker()
    @State private var leadIn = LeadInCountdown()
    /// Pacing toward the current interval's distance goal
    @State private var pace = PaceGuide()
    /// Group workout: the recorder starts the first time the timer runs
    @State private var recordingStarted = false
    /// Group follower asked the leader for a break (until the timer changes)
    @State private var pauseRequested = false

    init(template: WorkoutTemplate, group: WatchGroupSession? = nil, player: WorkoutPlayer? = nil) {
        self.template = template
        self.group = group
        // Starts paused; the lead-in countdown (or the group) resumes it
        self._player = State(initialValue: player ?? WorkoutPlayer(template: template, startPaused: true))
        // Created together so the recorder reads metrics from this HealthKit
        // session (a group workout's session is already running)
        let healthKit = group?.healthKit ?? HealthKitManager()
        self._healthKit = State(initialValue: healthKit)
        self._recorder = State(initialValue: WorkoutRecorder(
            sources: .init(
                distance: { healthKit.distanceWalkingRunning },
                heartRate: { healthKit.currentHeartRate },
                calories: { healthKit.activeEnergyBurned },
                maxHeartRate: { healthKit.maxHeartRate }
            ),
            // Time in zones is always kept for the summary
            tracksZones: true
        ))
    }

    /// Speed up / on pace / ease off, for a timed interval with a distance goal
    private var paceStatus: PaceGuide.Status? {
        guard let step = player.currentStep, step.trackDistance, step.duration > 0,
              let goal = step.distanceGoal, player.state == .running else { return nil }
        return pace.status(distance: distanceTracker.distance(total: healthKit.distanceWalkingRunning),
                           elapsed: player.currentStepElapsed, duration: step.duration, goal: goal)
    }

    var body: some View {
        if let record = finishedRecord {
            WatchWorkoutSummaryView(record: record) {
                dismiss()
            }
        } else {
            workoutView
        }
    }

    private var workoutView: some View {
        ZStack {
            // Pace background: green on pace, orange speed up, blue ease off
            (paceStatus?.color.opacity(0.3) ?? .clear)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.5), value: paceStatus)

            // Main workout display
            mainWorkoutView

            // Pause overlay
            if showingPauseOverlay {
                pauseOverlay
            }

            if let group {
                groupOverlay(group)
            }

            // 3-2-1-GO lead-in
            if let count = leadIn.count {
                leadInOverlay(count: count)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            player.onEvent = { [recorder] event in
                WorkoutFeedback.handle(event)
                recorder.handle(event)
            }
            if group == nil {
                startWorkout()
            } else {
                healthKit.maxHeartRateOverride = UserProfile.existing(in: modelContext)?.effectiveMaxHeartRate()
                startGroupRecordingIfRunning()
            }
        }
        .onChange(of: group?.status?.scheduledStart) { _, start in
            // Everyone's 3-2-1 ends at the leader's scheduled start
            guard let start, group?.status?.hasStarted == false else { return }
            leadIn.run(goAt: start, onTick: { WorkoutFeedback.countdownTick() }) { WorkoutFeedback.go() }
        }
        .onDisappear {
            leadIn.cancel()
        }
        .onChange(of: player.state) { _, newState in
            pauseRequested = false
            if group != nil {
                // The group (leader) paused or resumed: follow along
                switch newState {
                case .running:
                    startGroupRecordingIfRunning()
                    healthKit.resumeWorkout()
                    withAnimation { showingPauseOverlay = false }
                case .paused where recordingStarted:
                    healthKit.pauseWorkout()
                    withAnimation { showingPauseOverlay = true }
                default:
                    break
                }
            }
            if newState == .ended {
                endWorkout()
            }
        }
        .onChange(of: player.currentStepIndex) { _, index in
            distanceTracker.reset(stepIndex: index, totalDistance: healthKit.distanceWalkingRunning)
            pace.reset()
        }
        .onChange(of: healthKit.distanceWalkingRunning) { _, total in
            pace.record(distance: distanceTracker.distance(total: total), elapsed: player.currentStepElapsed)
        }
        .onChange(of: distanceGoalReached) { _, reached in
            if reached {
                WorkoutFeedback.distanceGoalReached()
                // A manual interval with a distance goal ends when the goal is
                // reached (solo only; in a group the leader's phone decides)
                if group == nil, player.isCurrentStepUntimed, player.state == .running {
                    player.finishUntimedStep()
                }
            }
        }
        .alert("HealthKit Not Authorized", isPresented: $showingAuthError) {
            Button("OK") {
                dismiss()
            }
        } message: {
            Text("Please authorize HealthKit access in Settings to track your workout.")
        }
    }

    // MARK: - Main Workout View

    private var mainWorkoutView: some View {
        TabView {
            // Primary metrics page
            VStack(spacing: 2) {
                // Current interval name
                Text(player.currentStepName)
                    .font(.callout)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)

                // Countdown timer (or elapsed time for untimed steps)
                if player.isCurrentStepUntimed {
                    Text(formatTimeRemaining(player.currentStepElapsed))
                        .font(.system(size: 48, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    // Remaining time with the interval's total duration beside it
                    HStack(alignment: .lastTextBaseline, spacing: 1) {
                        // Rounded up so "3, 2, 1" on screen line up with the tick signals
                        Text(formatTimeRemaining(player.currentStepTimeRemaining.rounded(.up)))
                            .font(.system(size: 48, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(countdownColor)
                        Text("/" + formatTimeRemaining(player.currentStep?.duration ?? 0))
                            .font(.system(size: 13, weight: .medium, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                }

                // Distance (conditional)
                if player.currentStep?.trackDistance == true {
                    distanceView
                }

                // Info row: heart rate | elapsed | step counter
                HStack(spacing: 8) {
                    // Heart rate
                    HStack(spacing: 2) {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(.red)
                        Text("\(healthKit.currentHeartRate)")
                            .font(.system(size: 11, weight: .semibold))
                            .monospacedDigit()
                    }

                    Text("·")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)

                    // Elapsed time
                    Text(formatElapsedTime(player.elapsedTotal))
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.yellow)

                    Text("·")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)

                    // Step counter
                    Text("\(player.currentStepIndex + 1)/\(player.totalSteps)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                // Next interval
                HStack(spacing: 4) {
                    Text("NEXT")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                    Text(player.nextStepName ?? "Last Step")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(player.nextStepName == nil ? .secondary : .primary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                // Control buttons
                controlButtons
            }
            .padding(.horizontal, 8)
            .overlay(alignment: .trailing) {
                // Pace: a narrow column on the right edge (the page is full)
                if let status = paceStatus {
                    paceColumn(status)
                }
            }
            .padding(.top, 2)
            .padding(.bottom, 4)

            // Secondary metrics page
            ScrollView {
                VStack(spacing: 12) {
                    // Calories
                    VStack(spacing: 2) {
                        Text("CALORIES")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text("\(Int(healthKit.activeEnergyBurned))")
                                .font(.system(size: 40, weight: .bold, design: .rounded))
                                .monospacedDigit()
                            Text("KCAL")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Divider()

                    // Heart rate detail
                    VStack(spacing: 2) {
                        Text("HEART RATE")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text("\(healthKit.currentHeartRate)")
                                .font(.system(size: 40, weight: .bold, design: .rounded))
                                .monospacedDigit()
                            Text("BPM")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Divider()

                    // Total distance
                    VStack(spacing: 2) {
                        Text("DISTANCE")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(String(format: "%.2f", UnitsFormatting.distanceValue(meters: healthKit.distanceWalkingRunning,
                                                                                    metric: usesMetric)))
                                .font(.system(size: 40, weight: .bold, design: .rounded))
                                .monospacedDigit()
                            Text(UnitsFormatting.distanceUnit(metric: usesMetric).uppercased())
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Divider()

                    // Elapsed time
                    VStack(spacing: 2) {
                        Text("ELAPSED")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(formatElapsedTime(player.elapsedTotal))
                            .font(.title2)
                            .fontWeight(.bold)
                            .monospacedDigit()
                    }
                }
                .padding(.horizontal)
                .padding(.top, 8)
            }
        }
        .tabViewStyle(.page)
    }

    // MARK: - Pace

    /// ▲/✓/▼ with the current pace stacked underneath ("9:42" over "/mi")
    private func paceColumn(_ status: PaceGuide.Status) -> some View {
        VStack(spacing: 1) {
            Image(systemName: status.symbol)
                .font(.system(size: 11, weight: .bold))
            if let secondsPerUnit = pace.pace(metric: usesMetric) {
                Text(TimeFormatter.formatClock(secondsPerUnit))
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text("/" + UnitsFormatting.distanceUnit(metric: usesMetric))
                    .font(.system(size: 8))
            }
        }
        .foregroundStyle(status.color)
        .frame(width: 26)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(status.accessibilityText)
    }

    // MARK: - Control Buttons

    @ViewBuilder
    private var controlButtons: some View {
        if let group, group.status?.isLeader != true {
            // Followers can't control the timer, only ask for a break
            Button {
                pauseRequested = true
                group.send(.requestPause)
            } label: {
                Label(pauseRequested ? "Asked" : "Pause for Me",
                      systemImage: pauseRequested ? "checkmark" : "hand.raised.fill")
                    .font(.system(size: 14, weight: .semibold))
            }
            .disabled(pauseRequested || player.state != .running)
        } else {
            timerButtons
        }
    }

    private var timerButtons: some View {
        HStack(spacing: 12) {
            // Previous (long press to avoid accidental skips)
            HoldToActivateButton(
                systemImage: "backward.fill",
                label: "Previous",
                font: .system(size: 14),
                width: 36, height: 36,
                shape: Capsule()
            ) {
                if let group {
                    group.send(.previous)
                } else {
                    player.skipToPrevious()
                }
                // Restarting or going back starts a fresh distance count
                distanceTracker.reset(stepIndex: player.currentStepIndex,
                                      totalDistance: healthKit.distanceWalkingRunning)
                pace.reset()
            }

            // Play / Pause
            Button {
                if player.state == .running {
                    if let group {
                        group.send(.pause)
                        return
                    }
                    player.pause()
                    healthKit.pauseWorkout()
                    withAnimation {
                        showingPauseOverlay = true
                    }
                } else if player.state == .paused {
                    resumeWithLeadIn()
                }
            } label: {
                Image(systemName: player.state == .running ? "pause.fill" : "play.fill")
                    .font(.system(size: 18))
                    .frame(width: 44, height: 36)
            }
            .buttonStyle(.borderedProminent)
            .tint(player.state == .running ? .orange : .green)

            // Next (long press to avoid accidental skips)
            HoldToActivateButton(
                systemImage: "forward.fill",
                label: "Next",
                font: .system(size: 14),
                width: 36, height: 36,
                shape: Capsule()
            ) {
                if let group {
                    group.send(.next)
                } else {
                    player.skipToNext()
                }
            }
        }
    }

    // MARK: - Countdown Color

    private var countdownColor: Color {
        let remaining = player.currentStepTimeRemaining
        if remaining <= 3 {
            return .red
        } else if remaining <= 10 {
            return .orange
        }
        return .orange
    }

    // MARK: - Distance Views

    /// The distance goal from the current step's block, if any
    private var currentDistanceGoal: Double? {
        player.currentStep?.distanceGoal
    }

    /// True once the current interval's distance reaches its goal
    private var distanceGoalReached: Bool {
        distanceTracker.goalReached(goal: currentDistanceGoal,
                                    currentStepIndex: player.currentStepIndex,
                                    total: healthKit.distanceWalkingRunning)
    }

    @ViewBuilder
    private var distanceView: some View {
        // Distance covered during the current interval only
        let distance = UnitsFormatting.distanceValue(meters: distanceTracker.distance(total: healthKit.distanceWalkingRunning),
                                                     metric: usesMetric)
        let unit = UnitsFormatting.distanceUnit(metric: usesMetric)
        VStack(spacing: 2) {
            Image(systemName: "figure.run")
                .font(.caption)
                .foregroundStyle(.green)
            if let goal = currentDistanceGoal, goal > 0 {
                let goalValue = UnitsFormatting.distanceValue(meters: goal, metric: usesMetric)
                Text(String(format: "%.2f / %.2f %@", distance, goalValue, unit))
                    .font(.caption)
                    .fontWeight(.semibold)
                    .monospacedDigit()
            } else {
                Text(String(format: "%.2f %@", distance, unit))
                    .font(.caption)
                    .fontWeight(.semibold)
                    .monospacedDigit()
            }
        }
    }

    // MARK: - Pause Overlay

    private var pauseOverlay: some View {
        ZStack {
            Color.black.opacity(0.95)
                .ignoresSafeArea()

            VStack(spacing: 16) {
                Text("PAUSED")
                    .font(.title3)
                    .fontWeight(.bold)
                    .foregroundStyle(.orange)

                if let group, group.status?.isLeader != true {
                    // Follower: only the leader resumes
                    Text("Paused by \(group.status?.leaderName ?? "the leader")")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button(role: .destructive) {
                        group.send(.leave)
                        player.end()
                    } label: {
                        Label("Leave", systemImage: "rectangle.portrait.and.arrow.right")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button(action: {
                        resumeWithLeadIn()
                    }) {
                        Label("Resume", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)

                    Button(role: .destructive, action: {
                        if let group {
                            group.send(.end)
                        } else {
                            player.end()
                        }
                    }) {
                        Label(group == nil ? "End Workout" : "End for All", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding()
        }
        .gesture(resumeSwipeGesture)
    }

    // MARK: - Gestures

    private var resumeSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 30)
            .onEnded { value in
                if value.translation.width < -50 {
                    // Swipe left -> resume
                    resumeWithLeadIn()
                }
            }
    }

    // MARK: - Lead-In Countdown

    private func leadInOverlay(count: Int) -> some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            Text(count > 0 ? "\(count)" : "GO")
                .font(.system(size: count > 0 ? 90 : 60, weight: .bold, design: .rounded))
                .foregroundStyle(count > 0 ? Color.white : Color.green)
                .contentTransition(.numericText(countsDown: true))
        }
        .transition(.opacity)
        .accessibilityLabel(count > 0 ? "\(count)" : "Go")
    }

    /// Show 3-2-1-GO with a tick on each number, then run `onGo`
    private func runLeadIn(onGo: @escaping () -> Void) {
        leadIn.run(onTick: { WorkoutFeedback.countdownTick() }) {
            WorkoutFeedback.go()
            onGo()
        }
    }

    private func resumeWithLeadIn() {
        guard player.state == .paused else { return }
        withAnimation {
            showingPauseOverlay = false
        }
        runLeadIn {
            if let group {
                // The group resumes; this watch follows the phone's timing
                group.send(.resume)
            } else {
                player.resume()
                healthKit.resumeWorkout()
            }
        }
    }

    // MARK: - Workout Lifecycle

    private func startWorkout() {
        // Zones use the profile's max heart rate (synced from iPhone) when set
        healthKit.maxHeartRateOverride = UserProfile.existing(in: modelContext)?.effectiveMaxHeartRate()
        Task {
            do {
                if !healthKit.isAuthorized {
                    try await healthKit.requestAuthorization()
                }
            } catch {
                showingAuthError = true
                return
            }
            // Start the HealthKit session and timer together on "GO"
            runLeadIn {
                do {
                    try healthKit.startWorkout()
                    player.resume()
                    recorder.begin()
                    recorder.startSampling(
                        isRunning: { player.state == .running },
                        activeElapsed: { player.elapsedTotal }
                    )
                } catch {
                    showingAuthError = true
                }
            }
        }
    }

    /// Save the workout report, close the HealthKit session, and show the
    /// summary (or just close if the workout ended before it really started)
    private func endWorkout() {
        if let group {
            endGroupWorkout(group)
            return
        }
        let record = recorder.makeRecord(
            template: template,
            deviceName: "Apple Watch",
            activeDuration: player.elapsedTotal,
            isPartial: !player.didComplete
        )
        if let record {
            modelContext.insert(record)
            try? modelContext.save()
        }

        Task {
            do {
                try await healthKit.endWorkout()
            } catch {
                print("Failed to end workout: \(error)")
            }
            await MainActor.run {
                if let record {
                    finishedRecord = record
                } else {
                    dismiss()
                }
            }
        }
    }

    // MARK: - Group Workout

    /// Start recording the first time the group's timer runs on this watch
    /// (at GO, or right away for a watch that connected late)
    private func startGroupRecordingIfRunning() {
        guard group != nil, !recordingStarted, player.state == .running else { return }
        recordingStarted = true
        recorder.begin()
        recorder.startSampling(
            isRunning: { player.state == .running },
            activeElapsed: { player.elapsedTotal }
        )
    }

    private func endGroupWorkout(_ group: WatchGroupSession) {
        recorder.group = group.status?.groupInfo
        let record = recorder.makeRecord(
            template: template,
            deviceName: "Apple Watch",
            activeDuration: player.elapsedTotal,
            isPartial: !player.didComplete
        )
        Task {
            if group.status?.watchKeepsRecord == true {
                // Connected before the start: this watch keeps the record
                // and saves the workout to Health
                if let record {
                    record.templateID = localTemplateID(group)
                    modelContext.insert(record)
                    try? modelContext.save()
                }
                try? await healthKit.endWorkout()
            } else {
                // Joined late: the phone has the whole workout and splices
                // this watch's data into its record
                if let record { await group.sendPartialRecord(record) }
                healthKit.discardWorkout()
            }
            if let record {
                finishedRecord = record
            } else {
                dismiss()
            }
        }
    }

    /// The watch's own copy of the group's routine (synced from iPhone), if any
    private func localTemplateID(_ group: WatchGroupSession) -> UUID? {
        guard let recordName = group.recordName else { return nil }
        let descriptor = FetchDescriptor<WorkoutTemplate>(
            predicate: #Predicate { $0.sourceRecordName == recordName || $0.publishedRecordName == recordName }
        )
        return (try? modelContext.fetch(descriptor).first)?.id
    }

    /// Lobby before the start, and group notices during it
    @ViewBuilder
    private func groupOverlay(_ group: WatchGroupSession) -> some View {
        let status = group.status
        if status?.hasStarted != true, leadIn.count == nil {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 10) {
                    Text(template.name)
                        .font(.headline)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    Label("\(status?.participantCount ?? 1)", systemImage: "person.2.fill")
                        .foregroundStyle(.secondary)
                    if status?.isLeader == true {
                        Button("Start") { group.send(.start) }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)
                            .disabled(status?.phase != .lobby)
                    } else {
                        Text("Waiting for \(status?.leaderName ?? "the leader")…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding()
            }
        } else if let status, status.isLeader, !status.pauseRequestNames.isEmpty {
            VStack {
                Button {
                    group.send(.pause)
                    group.send(.dismissPauseRequests)
                } label: {
                    Label("\(status.pauseRequestNames.joined(separator: ", ")) needs a break",
                          systemImage: "hand.raised.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(2)
                }
                .tint(.orange)
                Spacer()
            }
        } else if let status, !status.isLeader, status.isLeaderMissing {
            VStack {
                Button("Take Control") { group.send(.takeControl) }
                    .font(.system(size: 13, weight: .semibold))
                    .tint(.orange)
                Spacer()
            }
        }
    }

    // MARK: - Formatters

    private func formatElapsedTime(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%d:%02d", mins, secs)
    }

    private func formatTimeRemaining(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        if mins > 0 {
            return String(format: "%d:%02d", mins, secs)
        } else {
            return String(format: "%d", secs)
        }
    }
}

#Preview {
    WorkoutSessionView(
        template: WorkoutTemplate(
            name: "Test Workout",
            blocks: [
                IntervalBlock(
                    name: "Main",
                    repeatCount: 2,
                    sortOrder: 0,
                    intervals: [
                        IntervalItem(name: "Sprint", duration: 30, sortOrder: 0),
                        IntervalItem(name: "Rest", duration: 30, sortOrder: 1)
                    ]
                )
            ]
        )
    )
}
