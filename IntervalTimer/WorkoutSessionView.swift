import SwiftUI
import SwiftData
import IntervalTimerCore

struct WorkoutSessionView: View {
    let template: WorkoutTemplate
    /// Set for a live group workout: the timer follows (or, as leader, drives) the group
    let group: GroupSessionController?
    /// The saved routine the record belongs to, when `template` is a temporary copy
    let recordTemplate: WorkoutTemplate?
    /// Offered on the summary after a group workout (keep the leader's routine)
    let saveRoutine: SaveRoutineAction?
    /// Called when the workout itself closes, before the summary (leave the group session)
    let onClose: (() -> Void)?

    /// This person's Apple Watch during a group workout (iPhone only)
    let watch: (any GroupWatchRecording)?

    /// A button on the post-workout summary that saves the group's routine
    struct SaveRoutineAction {
        let title: String
        /// Saves and returns the new routine's ID
        let save: () -> UUID?
    }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    
    @State private var player: WorkoutPlayer
    @State private var showingEndConfirmation = false
    @State private var locationManager: LocationManager
    @State private var recorder: WorkoutRecorder
    /// Set when the workout ends and its report was saved; shows the summary
    @State private var finishedRecord: WorkoutRecord?
    /// Distance covered in the current interval
    @State private var distanceTracker = IntervalDistanceTracker()
    @State private var feedback = WorkoutFeedback()
    @State private var leadIn = LeadInCountdown()
    /// Pacing toward the current interval's distance goal
    @State private var pace = PaceGuide()
    @State private var showingParticipants = false
    /// Title of `saveRoutine` once used, to show it's done
    @State private var savedRoutine = false
    /// The watch saved this person's record (group workout), so the phone didn't
    @State private var recordedOnWatch = false
    /// A follower asked the leader for a break (until the timer state changes)
    @State private var pauseRequested = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.usesMetric) private var usesMetric
    #if os(iOS)
    /// HealthKit workout session (iOS 26+): keeps the workout running while
    /// locked and saves it to Health
    @State private var phoneSession: PhoneWorkoutSession
    /// Prevent auto-lock during workouts (remembered between workouts)
    @AppStorage("keepScreenOnDuringWorkouts") private var keepScreenOn = false
    #endif
    
    private static var saveRoutinePlacement: ToolbarItemPlacement {
        #if os(iOS)
        .bottomBar
        #else
        .automatic
        #endif
    }
    
    private var isFollower: Bool {
        group?.role == .follower
    }
    
    /// Whether any interval in this template tracks distance
    private var anyIntervalTracksDistance: Bool {
        (template.blocks ?? []).contains { block in
            (block.intervals ?? []).contains { $0.trackDistance }
        }
    }
    
    /// Distance covered during the current interval only, in km or mi
    private var intervalDistance: Double {
        UnitsFormatting.distanceValue(meters: distanceTracker.distance(total: locationManager.totalDistance),
                                      metric: usesMetric)
    }
    
    /// Speed up / on pace / ease off, for a timed interval with a distance goal
    private var paceStatus: PaceGuide.Status? {
        guard let step = player.currentStep, step.trackDistance, step.duration > 0,
              let goal = step.distanceGoal, player.state == .running else { return nil }
        return pace.status(distance: distanceTracker.distance(total: locationManager.totalDistance),
                           elapsed: player.currentStepElapsed, duration: step.duration, goal: goal)
    }
    
    /// True once the current interval's distance reaches its goal
    private var distanceGoalReached: Bool {
        distanceTracker.goalReached(goal: player.currentStep?.distanceGoal,
                                    currentStepIndex: player.currentStepIndex,
                                    total: locationManager.totalDistance)
    }
    
    init(template: WorkoutTemplate, group: GroupSessionController? = nil, recordTemplate: WorkoutTemplate? = nil,
         watch: (any GroupWatchRecording)? = nil, saveRoutine: SaveRoutineAction? = nil, onClose: (() -> Void)? = nil) {
        self.template = template
        self.group = group
        self.watch = watch
        self.recordTemplate = recordTemplate
        self.saveRoutine = saveRoutine
        self.onClose = onClose
        // Starts paused; the lead-in countdown (or the group's start) resumes it
        self._player = State(initialValue: group?.player ?? WorkoutPlayer(template: template, startPaused: true))
        // Created together so the recorder reads distance from this location manager
        let locationManager = LocationManager()
        self._locationManager = State(initialValue: locationManager)
        // GPS only runs for routines with a distance-tracking interval; otherwise
        // report no distance rather than 0 (so rests don't record "0 m moved")
        let usesGPS = (template.blocks ?? []).contains { block in
            (block.intervals ?? []).contains { $0.trackDistance }
        }
        #if os(iOS)
        // Created together so the recorder reads the session's calorie estimate
        let phoneSession = PhoneWorkoutSession()
        self._phoneSession = State(initialValue: phoneSession)
        let calories: () -> Double? = { phoneSession.activeCalories }
        #else
        let calories: () -> Double? = { nil }
        #endif
        self._recorder = State(initialValue: WorkoutRecorder(
            sources: .init(distance: { usesGPS ? locationManager.totalDistance : nil },
                           calories: calories),
            tracksZones: false
        ))
    }
    
    var body: some View {
        if recordedOnWatch {
            recordedOnWatchView
        } else if let record = finishedRecord {
            NavigationStack {
                WorkoutSummaryView(record: record)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { close() }
                        }
                        if let saveRoutine {
                            ToolbarItem(placement: Self.saveRoutinePlacement) {
                                Button {
                                    if let id = saveRoutine.save() {
                                        record.templateID = id
                                        try? modelContext.save()
                                    }
                                    savedRoutine = true
                                } label: {
                                    Label(savedRoutine ? "Saved" : saveRoutine.title,
                                          systemImage: savedRoutine ? "checkmark" : "square.and.arrow.down")
                                }
                                .disabled(savedRoutine)
                            }
                        }
                    }
            }
        } else {
            workoutView
        }
    }
    
    private var workoutView: some View {
        VStack(spacing: 0) {
            // Top bar with elapsed time and end button
            topBar
            
            Divider()
            
            if let group {
                groupBanner(group)
            }
            
            // Main content
            VStack(spacing: 24) {
                Spacer()
                
                // Current interval
                currentIntervalSection
                
                // Countdown timer
                countdownSection
                
                // Pace toward the distance goal
                if let status = paceStatus {
                    paceLabel(status)
                }
                
                // Distance (if tracking)
                if player.currentStep?.trackDistance == true {
                    distanceSection
                }
                
                // Next up
                nextUpSection
                
                Spacer()
                
                // Controls
                controlsSection
                
                // Progress
                progressBar
            }
            .padding()
        }
        .background {
            // Pace tint: green on pace, orange speed up, blue ease off
            ZStack {
                #if os(iOS)
                Color(.systemBackground)
                #else
                Color(nsColor: .windowBackgroundColor)
                #endif
                paceStatus?.color.opacity(0.15)
            }
            .ignoresSafeArea()
            .animation(.easeInOut(duration: 0.5), value: paceStatus)
        }
        .overlay {
            if let group, !group.hasStarted, leadIn.count == nil {
                groupLobby(group)
            }
            // 3-2-1-GO lead-in
            if let count = leadIn.count {
                leadInOverlay(count: count)
            }
        }
        .task {
            // Bring this person's watch along (launches the watch app)
            await watch?.start()
        }
        .onChange(of: watch?.watchKeepsRecord) { _, keeps in
            #if os(iOS)
            // The watch records this workout and saves it to Health
            if keeps == true { Task { await phoneSession.discard() } }
            #endif
        }
        .task {
            // Group workout: handle session messages until the screen closes
            guard let group else { return }
            group.onStart = { [recorder] in recorder.begin() }
            await group.run()
        }
        .onChange(of: group?.state.scheduledStart) { _, start in
            // Everyone's 3-2-1 ends at the leader's scheduled start
            guard let start, group?.hasStarted == false else { return }
            leadIn.run(goAt: start, onTick: { feedback.countdownTick() }) { feedback.go() }
        }
        .sheet(isPresented: $showingParticipants) {
            if let group {
                ParticipantsSheet(group: group)
            }
        }
        .onAppear {
            if anyIntervalTracksDistance {
                locationManager.startTracking()
            }
            feedback.prepare()
            player.onEvent = { [feedback, recorder, group] event in
                feedback.handle(event)
                recorder.handle(event)
                // The leader tells everyone the workout finished
                if case .workoutCompleted = event, let group, group.role == .leader {
                    Task { await group.publishTiming() }
                }
            }
            #if os(iOS)
            applyKeepScreenOn()
            // Start the HealthKit session first so a first-time Health
            // permission prompt appears before the countdown, not during it
            let usesGPS = anyIntervalTracksDistance
            Task {
                _ = await phoneSession.start(usesGPS: usesGPS)
                // A group workout starts when the leader taps Start
                guard group == nil else { return }
                runLeadIn {
                    player.resume()
                    recorder.begin()
                }
            }
            #else
            if group == nil {
                runLeadIn {
                    player.resume()
                    recorder.begin()
                }
            }
            #endif
        }
        .onDisappear {
            leadIn.cancel()
            watch?.stop()
            onClose?()
            #if os(iOS)
            UIApplication.shared.isIdleTimerDisabled = false
            #endif
        }
        .onChange(of: player.state) { _, newState in
            switch newState {
            case .ended:
                finishWorkout()
            #if os(iOS)
            case .paused:
                phoneSession.pause()
            case .running:
                phoneSession.resume()
            #endif
            default:
                break
            }
        }
        .onChange(of: scenePhase) { _, phase in
            #if os(iOS)
            switch phase {
            case .background:
                // Audio may only keep going if something legitimately keeps
                // the workout alive (workout session or GPS tracking)
                feedback.enterBackground(keepRunning: phoneSession.isRunning || anyIntervalTracksDistance)
            case .active:
                feedback.enterForeground()
            default:
                break
            }
            #endif
        }
        #if os(iOS)
        .onChange(of: keepScreenOn) {
            applyKeepScreenOn()
        }
        #endif
        .onChange(of: player.currentStepIndex) { _, index in
            distanceTracker.reset(stepIndex: index, totalDistance: locationManager.totalDistance)
            pace.reset()
        }
        .onChange(of: locationManager.totalDistance) { _, total in
            pace.record(distance: distanceTracker.distance(total: total), elapsed: player.currentStepElapsed)
        }
        .onChange(of: distanceGoalReached) { _, reached in
            if reached {
                feedback.distanceGoalReached()
                // A manual interval with a distance goal ends when the goal is
                // reached. In a group only the leader's distance counts.
                if player.isCurrentStepUntimed, player.state == .running {
                    if let group {
                        if group.role == .leader { Task { await group.finishUntimedStep() } }
                    } else {
                        player.finishUntimedStep()
                    }
                }
            }
        }
        .confirmationDialog(endConfirmationTitle, isPresented: $showingEndConfirmation) {
            if let group, group.role == .leader {
                Button("End for Everyone", role: .destructive) {
                    Task { await group.end() }
                }
            } else if let group {
                Button("Leave Workout", role: .destructive) {
                    Task { await group.leave() }
                    player.end()
                }
            } else {
                Button("End Workout", role: .destructive) {
                    player.end()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
    
    // MARK: - Top Bar
    
    private var topBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(template.name)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(formatTime(player.elapsedTotal))
                    .font(.system(.title3, design: .rounded))
                    .fontWeight(.semibold)
                    .monospacedDigit()
            }
            
            Spacer()
            
            #if os(iOS)
            // Keep screen on (prevents auto-lock while the workout is open)
            Button {
                keepScreenOn.toggle()
            } label: {
                Image(systemName: keepScreenOn ? "sun.max.fill" : "sun.max")
                    .font(.title3)
                    .foregroundStyle(keepScreenOn ? Color.yellow : Color.secondary)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Keep screen on")
            .accessibilityValue(keepScreenOn ? "On" : "Off")
            #endif
            
            if let group {
                Button {
                    showingParticipants = true
                } label: {
                    Label("\(group.participants.count)", systemImage: "person.2.fill")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("\(group.participants.count) people")
            }
            
            Button(role: .destructive) {
                showingEndConfirmation = true
            } label: {
                Text(isFollower ? "Leave" : "End")
                    .fontWeight(.semibold)
            }
            .buttonStyle(.bordered)
            .tint(.red)
        }
        .padding()
    }
    
    #if os(iOS)
    private func applyKeepScreenOn() {
        UIApplication.shared.isIdleTimerDisabled = keepScreenOn || mustKeepScreenOn
    }
    
    /// Group workouts on iOS 18–25 can't keep running while locked (no
    /// iPhone workout session), so the screen stays on
    private var mustKeepScreenOn: Bool {
        guard group != nil else { return false }
        if #available(iOS 26, *) { return false }
        return true
    }
    #endif
    
    // MARK: - Current Interval
    
    private var currentIntervalSection: some View {
        Text(player.currentStepName)
            .font(.system(.title, design: .rounded))
            .fontWeight(.bold)
            .lineLimit(2)
            .minimumScaleFactor(0.7)
            .multilineTextAlignment(.center)
    }
    
    // MARK: - Countdown
    
    private var countdownSection: some View {
        Group {
            if player.isCurrentStepUntimed {
                // Untimed: show elapsed time counting up
                Text(formatCountdown(player.currentStepElapsed))
                    .font(.system(size: 80, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            } else {
                // Remaining time with the interval's total duration beside it
                HStack(alignment: .lastTextBaseline, spacing: 2) {
                    // Rounded up so "3, 2, 1" on screen line up with the tick signals
                    Text(formatCountdown(player.currentStepTimeRemaining.rounded(.up)))
                        .font(.system(size: 80, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(countdownColor)
                        .contentTransition(.numericText())
                    Text("/" + formatCountdown(player.currentStep?.duration ?? 0))
                        .font(.system(.title3, design: .rounded))
                        .fontWeight(.medium)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            }
        }
    }
    
    /// ▲ / ✓ / ▼ with the current pace
    private func paceLabel(_ status: PaceGuide.Status) -> some View {
        Label {
            Text(pace.pace(metric: usesMetric).map { UnitsFormatting.paceText($0, metric: usesMetric) }
                 ?? status.accessibilityText)
                .monospacedDigit()
        } icon: {
            Image(systemName: status.symbol)
        }
        .font(.title3.weight(.semibold))
        .foregroundStyle(status.color)
        .accessibilityLabel(status.accessibilityText)
    }
    
    private var countdownColor: Color {
        let remaining = player.currentStepTimeRemaining
        if remaining <= 3 {
            return .red
        } else if remaining <= 10 {
            return .orange
        }
        return .primary
    }
    
    // MARK: - Distance
    
    private var distanceSection: some View {
        VStack(spacing: 4) {
            Image(systemName: "figure.run")
                .font(.title3)
                .foregroundStyle(.green)
            if let goal = player.currentStep?.distanceGoal, goal > 0 {
                let goalValue = UnitsFormatting.distanceValue(meters: goal, metric: usesMetric)
                Text(String(format: "%.2f / %.2f %@", intervalDistance, goalValue,
                            UnitsFormatting.distanceUnit(metric: usesMetric)))
                    .font(.title3)
                    .fontWeight(.semibold)
                    .monospacedDigit()
            } else {
                Text(String(format: "%.2f %@", intervalDistance, UnitsFormatting.distanceUnit(metric: usesMetric)))
                    .font(.title3)
                    .fontWeight(.semibold)
                    .monospacedDigit()
            }
        }
    }
    
    // MARK: - Next Up
    
    private var nextUpSection: some View {
        Group {
            if let nextName = player.nextStepName {
                HStack(spacing: 6) {
                    Text("NEXT")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)
                    Text(nextName)
                        .font(.callout)
                        .fontWeight(.medium)
                }
            } else {
                Text("Last Interval")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
    
    // MARK: - Controls
    
    private var controlsSection: some View {
        Group {
            if let group, group.role == .follower {
                followerControls(group)
            } else {
                timerControls
            }
        }
    }
    
    /// Solo workouts and the group leader: full timer control
    private var timerControls: some View {
        HStack(spacing: 32) {
            // Previous / Restart (long press to avoid accidental skips)
            HoldToActivateButton(
                systemImage: "backward.fill",
                label: "Previous",
                font: .title2,
                width: 56, height: 56
            ) {
                skipToPrevious()
            }
            
            // Play / Pause
            Button {
                if player.state == .running {
                    if let group {
                        Task { await group.pause() }
                    } else {
                        player.pause()
                    }
                } else if player.state == .paused {
                    runLeadIn {
                        if let group {
                            Task { await group.resume() }
                        } else {
                            player.resume()
                        }
                    }
                }
            } label: {
                Image(systemName: player.state == .running ? "pause.fill" : "play.fill")
                    .font(.title)
                    .frame(width: 72, height: 72)
            }
            .buttonStyle(.borderedProminent)
            .tint(player.state == .running ? .orange : .green)
            
            // Next (long press to avoid accidental skips)
            HoldToActivateButton(
                systemImage: "forward.fill",
                label: "Next",
                font: .title2,
                width: 56, height: 56
            ) {
                if let group {
                    Task { await group.skipToNext() }
                } else {
                    player.skipToNext()
                }
            }
        }
    }
    
    private func skipToPrevious() {
        // Restarting or going back starts a fresh distance count
        let resetDistance = {
            distanceTracker.reset(stepIndex: player.currentStepIndex,
                                  totalDistance: locationManager.totalDistance)
        }
        if let group {
            Task {
                await group.skipToPrevious()
                resetDistance()
                pace.reset()
            }
        } else {
            player.skipToPrevious()
            resetDistance()
            pace.reset()
        }
    }
    
    /// Followers can't control the timer, only ask the leader for a break
    private func followerControls(_ group: GroupSessionController) -> some View {
        Button {
            pauseRequested = true
            Task { await group.requestPause() }
        } label: {
            Label(pauseRequested ? "Asked for a Break" : "Pause for Me",
                  systemImage: pauseRequested ? "checkmark" : "hand.raised.fill")
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 56)
        }
        .buttonStyle(.bordered)
        .disabled(pauseRequested || player.state != .running)
        .onChange(of: player.state) {
            pauseRequested = false
        }
    }
    
    // MARK: - Group
    
    private var endConfirmationTitle: String {
        guard let group else { return "End Workout?" }
        return group.role == .leader ? "End the workout for everyone?" : "Leave the group workout?"
    }
    
    private func leaderName(_ group: GroupSessionController) -> String {
        group.leader?.profileName ?? "the leader"
    }
    
    /// Pause requests (leader), leader status and take control (followers)
    @ViewBuilder
    private func groupBanner(_ group: GroupSessionController) -> some View {
        Group {
            if group.role == .leader, !group.pauseRequests.isEmpty {
                HStack {
                    Label("\(group.pauseRequests.map(\.profileName).formatted(.list(type: .and))) needs a break",
                          systemImage: "hand.raised.fill")
                        .foregroundStyle(.orange)
                    Spacer()
                    if player.state == .running {
                        Button("Pause") { Task { await group.pause() } }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                    }
                    Button {
                        group.pauseRequests.forEach { group.dismissPauseRequest(from: $0.userID) }
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Dismiss")
                }
            } else if group.role == .follower, group.isLeaderMissing {
                HStack {
                    Label("\(leaderName(group)) disconnected", systemImage: "wifi.exclamationmark")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Take Control") { Task { await group.takeControl() } }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                Label(group.role == .leader ? "You're leading" : "Following \(leaderName(group))",
                      systemImage: group.role == .leader ? "crown.fill" : "person.2.fill")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(.subheadline)
        .padding(.horizontal)
        .padding(.vertical, 8)
    }
    
    /// Before the leader starts: who's here, and Start (leader) or waiting (followers)
    private func groupLobby(_ group: GroupSessionController) -> some View {
        ZStack {
            Rectangle()
                .fill(.regularMaterial)
                .ignoresSafeArea()
            
            VStack(spacing: 20) {
                Text(template.name)
                    .font(.title.bold())
                    .multilineTextAlignment(.center)
                
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(group.participants, id: \.userID) { person in
                        HStack {
                            Label(person.profileName,
                                  systemImage: person.userID == group.state.leaderID ? "crown.fill" : "person.fill")
                            switch group.watchStatuses[person.userID] {
                            case .connecting:
                                Label("connecting…", systemImage: "applewatch")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            case .ready:
                                Label("ready", systemImage: "applewatch")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            case .notConnected, nil:
                                EmptyView()
                            }
                        }
                    }
                }
                .font(.headline)
                
                if mustKeepScreenOn {
                    Text("Your screen will stay on during this workout so your timer keeps up with the group.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                
                if group.role == .leader {
                    Button {
                        Task { await group.startWorkout() }
                    } label: {
                        Text("Start")
                            .font(.title2.bold())
                            .frame(maxWidth: .infinity, minHeight: 56)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(group.state.phase != .lobby)
                } else {
                    Label("Waiting for \(leaderName(group)) to start…", systemImage: "hourglass")
                        .foregroundStyle(.secondary)
                }
                
                Button(group.role == .leader ? "Cancel" : "Leave", role: .cancel) {
                    Task { await group.leave() }
                    close()
                }
            }
            .padding(32)
        }
    }
    
    private func close() {
        dismiss()
    }
    
    // MARK: - Finish
    
    /// Save the workout report and show the summary (or just close if the
    /// workout ended before it really started)
    private func finishWorkout() {
        // Group workout recorded on the watch: nothing to save here
        if watch?.watchKeepsRecord == true {
            locationManager.stopTracking()
            feedback.finish()
            #if os(iOS)
            UIApplication.shared.isIdleTimerDisabled = false
            #endif
            recordedOnWatch = true
            return
        }
        
        // Build the record before stopTracking(), which resets the distance
        #if os(macOS)
        let deviceName = "Mac"
        #else
        let deviceName = "iPhone"
        #endif
        // Group workouts record who took part
        recorder.group = group?.groupInfo
        let record = recorder.makeRecord(
            template: recordTemplate ?? template,
            deviceName: deviceName,
            activeDuration: player.elapsedTotal,
            isPartial: !player.didComplete
        )
        locationManager.stopTracking()
        feedback.finish()
        #if os(iOS)
        // End the HealthKit session; this saves the workout to Health
        Task { await phoneSession.end() }
        UIApplication.shared.isIdleTimerDisabled = false
        #endif
        
        guard let record else {
            dismiss()
            return
        }
        Task {
            // A watch that joined partway through adds its heart rate
            if let watch, watch.isWatchConnected, let snapshot = await watch.awaitPartialRecord(timeout: 8) {
                record.splice(watch: snapshot)
            }
            modelContext.insert(record)
            try? modelContext.save()
            finishedRecord = record
        }
    }
    
    /// Shown instead of the summary when the watch saved the workout
    private var recordedOnWatchView: some View {
        VStack(spacing: 16) {
            Image(systemName: "applewatch.radiowaves.left.and.right")
                .font(.system(size: 56))
                .foregroundStyle(.green)
            Text("Saved on Apple Watch")
                .font(.title2.bold())
            Text("Your watch recorded this workout. It'll appear in your history once it syncs.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("Done") { close() }
                .buttonStyle(.borderedProminent)
                .padding(.top)
        }
        .padding(32)
    }
    
    // MARK: - Lead-In Countdown
    
    private func leadInOverlay(count: Int) -> some View {
        ZStack {
            Rectangle()
                .fill(.regularMaterial)
                .ignoresSafeArea()
            
            Text(count > 0 ? "\(count)" : "GO")
                .font(.system(size: 160, weight: .bold, design: .rounded))
                .foregroundStyle(count > 0 ? Color.primary : Color.green)
                .contentTransition(.numericText(countsDown: true))
        }
        .transition(.opacity)
        .accessibilityLabel(count > 0 ? "\(count)" : "Go")
    }
    
    /// Show 3-2-1-GO with a tick on each number, then run `onGo`
    private func runLeadIn(onGo: @escaping () -> Void) {
        leadIn.run(onTick: { feedback.countdownTick() }) {
            feedback.go()
            onGo()
        }
    }
    
    // MARK: - Progress Bar
    
    private var progressBar: some View {
        VStack(spacing: 6) {
            // Step progress
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    // Background
                    RoundedRectangle(cornerRadius: 4)
                        #if os(iOS)
                        .fill(Color(.systemGray5))
                        #else
                        .fill(Color(nsColor: .separatorColor))
                        #endif
                    
                    // Current step progress
                    if let step = player.currentStep, step.duration > 0 {
                        let fraction = min(1.0, player.currentStepElapsed / step.duration)
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.accentColor)
                            .frame(width: geometry.size.width * fraction)
                    }
                }
            }
            .frame(height: 8)
            
            // Step counter
            Text("Step \(player.currentStepIndex + 1) of \(player.totalSteps)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
    
    // MARK: - Formatters
    
    private func formatTime(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%d:%02d", mins, secs)
    }
    
    private func formatCountdown(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        if mins > 0 {
            return String(format: "%d:%02d", mins, secs)
        } else {
            return String(format: "%d", secs)
        }
    }
}

// MARK: - Watch

/// A person's Apple Watch during a group workout (implemented on iPhone)
protocol GroupWatchRecording: AnyObject {
    var isWatchConnected: Bool { get }
    /// The watch connected before the start and saves the record itself
    var watchKeepsRecord: Bool { get }
    func start() async
    func stop()
    /// A late watch's data for splicing, if it arrives in time
    func awaitPartialRecord(timeout: TimeInterval) async -> WorkoutRecordSnapshot?
}

// MARK: - Participants

/// Everyone in the group workout; the leader can hand control to someone else
private struct ParticipantsSheet: View {
    let group: GroupSessionController
    @Environment(\.dismiss) private var dismiss
    
    var body: some View {
        NavigationStack {
            List(group.participants, id: \.userID) { person in
                HStack {
                    VStack(alignment: .leading) {
                        Text(person.userID == group.me.userID ? "\(person.profileName) (You)" : person.profileName)
                        if let handle = person.handle {
                            Text("@\(handle)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if person.userID == group.state.leaderID {
                        Label("Leader", systemImage: "crown.fill")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.yellow)
                    } else if group.role == .leader {
                        Button("Make Leader") {
                            Task { await group.handOff(to: person.userID) }
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .navigationTitle("Group (\(group.participants.count)/\(GroupSessionController.maxParticipants))")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

#Preview {
    WorkoutSessionView(
        template: WorkoutTemplate(
            name: "Test Workout",
            blocks: [
                IntervalBlock(
                    name: "Main",
                    repeatCount: 3,
                    sortOrder: 0,
                    intervals: [
                        IntervalItem(name: "Sprint", duration: 30, sortOrder: 0),
                        IntervalItem(name: "Rest", duration: 60, sortOrder: 1)
                    ]
                )
            ]
        )
    )
}
