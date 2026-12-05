import SwiftUI
import SwiftData
import IntervalTimerCore
import UserNotifications

// MARK: - Inbox tab

/// Friend requests and routines friends sent me
struct InboxView: View {
    @Environment(\.modelContext) private var modelContext
    @Query private var profiles: [UserProfile]
    @State private var selectedShare: RoutineShareItem?
    @State private var selectedPerson: PublicPerson?
    @State private var askedForPushes = false
    private var inbox: InboxModel { .shared }
    private let friends = FriendsCloudService()

    private var hasHandle: Bool {
        profiles.contains { $0.handle != nil }
    }

    var body: some View {
        NavigationStack {
            Group {
                if !hasHandle {
                    ContentUnavailableView(
                        "Set Up Your Profile",
                        systemImage: "tray",
                        description: Text("Choose a profile name and @handle on the Profile tab, then add friends to share routines.")
                    )
                } else if inbox.snapshot.requests.isEmpty && inbox.snapshot.shares.isEmpty && !inbox.isLoading {
                    ContentUnavailableView {
                        Label("Nothing Here Yet", systemImage: "tray")
                    } description: {
                        Text(inbox.errorMessage ?? "Routines friends send you and friend requests show up here.")
                    }
                } else {
                    list
                }
            }
            .navigationTitle("Inbox")
            .refreshable { await inbox.refresh() }
            .task {
                // Clear the app icon badge set by pushes
                try? await UNUserNotificationCenter.current().setBadgeCount(0)
                guard hasHandle else { return }
                await inbox.refresh()
                // Ask for notifications the first time the Inbox opens
                if !askedForPushes {
                    askedForPushes = true
                    await InboxCloudService().enablePushes()
                }
            }
            .sheet(item: $selectedShare) { share in
                RoutineSharePreview(share: share)
            }
            .sheet(item: $selectedPerson, onDismiss: { Task { await inbox.refresh() } }) { person in
                ProfileCardView(person: person)
            }
        }
    }

