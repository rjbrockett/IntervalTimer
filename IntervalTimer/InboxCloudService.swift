import Foundation
import CloudKit
import IntervalTimerCore
#if os(iOS)
import UIKit
import UserNotifications
#endif

/// Routines sent between friends (`RoutineShare` records in the CloudKit
/// public database) and the push subscriptions for them and friend requests.
///
/// Needs QUERYABLE indexes in the CloudKit Console: RoutineShare `toUserID`,
/// `fromUserID`; FriendLink `kind` (plus the Friends indexes).
@MainActor
final class InboxCloudService {
    private let container = CKContainer(identifier: "iCloud.TypewriterMunky.IntervalTimer")
    private var publicDB: CKDatabase { container.publicCloudDatabase }
    private let friends = FriendsCloudService()

    enum InboxError: LocalizedError {
        case notFriends
        var errorDescription: String? { "You can only send routines to friends." }
    }

    struct Snapshot {
        var requests: [PublicPerson] = []
        var shares: [RoutineShareItem] = []
    }

    // MARK: - Reading

    func load() async throws -> Snapshot {
        let overview = try await friends.overview()
        let me = try await friends.myID()
        let query = CKQuery(recordType: InboxRecords.shareType, predicate: NSPredicate(format: "toUserID == %@", me))
        var items: [RoutineShareItem] = []
        do {
            let (results, _) = try await publicDB.records(matching: query, resultsLimit: 200)
            items = results.compactMap { try? $0.1.get() }.compactMap(Self.item)
        } catch let error as CKError where error.code == .unknownItem {
            // No routines have ever been sent yet
        }
        let shares = InboxRecords.visibleShares(items,
                                                friends: Set(overview.friends.map(\.id)),
                                                blocked: Set(overview.blocked.map(\.id)),
                                                dismissed: Self.dismissedShares)
        return Snapshot(requests: overview.requests, shares: shares)
    }

    // MARK: - Sending

    /// Send a published routine to friends
    func send(routineRecordName: String, routineName: String, to userIDs: [String]) async throws {
        let me = try await friends.myID()
        let friendIDs = Set(try await friends.overview().friends.map(\.id))
        guard userIDs.allSatisfy(friendIDs.contains) else { throw InboxError.notFriends }
        let myName = try await friends.myPublicName()

        let records = userIDs.map { userID in
            let record = CKRecord(recordType: InboxRecords.shareType, recordID: CKRecord.ID(
                recordName: InboxRecords.shareName(from: me, to: userID, routineRecordName: routineRecordName)))
            record["fromUserID"] = me
            record["toUserID"] = userID
            record["fromName"] = myName
            record["routineRecordName"] = routineRecordName
            record["routineName"] = routineName
            record["sentAt"] = Date() as NSDate
            return record
        }
        // .allKeys overwrites an earlier send of the same routine (new date → unread again)
        let result = try await publicDB.modifyRecords(saving: records, deleting: [], savePolicy: .allKeys)
        for (_, saved) in result.saveResults { _ = try saved.get() }
    }

    // MARK: - Local state (recipient's device only)

    func dismiss(_ share: RoutineShareItem) {
        Self.dismissedShares.insert(share.id)
    }

    func markRead(_ share: RoutineShareItem) {
        var readAt = Self.readAt
        readAt[share.id] = Date()
        Self.readAt = readAt
    }

    static var readAt: [String: Date] {
        get {
            let raw = UserDefaults.standard.dictionary(forKey: "inboxReadAt") as? [String: Double] ?? [:]
            return raw.mapValues { Date(timeIntervalSince1970: $0) }
        }
        set {
            UserDefaults.standard.set(newValue.mapValues(\.timeIntervalSince1970), forKey: "inboxReadAt")
        }
    }

