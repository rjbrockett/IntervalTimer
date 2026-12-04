import Testing
import Foundation
import SwiftData
@testable import IntervalTimerCore

/// Writes a store with an older frozen schema, then reopens it with the
/// current schema + migration plan, the way an app update would.
@Suite("Migrations", .serialized)
struct MigrationTests {

    private func makeStoreURL() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("IntervalTimerMigrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("test.store")
    }

    private func openCurrent(at url: URL) throws -> ModelContainer {
        try ModelContainer(for: Schema(versionedSchema: SchemaV6.self),
                           migrationPlan: IntervalTimerMigrationPlan.self,
                           configurations: [ModelConfiguration(url: url)])
    }

    @Test("V3 store upgrades to V4 with data intact and no unpublished changes")
    func v3ToV4() throws {
        let url = try makeStoreURL()
        do {
            let old = try ModelContainer(for: Schema(versionedSchema: SchemaV3.self),
                                         configurations: [ModelConfiguration(url: url)])
            let context = ModelContext(old)
            let template = SchemaV3.WorkoutTemplate()
            template.name = "Published Routine"
            template.isPublished = true
            context.insert(template)
            let record = SchemaV3.WorkoutRecord()
            record.routineName = "Published Routine"
            record.activeDuration = 540
            context.insert(record)
            try context.save()
        }

        let context = ModelContext(try openCurrent(at: url))
        let templates = try context.fetch(FetchDescriptor<WorkoutTemplate>())
        #expect(templates.map(\.name) == ["Published Routine"])
        #expect(templates.first?.isPublished == true)
        #expect(templates.first?.hasUnpublishedChanges == false)

        let records = try context.fetch(FetchDescriptor<WorkoutRecord>())
        #expect(records.map(\.activeDuration) == [540])
    }

    @Test("V4 store upgrades to V5 keeping data and the unpublished flag; profile can be created")
    func v4ToV5() throws {
        let url = try makeStoreURL()
        do {
            let old = try ModelContainer(for: Schema(versionedSchema: SchemaV4.self),
                                         configurations: [ModelConfiguration(url: url)])
            let context = ModelContext(old)
            let template = SchemaV4.WorkoutTemplate()
            template.name = "Edited Routine"
            template.isPublished = true
            template.hasUnpublishedChanges = true
            context.insert(template)
            try context.save()
        }

        let context = ModelContext(try openCurrent(at: url))
        let template = try #require(try context.fetch(FetchDescriptor<WorkoutTemplate>()).first)
        #expect(template.name == "Edited Routine")
        #expect(template.hasUnpublishedChanges)

        let profile = try UserProfile.current(in: context)
        profile.profileName = "Roger Brockett"
        try context.save()
        #expect(try context.fetch(FetchDescriptor<UserProfile>()).count == 1)
    }

    @Test("V5 store upgrades to V6 keeping records and profile; group fields start empty")
    func v5ToV6() throws {
        let url = try makeStoreURL()
        do {
            let old = try ModelContainer(for: Schema(versionedSchema: SchemaV5.self),
                                         configurations: [ModelConfiguration(url: url)])
            let context = ModelContext(old)
            let record = SchemaV5.WorkoutRecord()
            record.routineName = "Solo Run"
            record.activeDuration = 600
            context.insert(record)
            let profile = SchemaV5.UserProfile()
            profile.handle = "roger"
            profile.unitsPreferenceRaw = "metric"
            context.insert(profile)
            try context.save()
        }

        let context = ModelContext(try openCurrent(at: url))
        let record = try #require(try context.fetch(FetchDescriptor<WorkoutRecord>()).first)
        #expect(record.routineName == "Solo Run")
        #expect(record.activeDuration == 600)
        #expect(!record.isGroupWorkout)
        #expect(record.groupLeaderID == nil)
        #expect(record.participants.isEmpty)

        let profile = try #require(UserProfile.existing(in: context))
        #expect(profile.handle == "roger")
        #expect(profile.unitsPreference == .metric)
    }

    @Test("V2 store upgrades through V3 to V4, flagging rest intervals")
    func v2ToV4() throws {
        let url = try makeStoreURL()
        do {
            let old = try ModelContainer(for: Schema(versionedSchema: SchemaV2.self),
                                         configurations: [ModelConfiguration(url: url)])
            let context = ModelContext(old)
            let template = SchemaV2.WorkoutTemplate()
            template.name = "Old Routine"
            let block = SchemaV2.IntervalBlock()
            let work = SchemaV2.IntervalItem()
            work.name = "Sprint"
            let rest = SchemaV2.IntervalItem()
            rest.name = "Active Rest"
            rest.sortOrder = 1
            block.intervals = [work, rest]
            template.blocks = [block]
            context.insert(template)
            try context.save()
        }

        let context = ModelContext(try openCurrent(at: url))
        let template = try #require(try context.fetch(FetchDescriptor<WorkoutTemplate>()).first)
        #expect(template.name == "Old Routine")
        let intervals = template.sortedBlocks.first?.sortedIntervals ?? []
        #expect(intervals.map(\.name) == ["Sprint", "Active Rest"])
        #expect(intervals.map(\.isRest) == [false, true])
    }
}
