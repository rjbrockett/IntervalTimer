import Testing
import Foundation
import IntervalTimerCore

@Suite("Friends")
struct FriendsTests {
    @Test("Relationship follows the links and blocks in each direction", arguments: [
        (false, false, false, false, FriendRelationship.none),
        (true, false, false, false, .requested),
        (false, true, false, false, .incomingRequest),
        (true, true, false, false, .friends),
        (true, true, true, false, .blockedByMe),
        (true, true, false, true, .blockedMe),
        (false, true, true, true, .blockedByMe),
    ])
    func relationship(mine: Bool, theirs: Bool, iBlocked: Bool, theyBlocked: Bool, expected: FriendRelationship) {
        #expect(FriendRelationship.between(iLinkedThem: mine, theyLinkedMe: theirs,
                                           iBlockedThem: iBlocked, theyBlockedMe: theyBlocked) == expected)
    }

    @Test("Friends need links both ways; requests exclude blocked and dismissed people")
    func lists() {
        let mine: Set = ["ben", "cy", "dee"]
        let toMe: Set = ["ben", "cy", "eve", "fay", "gus"]
        #expect(FriendRecords.friendIDs(myLinksTo: mine, linksToMeFrom: toMe, blocked: ["cy"]) == ["ben"])
        #expect(FriendRecords.incomingRequestIDs(myLinksTo: mine, linksToMeFrom: toMe,
                                                 blocked: ["fay"], dismissed: ["gus"]) == ["eve"])
    }

    @Test("Record names are one per direction")
    func recordNames() {
        #expect(FriendRecords.linkName(from: "_a", to: "_b") == "link-_a-_b")
        #expect(FriendRecords.linkName(from: "_b", to: "_a") != FriendRecords.linkName(from: "_a", to: "_b"))
        #expect(FriendRecords.blockName(blocker: "_a", blocked: "_b") == "block-_a-_b")
    }

    @Test("Search terms drop @ and spaces")
    func searchTerm() {
        #expect(FriendRecords.searchTerm("  @Roger ") == "roger")
        #expect(FriendRecords.searchTerm("Roger B") == "roger b")
    }

    @Test("Profile links round-trip; other links are ignored")
    func profileLinks() throws {
        let url = try #require(ProfileLink.url(handle: "roger_b"))
        #expect(url.absoluteString == "intervaltimer://user/roger_b")
        #expect(ProfileLink.handle(from: url) == "roger_b")
        #expect(ProfileLink.handle(from: try #require(URL(string: "intervaltimer://user/Roger_B"))) == "roger_b")
        #expect(ProfileLink.handle(from: try #require(URL(string: "intervaltimer://routine/abc"))) == nil)
        #expect(ProfileLink.handle(from: try #require(URL(string: "intervaltimer://user/no"))) == nil)
    }

    @Test("Initials fall back to the handle")
    func initials() {
        #expect(PublicPerson(id: "1", handle: "rog", profileName: "Roger Brockett").initials == "RB")
        #expect(PublicPerson(id: "1", handle: "rog", profileName: "").initials == "R")
        #expect(PublicPerson(id: "1", handle: "rog", profileName: "").displayName == "@rog")
    }
}
