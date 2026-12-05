import SwiftUI
import SwiftData
import IntervalTimerCore

/// Profile tab: public identity (name, @handle), private health stats,
/// preferences, and workout history
/// Pages pushed from Profile. Pushed by value (like the workouts inside
/// History) so the stack keeps its order; mixing value and view-based
/// links in one stack made the summary appear underneath History.
private enum ProfileRoute: Hashable {
    case history
    case friends
}

struct ProfileView: View {
    @Environment(\.modelContext) private var modelContext
    @State private var profile: UserProfile?

    var body: some View {
        NavigationStack {
            Group {
                if let profile {
                    ProfileForm(profile: profile)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Profile")
            .navigationDestination(for: ProfileRoute.self) { route in
                switch route {
                case .history: WorkoutHistoryView()
                case .friends: FriendsView(myHandle: profile?.handle)
                }
            }
            .navigationDestination(for: WorkoutRecord.self) { record in
                WorkoutSummaryView(record: record)
            }
        }
        .task {
            let current = try? UserProfile.current(in: modelContext)
            profile = current
            #if os(iOS)
            // Heart rates come from Health data, never typed in: refresh them
            // each time Profile opens (the watch reads them via iCloud sync)
            if let current {
                HealthProfileImporter.apply(await HealthProfileImporter.fetchHeartRates(), to: current)
                try? modelContext.save()
            }
            #endif
        }
    }
}

private struct ProfileForm: View {
    @Bindable var profile: UserProfile
    @Environment(\.modelContext) private var modelContext
    @State private var showingSetup = false
    @State private var friendRequestCount = 0
    @State private var isImporting = false
    @State private var importMessage: String?
    @State private var publishError: String?
    private let cloud = ProfileCloudService()

    private var metric: Bool { profile.unitsPreference.usesMetric() }

    var body: some View {
        Form {
            header
            healthSection
            settingsSection
            Section {
                NavigationLink(value: ProfileRoute.friends) {
                    HStack {
                        Label("Friends", systemImage: "person.2")
                        Spacer()
                        if friendRequestCount > 0 {
                            // Waiting friend requests
                            Text("\(friendRequestCount)")
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(.red))
                                .accessibilityLabel("\(friendRequestCount) friend requests")
                        }
                    }
                }
                NavigationLink(value: ProfileRoute.history) {
                    Label("Workout History", systemImage: "clock.arrow.circlepath")
                }
            }
            .task(id: profile.handle) {
                // Refresh the request badge whenever Profile opens
                guard profile.handle != nil else { return }
                friendRequestCount = (try? await FriendsCloudService().overview().requests.count) ?? 0
            }
        }
        #if os(iOS)
        // Number pads have no return key: offer Done above the keyboard,
        // and let a scroll dismiss it too
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                    to: nil, from: nil, for: nil)
                }
                .fontWeight(.semibold)
            }
        }
        #endif
        .sheet(isPresented: $showingSetup) {
            ProfileSetupSheet(profile: profile, cloud: cloud)
        }
        .alert("Couldn't update your public profile", isPresented: Binding(
            get: { publishError != nil },
            set: { if !$0 { publishError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(publishError ?? "")
        }
    }

    // MARK: - Header

    private var header: some View {
        Section {
            HStack(spacing: 14) {
                AvatarView(initials: profile.initials, seed: profile.handle ?? profile.id.uuidString)
                    .frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 3) {
                    if profile.hasPublicIdentity {
                        Text(profile.profileName.isEmpty ? "No name" : profile.profileName)
                            .font(.title3.bold())
                        Text("@\(profile.handle ?? "")")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Create your profile")
                            .font(.title3.bold())
                        Text("Pick a name and @handle so friends can find you and work out with you.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 4)

            Button(profile.hasPublicIdentity ? "Edit Name & Handle" : "Set Up Profile") {
                showingSetup = true
            }
        }
    }

    // MARK: - Health

    private var healthSection: some View {
        Section {
            HeightRow(heightCm: $profile.heightCm, metric: metric)
            WeightRow(weightKg: $profile.weightKg, metric: metric)

            if let birthDate = profile.birthDate {
                DatePicker("Birthday", selection: Binding(
                    get: { birthDate },
                    set: { profile.birthDate = $0 }
                ), in: ...Date(), displayedComponents: .date)
            } else {
                Button("Add Birthday") {
                    profile.birthDate = Calendar.current.date(byAdding: .year, value: -30, to: Date())
                }
            }

            Picker("Biological Sex", selection: Binding(
                get: { profile.biologicalSex },
                set: { profile.biologicalSex = $0 }
            )) {
                Text("Not Set").tag(BiologicalSex?.none)
                ForEach(BiologicalSex.allCases, id: \.self) { sex in
                    Text(sex.displayName).tag(BiologicalSex?.some(sex))
                }
            }

            // Read-only: derived from Health data, refreshed automatically
            LabeledContent("Max Heart Rate", value: maxHeartRateText)
            LabeledContent("Resting Heart Rate",
                           value: profile.restingHeartRate.map { "\($0) bpm" } ?? "No data")

            #if os(iOS)
            Button {
                Task { await importFromHealth() }
            } label: {
                HStack {
                    Label("Import from Apple Health", systemImage: "heart.text.square")
                    if isImporting {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(isImporting)
            #endif
        } header: {
            Text("Health")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Private: only you can see these. \(maxHeartRateExplanation)")
                if let importMessage {
                    Text(importMessage)
                }
            }
        }
    }

    private var maxHeartRateText: String {
        guard let max = profile.maxHeartRateForZones() else { return "No data" }
        return max.source == .estimated ? "\(max.bpm) bpm (est.)" : "\(max.bpm) bpm"
    }

    /// How the max heart rate used for zones was determined
    private var maxHeartRateExplanation: String {
        switch profile.maxHeartRateForZones()?.source {
        case .recorded:
            return "Max heart rate (used for zones) is the highest recorded during your workouts in the past year."
        case .estimated:
            return "Max heart rate (used for zones) is estimated as 220 − age until a workout records a higher one."
        case nil:
            return "Add a birthday or record a workout with Apple Watch to set your max heart rate for zones."
        }
    }

    #if os(iOS)
    private func importFromHealth() async {
        isImporting = true
        let values = await HealthProfileImporter.fetch()
        HealthProfileImporter.apply(values, to: profile)
        try? modelContext.save()
        importMessage = values.isEmpty
            ? "Nothing to import. Check that IntervalTimer can read these in Settings → Health → Data Access."
            : "Imported from Apple Health."
        isImporting = false
    }
    #endif

    // MARK: - Settings

    private var settingsSection: some View {
        Section("Settings") {
            Picker("Units", selection: Binding(
                get: { profile.unitsPreference },
                set: { profile.unitsPreference = $0 }
            )) {
                ForEach(UnitsPreference.allCases, id: \.self) { units in
                    Text(units.displayName).tag(units)
                }
            }

            Toggle("Show in Search", isOn: Binding(
                get: { profile.isSearchable },
                set: { newValue in
                    profile.isSearchable = newValue
                    Task { await republish() }
                }
            ))
            .disabled(!profile.hasPublicIdentity)
        }
    }

    private func republish() async {
        do {
            try await cloud.publishProfile(profile)
            try? modelContext.save()
        } catch {
            publishError = error.localizedDescription
        }
    }
}

// MARK: - Rows

private struct HeightRow: View {
    @Binding var heightCm: Double?
    let metric: Bool
    @State private var editing = false

    var body: some View {
        Button {
            editing = true
        } label: {
            LabeledContent("Height", value: heightCm.map { UnitsFormatting.height(cm: $0, metric: metric) } ?? "Not set")
        }
        .foregroundStyle(.primary)
        .sheet(isPresented: $editing) {
            HeightPicker(heightCm: $heightCm, metric: metric)
                .presentationDetents([.height(300)])
        }
    }
}

private struct HeightPicker: View {
    @Binding var heightCm: Double?
    let metric: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var cm = 170
    @State private var feet = 5
    @State private var inches = 7

    var body: some View {
        NavigationStack {
            HStack {
                if metric {
                    Picker("Centimeters", selection: $cm) {
                        ForEach(100...230, id: \.self) { Text("\($0) cm").tag($0) }
                    }
                } else {
                    Picker("Feet", selection: $feet) {
                        ForEach(3...7, id: \.self) { Text("\($0) ft").tag($0) }
                    }
                    Picker("Inches", selection: $inches) {
                        ForEach(0...11, id: \.self) { Text("\($0) in").tag($0) }
                    }
                }
            }
            #if os(iOS)
            .pickerStyle(.wheel)
            #endif
            .navigationTitle("Height")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Clear") { heightCm = nil; dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        heightCm = metric ? Double(cm) : UnitsFormatting.centimeters(feet: feet, inches: inches)
                        dismiss()
                    }
                }
            }
        }
        .onAppear {
            guard let heightCm else { return }
            cm = Int(heightCm.rounded())
            (feet, inches) = UnitsFormatting.feetAndInches(cm: heightCm)
        }
    }
}

private struct WeightRow: View {
    @Binding var weightKg: Double?
    let metric: Bool

    var body: some View {
        LabeledContent("Weight") {
            HStack(spacing: 4) {
                TextField("Not set", value: Binding(
                    get: { weightKg.map { (UnitsFormatting.weightValue(kg: $0, metric: metric)).rounded() } },
                    set: { weightKg = $0.map { UnitsFormatting.kilograms(fromDisplayValue: $0, metric: metric) } }
                ), format: .number.precision(.fractionLength(0)))
                .multilineTextAlignment(.trailing)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
                Text(metric ? "kg" : "lb")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Avatar

/// Colored circle with initials; the color is stable for a given seed
struct AvatarView: View {
    let initials: String
    let seed: String

    private var color: Color {
        let palette: [Color] = [.blue, .purple, .orange, .green, .pink, .teal, .indigo, .red]
        let hash = seed.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7fffffff }
        return palette[hash % palette.count]
    }

    var body: some View {
        Circle()
            .fill(color.gradient)
            .overlay {
                Text(initials)
                    .font(.system(.title2, design: .rounded).bold())
                    .foregroundStyle(.white)
                    .minimumScaleFactor(0.5)
                    .padding(6)
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Setup sheet

/// Pick or change the profile name and @handle
private struct ProfileSetupSheet: View {
    @Bindable var profile: UserProfile
    let cloud: ProfileCloudService
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @State private var name = ""
    @State private var handleText = ""
    @State private var availability: ProfileCloudService.Availability?
    @State private var isChecking = false
    @State private var isSaving = false
    @State private var errorMessage: String?

    private var normalizedHandle: String { HandleRules.normalize(handleText) }
    private var handleUnchanged: Bool { normalizedHandle == profile.handle }

    private var canSave: Bool {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty, !isSaving else { return false }
        if handleUnchanged { return true }
        return availability == .available || availability == .yours
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Your name", text: $name)
                        .textContentType(.name)
                } header: {
                    Text("Profile Name")
                } footer: {
                    Text("Shown to friends. Doesn't need to be unique.")
                }

                Section {
                    HStack(spacing: 2) {
                        Text("@").foregroundStyle(.secondary)
                        TextField("handle", text: $handleText)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    }
                } header: {
                    Text("Handle")
                } footer: {
                    handleStatus
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(profile.hasPublicIdentity ? "Edit Profile" : "Set Up Profile")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("Save") { Task { await save() } }
                            .disabled(!canSave)
                    }
                }
            }
        }
        .onAppear {
            name = profile.profileName
            handleText = profile.handle ?? ""
        }
        .task(id: normalizedHandle) {
            await checkAvailability()
        }
    }

    @ViewBuilder
    private var handleStatus: some View {
        if handleText.isEmpty {
            Text("Unique. 3–20 letters, numbers, _ or . — friends use it to find you.")
        } else if handleUnchanged {
            Text("Your current handle.")
        } else if isChecking {
            Text("Checking…")
        } else {
            switch availability {
            case .available, .yours:
                Label("@\(normalizedHandle) is available", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .taken:
                Label("@\(normalizedHandle) is taken", systemImage: "xmark.circle.fill")
                    .foregroundStyle(.red)
            case .invalid(let problem):
                Text(problem.message).foregroundStyle(.orange)
            case nil:
                EmptyView()
            }
        }
    }

    private func checkAvailability() async {
        availability = nil
        guard !handleText.isEmpty, !handleUnchanged else { return }
        if let problem = HandleRules.problem(with: normalizedHandle) {
            availability = .invalid(problem)
            return
        }
        // Wait for typing to pause before asking iCloud
        isChecking = true
        defer { isChecking = false }
        try? await Task.sleep(for: .milliseconds(450))
        guard !Task.isCancelled else { return }
        do {
            let result = try await cloud.availability(of: normalizedHandle)
            if !Task.isCancelled { availability = result }
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    private func save() async {
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        let previousName = profile.profileName
        profile.profileName = name.trimmingCharacters(in: .whitespaces)
        do {
            if handleUnchanged {
                try await cloud.publishProfile(profile)
            } else {
                try await cloud.claim(handle: normalizedHandle, for: profile)
            }
            try modelContext.save()
            dismiss()
        } catch {
            profile.profileName = previousName
            errorMessage = error.localizedDescription
        }
    }
}
