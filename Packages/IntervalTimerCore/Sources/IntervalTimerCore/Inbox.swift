import Foundation

// Inbox (plan doc §10 phase 9): routines sent between friends. Each send is a
// `RoutineShare` record in the CloudKit public database holding only who sent
// what to whom. Read / dismissed state lives on the recipient's device.

/// A routine a friend sent me
public struct RoutineShareItem: Identifiable, Hashable, Sendable {
    /// CloudKit record name
    public var id: String
    public var fromUserID: String
    public var fromName: String
    public var routineRecordName: String
    public var routineName: String
    public var sentAt: Date

    public init(id: String, fromUserID: String, fromName: String, routineRecordName: String,
                routineName: String, sentAt: Date) {
        self.id = id
        self.fromUserID = fromUserID
        self.fromName = fromName
        self.routineRecordName = routineRecordName
        self.routineName = routineName
        self.sentAt = sentAt
    }
}

public enum InboxRecords {
    public static let shareType = "RoutineShare"

    /// Re-sending the same routine to the same friend replaces the old share
    public static func shareName(from: String, to: String, routineRecordName: String) -> String {
        "share-\(from)-\(to)-\(routineRecordName)"
    }

    /// Shares to show: only from friends, never blocked or dismissed, newest first
    public static func visibleShares(_ shares: [RoutineShareItem], friends: Set<String>,
                                     blocked: Set<String>, dismissed: Set<String>) -> [RoutineShareItem] {
        shares
            .filter { friends.contains($0.fromUserID) && !blocked.contains($0.fromUserID) && !dismissed.contains($0.id) }
            .sorted { $0.sentAt > $1.sentAt }
    }

    /// A share counts as unread until opened (re-sending makes it unread again)
    public static func isUnread(_ share: RoutineShareItem, readAt: [String: Date]) -> Bool {
        guard let read = readAt[share.id] else { return true }
        return share.sentAt > read
    }
}
