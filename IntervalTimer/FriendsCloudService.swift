import Foundation
import CloudKit
import IntervalTimerCore

/// Friends in the CloudKit public database (see `FriendRecords` in the
/// package for the record layout). Records hold only user IDs; names and
/// handles come from each person's `PublicProfile`.
///
/// Queries need these fields marked Queryable in the CloudKit Console:
/// FriendLink `fromUserID`, `toUserID`; Block `blockerID`, `blockedID`;
/// PublicProfile `handle`, `profileNameLowercased`, `isSearchable`.
@MainActor
final class FriendsCloudService {
    private let container = CKContainer(identifier: "iCloud.TypewriterMunky.IntervalTimer")
    private var publicDB: CKDatabase { container.publicCloudDatabase }
    private let profiles = ProfileCloudService()

    /// Everything the Friends screen shows
    struct Overview {
        var friends: [PublicPerson] = []
        var requests: [PublicPerson] = []
        var blocked: [PublicPerson] = []
    }

    enum FriendsError: LocalizedError {
        case notSignedIn
        var errorDescription: String? { "Sign in to iCloud in Settings to use Friends." }
    }

    // MARK: - Reading

    func overview() async throws -> Overview {
        let me = try await myID()
        async let mine = userIDs(FriendRecords.linkType, where: "fromUserID", is: me, take: "toUserID")
        async let toMe = userIDs(FriendRecords.linkType, where: "toUserID", is: me, take: "fromUserID")
        async let blockedByMe = userIDs(FriendRecords.blockType, where: "blockerID", is: me, take: "blockedID")
        async let blockedMe = userIDs(FriendRecords.blockType, where: "blockedID", is: me, take: "blockerID")
        let (myLinks, linksToMe, iBlocked, theyBlocked) = try await (mine, toMe, blockedByMe, blockedMe)

        let hidden = iBlocked.union(theyBlocked)
        let friendIDs = FriendRecords.friendIDs(myLinksTo: myLinks, linksToMeFrom: linksToMe, blocked: hidden)
        let requestIDs = FriendRecords.incomingRequestIDs(myLinksTo: myLinks, linksToMeFrom: linksToMe,
                                                          blocked: hidden, dismissed: Self.dismissedRequests)
        let people = try await self.people(friendIDs.union(requestIDs).union(iBlocked))
        func sorted(_ ids: Set<String>) -> [PublicPerson] {
            ids.compactMap { people[$0] }.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        }
        return Overview(friends: sorted(friendIDs), requests: sorted(requestIDs), blocked: sorted(iBlocked))
    }

    /// Searchable people whose handle or name starts with `text`
    func search(_ text: String) async throws -> [PublicPerson] {
        let term = FriendRecords.searchTerm(text)
        guard !term.isEmpty else { return [] }
        let me = try await myID()
        async let byHandle = profileRecords(NSPredicate(format: "handle BEGINSWITH %@ AND isSearchable == 1", term))
        async let byName = profileRecords(NSPredicate(format: "profileNameLowercased BEGINSWITH %@ AND isSearchable == 1", term))
        async let blockedMe = userIDs(FriendRecords.blockType, where: "blockedID", is: me, take: "blockerID")
        async let blockedByMe = userIDs(FriendRecords.blockType, where: "blockerID", is: me, take: "blockedID")
        let (handles, names, hiddenA, hiddenB) = try await (byHandle, byName, blockedMe, blockedByMe)
        let hidden = hiddenA.union(hiddenB).union([me])

        var seen = Set<String>()
        return (handles + names).compactMap(Self.person).filter { person in
            !hidden.contains(person.id) && seen.insert(person.id).inserted
        }
    }

