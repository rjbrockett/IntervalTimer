import Foundation

// MARK: - Codable transfer objects for sharing routines (CloudKit public database,
// group workouts, iPhone → watch)
// These are separate from the @Model classes to avoid SwiftData serialization complications.

public struct SharedRoutinePayload: Codable {
    public let formatVersion: Int
    public let originalTemplateID: UUID
    public let name: String
    public let showHeartRateZones: Bool
    public let creatorName: String
    public let updatedAt: Date
    public let blocks: [SharedBlockPayload]
    
    public init(formatVersion: Int = 1,
         originalTemplateID: UUID,
         name: String,
         showHeartRateZones: Bool,
         creatorName: String,
         updatedAt: Date = Date(),
         blocks: [SharedBlockPayload]) {
        self.formatVersion = formatVersion
        self.originalTemplateID = originalTemplateID
        self.name = name
        self.showHeartRateZones = showHeartRateZones
        self.creatorName = creatorName
        self.updatedAt = updatedAt
        self.blocks = blocks
    }
}

public struct SharedBlockPayload: Codable {
    public let name: String?
    public let repeatCount: Int
    public let sortOrder: Int
    public let intervals: [SharedIntervalPayload]
    public let childBlocks: [SharedBlockPayload]

    public init(name: String?, repeatCount: Int, sortOrder: Int,
                intervals: [SharedIntervalPayload], childBlocks: [SharedBlockPayload]) {
        self.name = name
        self.repeatCount = repeatCount
        self.sortOrder = sortOrder
        self.intervals = intervals
        self.childBlocks = childBlocks
    }
}

public struct SharedIntervalPayload: Codable {
    public let name: String
    public let duration: TimeInterval
    public let sortOrder: Int
    public let trackDistance: Bool
    public let distanceGoal: Double?
    /// Optional so payloads published before this field existed still decode
    public let isRest: Bool?

    public init(name: String, duration: TimeInterval, sortOrder: Int, trackDistance: Bool,
                distanceGoal: Double?, isRest: Bool?) {
        self.name = name
        self.duration = duration
        self.sortOrder = sortOrder
        self.trackDistance = trackDistance
        self.distanceGoal = distanceGoal
        self.isRest = isRest
    }
}
