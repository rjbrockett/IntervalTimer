import SwiftUI
import CoreImage.CIFilterBuiltins
import IntervalTimerCore

// MARK: - Friends list

/// Profile → Friends: requests waiting for me, my friends, and Add Friend
struct FriendsView: View {
    /// My handle; Friends needs a public identity
    let myHandle: String?

    @State private var overview = FriendsCloudService.Overview()
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var selectedPerson: PublicPerson?
    @State private var showingAddFriend = false
    private let service = FriendsCloudService()

    var body: some View {
        Group {
            if myHandle == nil {
                ContentUnavailableView(
                    "Set Up Your Profile First",
                    systemImage: "person.crop.circle.badge.plus",
                    description: Text("Choose a profile name and @handle on the Profile tab so friends can find you.")
                )
            } else {
                list
            }
        }
        .navigationTitle("Friends")
        .toolbar {
            if myHandle != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingAddFriend = true
                    } label: {
                        Label("Add Friend", systemImage: "person.badge.plus")
                    }
                }
            }
        }
        .sheet(isPresented: $showingAddFriend, onDismiss: { Task { await load() } }) {
            AddFriendView(myHandle: myHandle ?? "")
        }
        .sheet(item: $selectedPerson, onDismiss: { Task { await load() } }) { person in
            ProfileCardView(person: person)
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private var list: some View {
        List {
            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
            }

            if !overview.requests.isEmpty {
                Section("Requests") {
                    ForEach(overview.requests) { person in
                        HStack {
                            PersonRow(person: person)
                                .contentShape(Rectangle())
                                .onTapGesture { selectedPerson = person }
                            Button("Accept") {
                                Task {
                                    try? await service.link(to: person.id)
                                    await load()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            Button {
                                service.dismissRequest(from: person.id)
                                overview.requests.removeAll { $0.id == person.id }
                            } label: {
                                Image(systemName: "xmark")
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("Decline")
                        }
                    }
                }
            }

            Section("Friends") {
                if overview.friends.isEmpty && !isLoading {
                    Text("No friends yet. Tap \(Image(systemName: "person.badge.plus")) to find people by handle or share your QR code.")
                        .foregroundStyle(.secondary)
                }
                ForEach(overview.friends) { person in
                    Button {
                        selectedPerson = person
                    } label: {
                        PersonRow(person: person)
                    }
                    .tint(.primary)
                }
            }

            if !overview.blocked.isEmpty {
                Section("Blocked") {
                    ForEach(overview.blocked) { person in
                        HStack {
                            PersonRow(person: person)
                            Button("Unblock") {
                                Task {
                                    try? await service.unblock(person.id)
                                    await load()
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
            }
        }
        .overlay {
            if isLoading && overview.friends.isEmpty && overview.requests.isEmpty {
                ProgressView()
            }
        }
    }

    private func load() async {
        guard myHandle != nil else { return }
        do {
            overview = try await service.overview()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }
}

/// Avatar, name and @handle
struct PersonRow: View {
    let person: PublicPerson

    var body: some View {
        HStack(spacing: 12) {
            AvatarView(initials: person.initials, seed: person.id)
                .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(person.displayName)
                    .lineLimit(1)
                Text("@\(person.handle)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Add friend

/// Search by handle or name, or share my QR code / link
struct AddFriendView: View {
    let myHandle: String

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [PublicPerson] = []
    @State private var isSearching = false
    @State private var searchError: String?
    @State private var selectedPerson: PublicPerson?
    private let service = FriendsCloudService()

    var body: some View {
        NavigationStack {
            List {
                if query.isEmpty {
                    Section {
                        MyProfileCodeView(handle: myHandle)
                    } footer: {
                        Text("Friends can scan this with their Camera, or open the link, to see your profile.")
                    }
                } else {
                    Section {
                        if let searchError {
                            Text(searchError).foregroundStyle(.secondary)
                        } else if results.isEmpty && !isSearching {
                            Text("No one found for “\(query)”").foregroundStyle(.secondary)
                        }
                        ForEach(results) { person in
                            Button {
                                selectedPerson = person
                            } label: {
                                PersonRow(person: person)
                            }
                            .tint(.primary)
                        }
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Search by @handle or name")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .task(id: query) {
                // Debounce typing
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                await search()
            }
            .navigationTitle("Add Friend")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $selectedPerson) { person in
                ProfileCardView(person: person)
            }
        }
    }

    private func search() async {
        guard !FriendRecords.searchTerm(query).isEmpty else {
            results = []
            return
        }
        isSearching = true
        defer { isSearching = false }
        do {
            results = try await service.search(query)
            searchError = nil
        } catch {
            searchError = error.localizedDescription
        }
    }
}

/// My QR code and profile link
struct MyProfileCodeView: View {
    let handle: String

    var body: some View {
        VStack(spacing: 12) {
            if let url = ProfileLink.url(handle: handle), let image = Self.qrImage(for: url.absoluteString) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 200, height: 200)
                    .accessibilityLabel("QR code for @\(handle)")
                Text("@\(handle)")
                    .font(.headline)
                ShareLink(item: url, subject: Text("Add me on IntervalTimer"),
                          message: Text("Add me as a friend on IntervalTimer: @\(handle)")) {
                    Label("Share My Profile Link", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    private static func qrImage(for text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

// MARK: - Profile card

/// Someone's profile with the right friend action, plus Block and Report
struct ProfileCardView: View {
    let person: PublicPerson

    @Environment(\.dismiss) private var dismiss
    @State private var relationship: FriendRelationship?
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var showingUnfriendConfirmation = false
    @State private var showingBlockConfirmation = false
    @State private var showingReport = false
    private let service = FriendsCloudService()

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                AvatarView(initials: person.initials, seed: person.id)
                    .frame(width: 96, height: 96)
                VStack(spacing: 4) {
                    Text(person.displayName)
                        .font(.title2.bold())
                    Text("@\(person.handle)")
                        .foregroundStyle(.secondary)
                }

                actionButton
                    .padding(.top, 8)

                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
                Spacer()
            }
            .padding(24)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        if relationship == .blockedByMe {
                            Button("Unblock") { perform { try await service.unblock(person.id) } }
                        } else {
                            Button("Block", role: .destructive) { showingBlockConfirmation = true }
                        }
                        Button("Report", role: .destructive) { showingReport = true }
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                }
            }
            .confirmationDialog("Unfriend \(person.displayName)?", isPresented: $showingUnfriendConfirmation,
                                titleVisibility: .visible) {
                Button("Unfriend", role: .destructive) { perform { try await service.unlink(from: person.id) } }
            }
            .confirmationDialog("Block \(person.displayName)?", isPresented: $showingBlockConfirmation,
                                titleVisibility: .visible) {
                Button("Block", role: .destructive) { perform { try await service.block(person.id) } }
            } message: {
                Text("They won't be able to find you or send you requests, and you'll no longer be friends.")
            }
            .sheet(isPresented: $showingReport) {
                ReportView(person: person)
            }
            .task { await refresh() }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder
    private var actionButton: some View {
        switch relationship {
        case nil:
            ProgressView()
        case .none?:
            Button {
                perform { try await service.link(to: person.id) }
            } label: {
                Label("Add Friend", systemImage: "person.badge.plus").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isWorking)
        case .requested?:
            Button {
                perform { try await service.unlink(from: person.id) }
            } label: {
                Label("Requested · Cancel", systemImage: "clock").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(isWorking)
        case .incomingRequest?:
            Button {
                perform { try await service.link(to: person.id) }
            } label: {
                Label("Accept Friend Request", systemImage: "person.badge.plus").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isWorking)
        case .friends?:
            Button {
                showingUnfriendConfirmation = true
            } label: {
                Label("Friends", systemImage: "checkmark").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(.green)
            .disabled(isWorking)
        case .blockedByMe?:
            Text("You blocked this person.")
                .foregroundStyle(.secondary)
        case .blockedMe?:
            Text("This profile isn't available.")
                .foregroundStyle(.secondary)
        }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                try await action()
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
            await refresh()
        }
    }

    private func refresh() async {
        do {
            relationship = try await service.relationship(with: person.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Report someone for review
struct ReportView: View {
    let person: PublicPerson

    @Environment(\.dismiss) private var dismiss
    @State private var reason: ReportReason = .spam
    @State private var note = ""
    @State private var isSending = false
    @State private var sent = false
    @State private var errorMessage: String?
    private let service = FriendsCloudService()

    var body: some View {
        NavigationStack {
            Form {
                Section("Why are you reporting @\(person.handle)?") {
                    Picker("Reason", selection: $reason) {
                        ForEach(ReportReason.allCases, id: \.self) { reason in
                            Text(reason.displayName).tag(reason)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                Section("Details (optional)") {
                    TextField("What happened?", text: $note, axis: .vertical)
                        .lineLimit(3...6)
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red)
                }
                if sent {
                    Label("Thanks — we'll review this report.", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }
            .navigationTitle("Report")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(sent ? "Done" : "Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        isSending = true
                        Task {
                            defer { isSending = false }
                            do {
                                try await service.report(person.id, reason: reason, note: note)
                                sent = true
                            } catch {
                                errorMessage = error.localizedDescription
                            }
                        }
                    }
                    .disabled(isSending || sent)
                }
            }
        }
    }
}

// MARK: - Profile links

/// Opened from intervaltimer://user/<handle> (a shared link or scanned QR code)
struct ProfileLinkSheet: View {
    let handle: String

    @Environment(\.dismiss) private var dismiss
    @State private var person: PublicPerson?
    @State private var message: String?
    private let service = FriendsCloudService()

    var body: some View {
        Group {
            if let person {
                ProfileCardView(person: person)
            } else if let message {
                ContentUnavailableView {
                    Label("Profile Not Found", systemImage: "person.crop.circle.badge.questionmark")
                } description: {
                    Text(message)
                } actions: {
                    Button("OK") { dismiss() }
                }
            } else {
                ProgressView()
            }
        }
        .task {
            do {
                if let found = try await service.person(handle: handle) {
                    person = found
                } else {
                    message = "There's no one with the handle @\(handle)."
                }
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

/// Wrapper so a handle can drive `.sheet(item:)`
struct LinkedHandle: Identifiable {
    let handle: String
    var id: String { handle }
}
