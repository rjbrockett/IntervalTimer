import Foundation
import CloudKit
import IntervalTimerCore

/// Public identity in the CloudKit public database:
/// - `Handle` records reserve a handle: the record name *is* the lowercased
///   handle, so CloudKit's unique record IDs enforce one owner per handle.
///   Only the creator can modify or delete a public record, so nobody else
///   can take or release it.
/// - One `PublicProfile` record per user holds what others can see
///   (handle, profile name, searchable). Health stats are never published.
@MainActor
final class ProfileCloudService {
    static let handleRecordType = "Handle"
    static let profileRecordType = "PublicProfile"

    private let container = CKContainer(identifier: "iCloud.TypewriterMunky.IntervalTimer")
    private var publicDB: CKDatabase { container.publicCloudDatabase }

    enum Availability: Equatable {
        case available
        /// Already yours (e.g. claimed from another device)
        case yours
        case taken
        case invalid(HandleRules.Problem)
    }

    enum ProfileError: LocalizedError {
        case notSignedIn
        case handleTaken
        case invalidHandle(HandleRules.Problem)

        var errorDescription: String? {
            switch self {
            case .notSignedIn: return "Sign in to iCloud in Settings to create a profile."
            case .handleTaken: return "That handle was just taken. Try another."
            case .invalidHandle(let problem): return problem.message
            }
        }
    }

    // MARK: - Availability

    func availability(of rawHandle: String) async throws -> Availability {
        let handle = HandleRules.normalize(rawHandle)
        if let problem = HandleRules.problem(with: handle) {
            return .invalid(problem)
        }
        do {
            let record = try await publicDB.record(for: CKRecord.ID(recordName: handle))
            let me = try await currentUserRecordName()
            return record["ownerUserID"] as? String == me ? .yours : .taken
        } catch let error as CKError where error.code == .unknownItem {
            return .available
        }
    }

    // MARK: - Claim / update

    /// Reserve `rawHandle`, publish the public profile, release the previous
    /// handle (if changing), and store the handle on the local profile.
    func claim(handle rawHandle: String, for profile: UserProfile) async throws {
        let handle = HandleRules.normalize(rawHandle)
        if let problem = HandleRules.problem(with: handle) {
            throw ProfileError.invalidHandle(problem)
        }
        let me = try await currentUserRecordName()

        if profile.handle != handle {
            let reservation = CKRecord(recordType: Self.handleRecordType,
                                       recordID: CKRecord.ID(recordName: handle))
            reservation["ownerUserID"] = me
            do {
                // .ifServerRecordUnchanged fails if the handle already exists,
                // so two people can't claim it at the same moment
                _ = try await publicDB.modifyRecords(saving: [reservation], deleting: [],
                                                     savePolicy: .ifServerRecordUnchanged)
                    .saveResults[reservation.recordID]?.get()
            } catch let error as CKError where error.code == .serverRecordChanged {
                if try await availability(of: handle) != .yours {
                    throw ProfileError.handleTaken
                }
            }
        }

        let previous = profile.handle
        profile.handle = handle
        do {
            try await publishProfile(profile)
        } catch {
            // Keep the local profile consistent with what's public
            profile.handle = previous
            throw error
        }

        // Release the old handle only after the new one is safely ours
        if let previous, previous != handle {
            _ = try? await publicDB.deleteRecord(withID: CKRecord.ID(recordName: previous))
        }
    }

    /// Create or update the public profile record from the local profile
    func publishProfile(_ profile: UserProfile) async throws {
        guard let handle = profile.handle else { return }
        let me = try await currentUserRecordName()
        let recordID = CKRecord.ID(recordName: "profile-\(me)")

        let record: CKRecord
        do {
            record = try await publicDB.record(for: recordID)
        } catch let error as CKError where error.code == .unknownItem {
            record = CKRecord(recordType: Self.profileRecordType, recordID: recordID)
        }
        record["handle"] = handle
        record["profileName"] = profile.profileName
        // Lowercased copy for case-insensitive "starts with" search
        record["profileNameLowercased"] = profile.profileName.lowercased()
        record["isSearchable"] = profile.isSearchable ? 1 : 0
        record["ownerUserID"] = me
        _ = try await publicDB.save(record)
    }

    // MARK: - Helpers

    private func currentUserRecordName() async throws -> String {
        guard try await container.accountStatus() == .available else {
            throw ProfileError.notSignedIn
        }
        return try await container.userRecordID().recordName
    }
}