    private var list: some View {
        List {
            if !inbox.snapshot.requests.isEmpty {
                Section("Friend Requests") {
                    ForEach(inbox.snapshot.requests) { person in
                        HStack {
                            PersonRow(person: person)
                                .contentShape(Rectangle())
                                .onTapGesture { selectedPerson = person }
                            Button("Accept") {
                                inbox.removeRequest(person)
                                Task {
                                    try? await friends.link(to: person.id)
                                    await inbox.refresh()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            Button {
                                friends.dismissRequest(from: person.id)
                                inbox.removeRequest(person)
                            } label: {
                                Image(systemName: "xmark")
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("Decline")
                        }
                    }
                }
            }

            if !inbox.snapshot.shares.isEmpty {
                Section("Routines") {
                    ForEach(inbox.snapshot.shares) { share in
                        Button {
                            inbox.markRead(share)
                            selectedShare = share
                        } label: {
                            ShareRow(share: share,
                                     isUnread: InboxRecords.isUnread(share, readAt: InboxCloudService.readAt))
                        }
                        .tint(.primary)
                        .swipeActions {
                            Button("Remove", role: .destructive) {
                                inbox.dismiss(share)
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct ShareRow: View {
    let share: RoutineShareItem
    let isUnread: Bool

    var body: some View {
        HStack(spacing: 12) {
            AvatarView(initials: PublicPerson(id: share.fromUserID, handle: "", profileName: share.fromName).initials,
                       seed: share.fromUserID)
                .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(Text(share.fromName).bold()) sent you \(Text(share.routineName).bold())")
                    .lineLimit(2)
                Text(share.sentAt, format: .relative(presentation: .named))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if isUnread {
                Circle()
                    .fill(.blue)
                    .frame(width: 10, height: 10)
                    .accessibilityLabel("Unread")
            }
        }
    }
}

// MARK: - Routine preview

/// A sent routine's contents with Download
struct RoutineSharePreview: View {
    let share: RoutineShareItem

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query private var templates: [WorkoutTemplate]
    @State private var payload: SharedRoutinePayload?
    @State private var errorMessage: String?
    @State private var downloaded = false

    /// Already downloaded, or it's my own routine
    private var alreadyHave: Bool {
        templates.contains {
            $0.sourceRecordName == share.routineRecordName || $0.publishedRecordName == share.routineRecordName
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let payload {
                    List {
                        Section {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(payload.name)
                                    .font(.title2.bold())
                                Text("By \(payload.creatorName.isEmpty ? share.fromName : payload.creatorName) · sent by \(share.fromName)")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        ForEach(Array(payload.blocks.enumerated()), id: \.offset) { _, block in
                            BlockPreviewSection(block: block)
                        }
                    }
                } else if let errorMessage {
                    ContentUnavailableView("Couldn't Load Routine", systemImage: "exclamationmark.triangle",
                                           description: Text(errorMessage))
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Routine")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if alreadyHave || downloaded {
                        Label("In Your Routines", systemImage: "checkmark")
                            .labelStyle(.titleAndIcon)
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Download") { download() }
                            .disabled(payload == nil)
                    }
                }
            }
            .task {
                do {
                    payload = try await CloudKitSharingService().fetchRoutine(recordName: share.routineRecordName).0
                } catch {
                    errorMessage = "It may have been unpublished. \(error.localizedDescription)"
                }
            }
        }
    }

    /// Same as opening a share link: linked to the published routine, so
    /// the creator's later edits arrive as updates
    private func download() {
        guard let payload else { return }
        let count = (try? modelContext.fetchCount(FetchDescriptor<WorkoutTemplate>())) ?? 0
        let template = RoutineSerializer.deserialize(payload: payload, sourceRecordName: share.routineRecordName,
                                                     nextSortOrder: count)
        modelContext.insert(template)
        try? modelContext.save()
        downloaded = true
    }
}

/// A block's intervals (and nested blocks) in the preview
private struct BlockPreviewSection: View {
    let block: SharedBlockPayload

    var body: some View {
        Section {
            ForEach(Array(block.intervals.sorted { $0.sortOrder < $1.sortOrder }.enumerated()), id: \.offset) { _, interval in
                HStack {
                    Text(interval.name)
                    Spacer()
                    Text(interval.duration > 0 ? TimeFormatter.formatClock(interval.duration) : "Manual")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(Array(block.childBlocks.sorted { $0.sortOrder < $1.sortOrder }.enumerated()), id: \.offset) { _, child in
                HStack {
                    Image(systemName: "folder")
                        .foregroundStyle(.secondary)
                    Text(child.name ?? "Block")
                    Spacer()
                    if child.repeatCount > 1 {
                        Text("×\(child.repeatCount)").foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text(block.repeatCount > 1 ? "\(block.name ?? "Block") ×\(block.repeatCount)" : (block.name ?? "Block"))
        }
    }
}

// MARK: - Send to friends

/// Pick friends and send them a routine (publishing it first if needed)
struct SendToFriendsView: View {
    let template: WorkoutTemplate

    @Environment(\.dismiss) private var dismiss
    @State private var friendsList: [PublicPerson] = []
    @State private var selected: Set<String> = []
    @State private var isLoading = true
    @State private var isSending = false
    @State private var errorMessage: String?
    @State private var sentMessage: String?
    @State private var showingPushPrompt = false
    private let friends = FriendsCloudService()

    var body: some View {
        NavigationStack {
            List {
                if let sentMessage {
                    Label(sentMessage, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
                if friendsList.isEmpty && !isLoading {
                    Text("Add friends in Profile → Friends to send them routines.")
                        .foregroundStyle(.secondary)
                }
                ForEach(friendsList) { person in
                    Button {
                        if selected.contains(person.id) { selected.remove(person.id) } else { selected.insert(person.id) }
                    } label: {
                        HStack {
                            PersonRow(person: person)
                            Image(systemName: selected.contains(person.id) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected.contains(person.id) ? Color.accentColor : .secondary)
                                .font(.title3)
                        }
                    }
                    .tint(.primary)
                }
            }
            .overlay { if isLoading { ProgressView() } }
            .navigationTitle("Send “\(template.name)”")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(sentMessage == nil ? "Cancel" : "Done") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") { send() }
                        .disabled(selected.isEmpty || isSending)
                }
            }
            .confirmationDialog("You have unpublished changes", isPresented: $showingPushPrompt,
                                titleVisibility: .visible) {
                Button("Push Changes & Send") { send(pushingChanges: true) }
                Button("Send Published Version") { send(ignoringUnpublishedChanges: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Friends get the published version of this routine. Push your changes first, or send the version that's already published?")
            }
            .task {
                friendsList = (try? await friends.overview().friends) ?? []
                isLoading = false
            }
        }
    }

    private func send(pushingChanges: Bool = false, ignoringUnpublishedChanges: Bool = false) {
        isSending = true
        Task {
            defer { isSending = false }
            do {
                guard let recordName = try await publishedRecordName(pushingChanges: pushingChanges,
                                                                     ignoringUnpublishedChanges: ignoringUnpublishedChanges)
                else { return }
                try await InboxCloudService().send(routineRecordName: recordName, routineName: template.name,
                                                   to: Array(selected))
                let names = friendsList.filter { selected.contains($0.id) }.map(\.displayName)
                sentMessage = "Sent to \(names.formatted(.list(type: .and)))"
                errorMessage = nil
                selected.removeAll()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// The published record to send, publishing first if needed. Nil when
    /// the person has to choose about unpublished changes.
    private func publishedRecordName(pushingChanges: Bool, ignoringUnpublishedChanges: Bool) async throws -> String? {
        if template.isDownloaded == true, let source = template.sourceRecordName {
            return source
        }
        if template.isPublished == true, let recordName = template.publishedRecordName,
           !template.hasUnpublishedChanges || ignoringUnpublishedChanges {
            return recordName
        }
        if template.isPublished == true, template.hasUnpublishedChanges, !pushingChanges {
            showingPushPrompt = true
            return nil
        }
        // Not published yet (or pushing changes): publish, like Share does
        var creator = template.creatorName
        if creator == nil { creator = try await friends.myPublicName() }
        let recordName = try await CloudKitSharingService().publishRoutine(template, creatorName: creator ?? "")
        try? template.modelContext?.save()
        return recordName
    }
}
