import Testing
import Foundation
import IntervalTimerCore

@Suite("Inbox")
struct InboxTests {
    private func share(_ id: String, from: String, at seconds: TimeInterval) -> RoutineShareItem {
        RoutineShareItem(id: id, fromUserID: from, fromName: from, routineRecordName: "r-\(id)",
                         routineName: "Routine \(id)", sentAt: Date(timeIntervalSince1970: seconds))
    }

    @Test("Only friends' shares show, minus blocked and dismissed, newest first")
    func visible() {
        let shares = [share("1", from: "ana", at: 100), share("2", from: "ben", at: 300),
                      share("3", from: "stranger", at: 400), share("4", from: "cy", at: 200),
                      share("5", from: "ana", at: 500)]
        let visible = InboxRecords.visibleShares(shares, friends: ["ana", "ben", "cy"],
                                                 blocked: ["cy"], dismissed: ["5"])
        #expect(visible.map(\.id) == ["2", "1"])
    }

    @Test("Unread until opened; re-sending makes it unread again")
    func unread() {
        let item = share("1", from: "ana", at: 100)
        #expect(InboxRecords.isUnread(item, readAt: [:]))
        #expect(!InboxRecords.isUnread(item, readAt: ["1": Date(timeIntervalSince1970: 150)]))
        let resent = share("1", from: "ana", at: 200)
        #expect(InboxRecords.isUnread(resent, readAt: ["1": Date(timeIntervalSince1970: 150)]))
    }

    @Test("Share record names are one per sender, recipient and routine")
    func names() {
        #expect(InboxRecords.shareName(from: "_a", to: "_b", routineRecordName: "R1") == "share-_a-_b-R1")
    }
}
