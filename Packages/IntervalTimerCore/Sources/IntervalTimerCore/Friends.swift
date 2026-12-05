import Foundation

// Friends (plan doc §5.2). Stored in the CloudKit public database as small
// records holding only user IDs. Public records can only be changed by
// their creator, so each person writes their own side:
// - FriendLink A→B alone: A's pending request to B
// - A→B and B→A: friends
// - Block blocker→blocked: hides the blocked person everywhere

/// Another person's public profile (from their `PublicProfile` record)
public struct PublicPerson: Identifiable, Hashable, Sendable {
    /// CloudKit user record name
    public var id: String
    public var handle: String
    public var profileName: String

    public init(id: String, handle: String, profileName: String) {
        self.id = id
        self.handle = handle
        self.profileName = profileName
    }

    /// Up to two initials from the profile name, or the handle's first letter
    public var initials: String {
        let letters = profileName.split(whereSeparator: \.isWhitespace).prefix(2).compactMap(\.first)
        if !letters.isEmpty { return String(letters).uppercased() }
        return handle.first.map { String($0).uppercased() } ?? "?"
    }

    /// Profile name, or @handle if they haven't set one
    public var displayName: String {
        profileName.isEmpty ? "@\(handle)" : profileName
    }
}

/// Where I stand with another person
public enum FriendRelationship: Equatable, Sendable {
    case none
    /// I sent a request they haven't accepted
    case requested
    /// They sent me a request
    case incomingRequest
    case friends
    /// I blocked them
    case blockedByMe
    /// They blocked me (shown to me as "not found")
    case blockedMe

    /// Work out the relationship from the links and blocks between two people
    public static func between(iLinkedThem: Bool, theyLinkedMe: Bool,
                               iBlockedThem: Bool, theyBlockedMe: Bool) -> FriendRelationship {
        if iBlockedThem { return .blockedByMe }
        if theyBlockedMe { return .blockedMe }
        switch (iLinkedThem, theyLinkedMe) {
        case (true, true): return .friends
        case (true, false): return .requested
        case (false, true): return .incomingRequest
        case (false, false): return .none
        }
    }
}

/// Record names and pure helpers for the friend records
public enum FriendRecords {
    public static let linkType = "FriendLink"
    public static let blockType = "Block"
    public static let reportType = "Report"

    /// One link per direction, so sending twice is harmless
    public static func linkName(from: String, to: String) -> String {
        "link-\(from)-\(to)"
    }

    public static func blockName(blocker: String, blocked: String) -> String {
        "block-\(blocker)-\(blocked)"
    }

    /// Friends are people I linked who also linked me
    public static func friendIDs(myLinksTo: Set<String>, linksToMeFrom: Set<String>,
                                 blocked: Set<String>) -> Set<String> {
        myLinksTo.intersection(linksToMeFrom).subtracting(blocked)
    }

    /// Requests waiting for me: they linked me, I haven't linked back,
    /// and I haven't blocked or dismissed them
    public static func incomingRequestIDs(myLinksTo: Set<String>, linksToMeFrom: Set<String>,
                                          blocked: Set<String>, dismissed: Set<String>) -> Set<String> {
        linksToMeFrom.subtracting(myLinksTo).subtracting(blocked).subtracting(dismissed)
    }

    /// Normalize what's typed in search: lowercase, no "@" or surrounding spaces
    public static func searchTerm(_ text: String) -> String {
        var term = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while term.hasPrefix("@") { term.removeFirst() }
        return term
    }
}

/// Why someone is being reported
public enum ReportReason: String, CaseIterable, Codable, Sendable {
    case spam, harassment, inappropriateName, impersonation, other

    public var displayName: String {
        switch self {
        case .spam: return "Spam"
        case .harassment: return "Harassment or bullying"
        case .inappropriateName: return "Inappropriate name or handle"
        case .impersonation: return "Pretending to be someone else"
        case .other: return "Something else"
        }
    }
}

/// Profile links: intervaltimer://user/<handle>
public enum ProfileLink {
    public static func url(handle: String) -> URL? {
        URL(string: "intervaltimer://user/\(handle)")
    }

    /// The handle from a profile link, if `url` is one
    public static func handle(from url: URL) -> String? {
        guard url.scheme == "intervaltimer", url.host == "user" else { return nil }
        let handle = HandleRules.normalize(url.lastPathComponent)
        return HandleRules.isValid(handle) ? handle : nil
    }
}