    private static var dismissedShares: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "dismissedRoutineShares") ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "dismissedRoutineShares") }
    }

    private static func item(from record: CKRecord) -> RoutineShareItem? {
        guard let from = record["fromUserID"] as? String,
              let routineRecordName = record["routineRecordName"] as? String else { return nil }
        return RoutineShareItem(id: record.recordID.recordName,
                                fromUserID: from,
                                fromName: record["fromName"] as? String ?? "A friend",
                                routineRecordName: routineRecordName,
                                routineName: record["routineName"] as? String ?? "a routine",
                                sentAt: record["sentAt"] as? Date ?? record.creationDate ?? .distantPast)
    }

    // MARK: - Push notifications

    #if os(iOS)
    /// Ask to show notifications, register for pushes, and subscribe to new
    /// routines and friend requests addressed to me (once per device)
    func enablePushes() async {
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        guard granted else { return }
        UIApplication.shared.registerForRemoteNotifications()
        guard let me = try? await friends.myID() else { return }

        let subscriptions: [(id: String, type: String, predicate: NSPredicate, format: String)] = [
            ("inbox-routines", InboxRecords.shareType,
             NSPredicate(format: "toUserID == %@", me), "%1$@ sent you “%2$@”"),
            ("inbox-friend-requests", FriendRecords.linkType,
             NSPredicate(format: "toUserID == %@ AND kind == %@", me, "request"), "%1$@ wants to be friends"),
            ("inbox-friend-accepts", FriendRecords.linkType,
             NSPredicate(format: "toUserID == %@ AND kind == %@", me, "accept"), "%1$@ accepted your friend request"),
        ]
        let existing = Set(((try? await publicDB.allSubscriptions()) ?? []).map(\.subscriptionID))
        for spec in subscriptions where !existing.contains(spec.id) {
            let subscription = CKQuerySubscription(recordType: spec.type, predicate: spec.predicate,
                                                   subscriptionID: spec.id, options: [.firesOnRecordCreation])
            let info = CKSubscription.NotificationInfo()
            // The format is used as-is (no Localizable.strings entry), filled
            // with the record's fields
            info.alertLocalizationKey = spec.format
            info.alertLocalizationArgs = spec.type == InboxRecords.shareType ? ["fromName", "routineName"] : ["fromName"]
            info.soundName = "default"
            info.shouldBadge = true
            subscription.notificationInfo = info
            _ = try? await publicDB.save(subscription)
        }
    }
    #endif
}

/// App-wide inbox state: the badge count and a request to open the Inbox tab
@Observable
final class InboxModel {
    static let shared = InboxModel()

    private(set) var snapshot = InboxCloudService.Snapshot()
    private(set) var errorMessage: String?
    private(set) var isLoading = false
    /// Bumped when a notification is tapped; the tab view switches to Inbox
    var openInboxRequest = 0

    var unreadCount: Int {
        let readAt = InboxCloudService.readAt
        return snapshot.requests.count + snapshot.shares.filter { InboxRecords.isUnread($0, readAt: readAt) }.count
    }

    func refresh() async {
        isLoading = true
        defer { isLoading = false }
        do {
            snapshot = try await InboxCloudService().load()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func dismiss(_ share: RoutineShareItem) {
        InboxCloudService().dismiss(share)
        snapshot.shares.removeAll { $0.id == share.id }
    }

    func markRead(_ share: RoutineShareItem) {
        InboxCloudService().markRead(share)
        // Re-assign so the badge updates
        snapshot.shares = snapshot.shares
    }

    func removeRequest(_ person: PublicPerson) {
        snapshot.requests.removeAll { $0.id == person.id }
    }
}

#if os(iOS)
/// Notifications: show banners while the app is open, refresh the inbox, and
/// open the Inbox tab when one is tapped
final class InboxAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        await InboxModel.shared.refresh()
        return [.banner, .sound, .badge]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        InboxModel.shared.openInboxRequest += 1
        await InboxModel.shared.refresh()
    }
}
#endif