    /// Someone's profile by handle (profile links / QR codes). Nil if there's
    /// no such handle or they've blocked me.
    func person(handle: String) async throws -> PublicPerson? {
        let handle = HandleRules.normalize(handle)
        guard HandleRules.isValid(handle) else { return nil }
        let owner: String
        do {
            let reservation = try await publicDB.record(for: CKRecord.ID(recordName: handle))
            guard let id = reservation["ownerUserID"] as? String else { return nil }
            owner = id
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
        let me = try await myID()
        guard owner != me, try await relationship(with: owner) != .blockedMe else { return nil }
        return try await people([owner])[owner]
    }

    func relationship(with userID: String) async throws -> FriendRelationship {
        let me = try await myID()
        let ids = [
            FriendRecords.linkName(from: me, to: userID),
            FriendRecords.linkName(from: userID, to: me),
            FriendRecords.blockName(blocker: me, blocked: userID),
            FriendRecords.blockName(blocker: userID, blocked: me),
        ].map { CKRecord.ID(recordName: $0) }
        let results = try await publicDB.records(for: ids)
        func exists(_ index: Int) -> Bool {
            (try? results[ids[index]]?.get()) != nil
        }
        return .between(iLinkedThem: exists(0), theyLinkedMe: exists(1),
                        iBlockedThem: exists(2), theyBlockedMe: exists(3))
    }

    // MARK: - Changing

    /// Send a request, or accept theirs (both are "link me → them")
    func link(to userID: String) async throws {
        let me = try await myID()
        // Accepting if they already linked me; otherwise it's a new request
        let isAccept = (try? await publicDB.record(for: CKRecord.ID(recordName: FriendRecords.linkName(from: userID, to: me)))) != nil
        let record = CKRecord(recordType: FriendRecords.linkType,
                              recordID: CKRecord.ID(recordName: FriendRecords.linkName(from: me, to: userID)))
        record["fromUserID"] = me
        record["toUserID"] = userID
        record["createdAt"] = Date() as NSDate
        // For the push notification text ("Roger wants to be friends")
        record["fromName"] = try await myPublicName()
        record["kind"] = isAccept ? "accept" : "request"
        try await saveIgnoringExisting(record)
        Self.dismissedRequests.remove(userID)
    }

    /// Cancel my request, or unfriend (removes my side)
    func unlink(from userID: String) async throws {
        let me = try await myID()
        try await deleteIgnoringMissing(CKRecord.ID(recordName: FriendRecords.linkName(from: me, to: userID)))
    }

    /// Hide a request on this device (the sender isn't told)
    func dismissRequest(from userID: String) {
        Self.dismissedRequests.insert(userID)
    }

    func block(_ userID: String) async throws {
        let me = try await myID()
        let record = CKRecord(recordType: FriendRecords.blockType,
                              recordID: CKRecord.ID(recordName: FriendRecords.blockName(blocker: me, blocked: userID)))
        record["blockerID"] = me
        record["blockedID"] = userID
        try await saveIgnoringExisting(record)
        try await unlink(from: userID)
    }

    func unblock(_ userID: String) async throws {
        let me = try await myID()
        try await deleteIgnoringMissing(CKRecord.ID(recordName: FriendRecords.blockName(blocker: me, blocked: userID)))
    }

    /// File a report for manual review (CloudKit Console)
    func report(_ userID: String, reason: ReportReason, note: String) async throws {
        let me = try await myID()
        let record = CKRecord(recordType: FriendRecords.reportType)
        record["reporterID"] = me
        record["reportedID"] = userID
        record["reason"] = reason.rawValue
        record["note"] = String(note.prefix(500))
        record["createdAt"] = Date() as NSDate
        _ = try await publicDB.save(record)
    }

    // MARK: - Helpers

    /// My name as others see it (profile name, else @handle)
    func myPublicName() async throws -> String {
        let me = try await myID()
        let record = try? await publicDB.record(for: CKRecord.ID(recordName: "profile-\(me)"))
        if let name = record?["profileName"] as? String, !name.isEmpty { return name }
        if let handle = record?["handle"] as? String { return "@\(handle)" }
        return "Someone"
    }

    func myID() async throws -> String {
        do {
            return try await profiles.currentUserRecordName()
        } catch {
            throw FriendsError.notSignedIn
        }
    }

    /// One field's values from every record of `type` where `field == value`
    func userIDs(_ type: String, where field: String, is value: String, take: String) async throws -> Set<String> {
        let query = CKQuery(recordType: type, predicate: NSPredicate(format: "%K == %@", field, value))
        var ids = Set<String>()
        var cursor: CKQueryOperation.Cursor?
        var results: [(CKRecord.ID, Result<CKRecord, Error>)]
        var next: CKQueryOperation.Cursor?
        do {
            (results, next) = try await publicDB.records(matching: query, resultsLimit: 200)
        } catch let error as CKError where error.code == .unknownItem {
            // The record type doesn't exist yet (nobody has created one)
            return []
        }
        repeat {
            for (_, result) in results {
                if let id = (try? result.get())?[take] as? String { ids.insert(id) }
            }
            cursor = next
            if let cursor {
                (results, next) = try await publicDB.records(continuingMatchFrom: cursor, resultsLimit: 200)
            }
        } while cursor != nil
        return ids
    }

    private func profileRecords(_ predicate: NSPredicate) async throws -> [CKRecord] {
        let query = CKQuery(recordType: ProfileCloudService.profileRecordType, predicate: predicate)
        do {
            let (results, _) = try await publicDB.records(matching: query, resultsLimit: 25)
            return results.compactMap { try? $0.1.get() }
        } catch let error as CKError where error.code == .unknownItem {
            return []
        }
    }

    /// Public profiles for user IDs (people without one are left out)
    private func people(_ ids: Set<String>) async throws -> [String: PublicPerson] {
        guard !ids.isEmpty else { return [:] }
        let recordIDs = ids.map { CKRecord.ID(recordName: "profile-\($0)") }
        let results = try await publicDB.records(for: recordIDs)
        var people: [String: PublicPerson] = [:]
        for (_, result) in results {
            if let record = try? result.get(), let person = Self.person(from: record) {
                people[person.id] = person
            }
        }
        return people
    }

    private static func person(from record: CKRecord) -> PublicPerson? {
        guard let id = record["ownerUserID"] as? String, let handle = record["handle"] as? String else { return nil }
        return PublicPerson(id: id, handle: handle, profileName: record["profileName"] as? String ?? "")
    }

    private func saveIgnoringExisting(_ record: CKRecord) async throws {
        do {
            _ = try await publicDB.modifyRecords(saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged)
                .saveResults[record.recordID]?.get()
        } catch let error as CKError where error.code == .serverRecordChanged {
            // Already exists (e.g. sent twice) — nothing to do
        }
    }

    private func deleteIgnoringMissing(_ id: CKRecord.ID) async throws {
        do {
            _ = try await publicDB.deleteRecord(withID: id)
        } catch let error as CKError where error.code == .unknownItem {
            // Already gone
        }
    }

    /// Requests hidden with Decline (this device only)
    private static var dismissedRequests: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "dismissedFriendRequests") ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "dismissedFriendRequests") }
    }
}
