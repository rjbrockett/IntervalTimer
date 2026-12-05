# IntervalTimer - Project Context

## Overview
A multiplatform interval timer app (iOS, macOS, watchOS) built with SwiftUI and SwiftData. Users create reusable workout/study routines with nested interval blocks, then play them back with real-time tracking.

## Architecture

### Targets
- **IntervalTimer** (iOS/macOS) — Full template editor + workout playback with GPS distance
- **IntervalTimerWatch Watch App** (watchOS) — Read-only template list + workout playback with HealthKit

### Shared code: `Packages/IntervalTimerCore` (local Swift package)
Code used by both apps lives in one place: SwiftData models + migrations (`Models*.swift`), `WorkoutPlayer`, `WorkoutRecorder`, `HeartRateZone`, `TimeFormatter`, `HandleRules`, `UnitsFormatting`, `UnitsEnvironment`, group-session engine (`GroupSessionModels`, `GroupSessionController`), and workout-screen parts used by both apps (`WorkoutScreenParts`: `HoldToActivateButton`, `LeadInCountdown`, `IntervalDistanceTracker`). Both app targets link the `IntervalTimerCore` library; app files that use these types need `import IntervalTimerCore` (member import visibility is on).
- Anything the apps use must be `public` (types, properties, inits; structs need explicit public inits).
- Package settings mirror the apps: Swift 5 language mode, `defaultIsolation(MainActor.self)`, approachable-concurrency upcoming features.
- Tests: Swift Testing in `Packages/IntervalTimerCore/Tests`. Run with `swift test` from the package folder (macOS) or in Xcode. The app targets have no test target; put testable logic in the package.
- Entity names (`WorkoutTemplate`, `IntervalBlock`, `IntervalItem`, `WorkoutRecord`, `UserProfile`) must never change; a test guards this, since stores and CloudKit record types depend on them.
- New files created outside Xcode may need a second build before Xcode picks them up.

## Data Model (SwiftData)

```
WorkoutTemplate
├── name: String
├── sortOrder: Int
├── showHeartRateZones: Bool
├── blocks: [IntervalBlock]  (@Relationship, cascade delete)

IntervalBlock
├── name: String?
├── repeatCount: Int
├── sortOrder: Int
├── intervals: [IntervalItem]  (cascade delete)
├── childBlocks: [IntervalBlock]  (nested, up to 4 levels)
├── parentBlock: IntervalBlock?

IntervalItem
├── name: String
├── duration: TimeInterval
├── sortOrder: Int
├── trackDistance: Bool
├── distanceGoal: Double?  (meters, nil = no goal)
├── isRest: Bool  (rest/recovery interval; shown as recovery in reports)

WorkoutRecord  (one run of a routine — no relationship to WorkoutTemplate)
├── startedAt / endedAt, deviceName ("iPhone" / "Apple Watch"), isPartial
├── templateID, originalTemplateID, routineName (snapshot)
├── activeDuration (pauses excluded), totalDistance?, activeCalories?, avgHeartRate?, maxHeartRate?
├── zoneSecondsData / splitsData / heartRateData  (JSON blobs; use zoneSeconds / splits / heartRateSamples)
├── groupSessionID?, groupLeaderID?, participantsData  (group sessions; nil/empty when solo; use participants / isGroupWorkout)

UserProfile  (one per user, private store; syncs to the watch)
├── profileName (not unique), handle? (unique, claimed in CloudKit public DB), isSearchable
├── heightCm?, weightKg?, birthDate?, biologicalSexRaw?
├── maxHeartRate?, restingHeartRate?  (read from Apple Health, never user-entered)
├── unitsPreferenceRaw  (system / imperial / metric)
```

Models live in `Packages/IntervalTimerCore` (one copy shared by both apps).

### Workout History
- `WorkoutRecorder` (shared) turns `WorkoutPlayer.Event.stepEnded` events plus live metric closures into a `WorkoutRecord`; splits record each interval in the order performed with outcome (completed/skipped/restarted/endedEarly), per-split HR, distance, rest recovery, and `BlockContext` (enclosing blocks + repeat numbers, used for "Round 2 of 3" / "Set n")
- Rest recovery (`recoveredBPM`) = peak HR (the preceding work split's peak, or the highest reading in the rest's first 10 s — covers watch HR lag) minus HR at the rest's end. Rests record distance whenever a distance source is available (watch always; iPhone only when the routine uses GPS) to show active-rest distance/pace (hidden under 10 m)
- Routine stats show an averaged HR chart (series aligned by time into the workout) and a Recovery trend (avg drop per rest per workout)
- Records are saved when a session ends (nothing saved if ended during the 3-2-1 lead-in); partial = ended before the last interval finished
- Splits/HR series are blobs so a record syncs as one CloudKit record; deleting a routine keeps its history
- iPhone views: `WorkoutSummaryView` (shown after a workout and from lists; share exports an image), `WorkoutIntervalsView` (Rounds/Exercises), `RoutineStatsView` (from the routine's … menu), `WorkoutHistoryView` (History tab). Grouping logic lives in `WorkoutReport` (`ViewsWorkoutReport.swift`)
- Watch shows a compact `WatchWorkoutSummaryView`; full reports appear on iPhone via sync

### Data Migration (SwiftData VersionedSchema)
- `ModelsMigration.swift` (in the package) has `SchemaV1`–`SchemaV5` (frozen snapshots), `SchemaV6` (current live models), and `IntervalTimerMigrationPlan`. Stages must fetch the frozen snapshot types of their own version, never the live models
- V1→V2 is a custom stage: V2 added attribute defaults, optional relationships, and inverses (`IntervalBlock.template`, `IntervalItem.block`) for CloudKit; the stage re-links blocks/intervals by ID since inverse changes alter relationship storage. It must use the frozen `SchemaV2.*` types, never the live models
- V2→V3 is a custom stage: adds `IntervalItem.isRest` and `WorkoutRecord`; turns on `isRest` for intervals whose name contains the word "rest"
- V3→V4 is lightweight: adds `WorkoutTemplate.hasUnpublishedChanges` (set when a published routine is edited, cleared on publish/push/unpublish; shown in the Share sheet)
- V4→V5 is lightweight: adds the `UserProfile` entity
- V5→V6 is lightweight: adds `WorkoutRecord.groupSessionID`, `groupLeaderID`, `participantsData` (set via `WorkoutRecorder.group`)
- `MigrationTests` in the package write real on-disk stores with old frozen schemas and reopen them with the current one: add a case for every new schema version
- CloudKit schema must be deployed to Production (CloudKit Console) before shipping any schema change
- CloudKit model rules: every attribute needs a default or must be optional; every relationship must be optional with an inverse; no `.unique` attributes. To-many relationships are `[T]?` — read with `?? []`
- ModelContainer is initialized with `migrationPlan: IntervalTimerMigrationPlan.self`
- When adding/removing/renaming model fields, freeze the current live models as snapshot classes inside the current schema enum, create the next `SchemaVn` listing the live models, add a migration stage to `IntervalTimerMigrationPlan.stages` (models live in the package, so there is one copy)
- Lightweight migrations (adding optional fields, adding fields with defaults) use `.lightweight(fromVersion:toVersion:)`
- Custom migrations (renaming, data transforms) use `.custom(fromVersion:toVersion:willMigrate:didMigrate:)`
- Always keep the previous schema versions intact — they're needed for users upgrading from older versions

### CloudKit Sync
- Both targets use `ModelConfiguration(cloudKitDatabase: .automatic)` with shared container `iCloud.TypewriterMunky.IntervalTimer`
- `createdAt` and `updatedAt` are `Date?` (CloudKit requires non-optional properties to have static defaults; `Date()` is dynamic)
- Seed data guarded by `UserDefaults("hasSeededSampleData")` to prevent duplicates when devices sync
- Conflict resolution: last-writer-wins at property level (SwiftData/CloudKit default)
- Watch is read-only for templates, so conflicts are unlikely
- watchOS CloudKit sync can be slow (30s to several minutes) — this is normal Apple Watch behavior
- Users must be signed into iCloud for sync to work
- Switching to CloudKit-backed store creates a new store file; users must delete/reinstall after enabling

### Routine Sharing (CloudKit Public Database)
- Creator publishes routine as JSON to CloudKit public DB → generates `intervaltimer://routine/<recordName>` link
- Recipient opens link → routine downloaded into their private SwiftData store as a read-only "Downloaded" routine
- Downloaded routines sync to recipient's watch automatically (via existing `cloudKitDatabase: .automatic`)
- Tabs in ContentView: "My Routines" (owned, editable), "Downloaded" (from others, read-only), "Inbox", "Profile"
- Update flow: on app launch, checks each downloaded routine's source for newer `updatedAt`
  - **Accept Update**: replaces blocks with new version, stays linked
  - **Keep Current Version**: unlinks routine, moves to My Routines, becomes editable. No future updates.
- **Make a Copy**: deep-copies a downloaded routine into My Routines as editable. Original stays in Downloaded.
- `originalTemplateID` (UUID) identifies "the same routine" across all users — preserved through publish, download, copy, and unlink. Used for future stats comparison feature.
- Sharing fields on WorkoutTemplate: `isDownloaded`, `sourceRecordName`, `sourceUpdatedAt`, `originalTemplateID`, `isPublished`, `publishedRecordName`, `creatorName`, `hasAvailableUpdate`
- URL scheme: `intervaltimer://` (custom scheme for dev; will migrate to Universal Links with a web domain before App Store submission)
- CloudKit operations are iOS-only; watch just sees results via private DB sync
- Stats comparison is a planned future feature (architecture supports it via `originalTemplateID`)

## Profiles & Units
- Profile tab (replaces the old History tab; Workout History is pushed from Profile). Profile pushes use value-based routes (`ProfileRoute`) — don't mix view-based `NavigationLink`s into that stack, it scrambles the push order
- Always read the profile via `UserProfile.current(in:)` (creates it, merges sync duplicates into the oldest); the watch uses read-only `UserProfile.existing(in:)`
- Handles: rules in `HandleRules` (3–20 chars, `[a-z0-9_.]`, starts with a letter, reserved list). `ProfileCloudService` claims them in the CloudKit public DB: `Handle` record named by the lowercased handle (enforces uniqueness), `PublicProfile` record `profile-<userRecordID>`
- Health: `HealthProfileImporter` imports body stats on request and refreshes heart rates each time Profile opens. Max HR = highest workout HR in the past year, falling back to 220 − age when missing or lower (`effectiveMaxHeartRate()`); the watch uses it for zones
- Units: storage is always metric. `.unitsFromProfile()` at both app roots sets `@Environment(\.usesMetric)` from the profile (`.system` follows the region); format with `UnitsFormatting`

## Friends (CloudKit public DB, iPhone only)
- Mutual friendships. Public records can only be changed by their creator, so each person writes their own side: `FriendLink` `link-<from>-<to>` (A→B alone = request, both directions = friends), `Block` `block-<blocker>-<blocked>`, `Report` (reviewed manually in CloudKit Console). Records hold only user IDs; names/handles come from `PublicProfile`
- Decline hides a request on this device only (UserDefaults); the sender keeps seeing "Requested"
- Pure logic (`FriendRelationship`, `FriendRecords`, `ProfileLink`) is in the package; `FriendsCloudService` does the CloudKit work; UI in `ViewsFriends.swift` (Profile → Friends, Add Friend search + QR/link, profile card with Block/Report)
- Profile links `intervaltimer://user/<handle>` open a profile card (`ProfileLinkSheet`, from `.onOpenURL`)
- Queries need Queryable indexes in CloudKit Console: FriendLink `fromUserID`/`toUserID`, Block `blockerID`/`blockedID`, PublicProfile `handle`/`profileNameLowercased`/`isSearchable` (+ deploy to Production before release)

## Inbox (CloudKit public DB, iPhone only)
- Tabs: My Routines, Downloaded, Inbox (badge = unread routines + friend requests), Profile
- "Send to Friend" (routine … menu) publishes the routine if needed (unpublished changes → Push & Send / Send Published Version), then writes a `RoutineShare` record per friend: `share-<from>-<to>-<routineRecordName>` with `fromUserID`, `toUserID`, `fromName`, `routineRecordName`, `routineName`, `sentAt`. No notes/messages: if text is ever added it must be private (CloudKit shares), not the public DB
- Only friends can send; shares from non-friends or blocked people are ignored (`InboxRecords.visibleShares`). Read/dismissed state is on the recipient's device (UserDefaults)
- Downloading from the Inbox = same as opening a share link (linked to the published routine, so creator edits arrive as updates)
- Pushes: `InboxCloudService.enablePushes()` (first Inbox visit) asks permission, registers, and saves `CKQuerySubscription`s for RoutineShare and FriendLink (`kind` = request/accept) addressed to me; alert text comes from the record's `fromName`/`routineName`. `InboxAppDelegate` shows banners in-app and opens the Inbox on tap
- Indexes (CloudKit Console, QUERYABLE): RoutineShare `toUserID`, `fromUserID`; FriendLink `kind`

## Planned: Social Features & Group Workouts
Design (being built in phases on the `social-group-workouts` branch; §10 tracks progress): `docs/SOCIAL_AND_GROUP_WORKOUTS_PLAN.md` — profiles, friends, in-app sharing, live group workouts with one leader controlling the timer, per-person stats. Read it before working on anything social, sharing, or multi-device.

## Key Files

### iOS Target (IntervalTimer/)
| File | Purpose |
|------|---------|
| `IntervalTimerApp.swift` | @main entry, ModelContainer setup, `.onOpenURL` handler for share links |
| `ContentView.swift` | TabView: My Routines, Downloaded, Profile tabs; import flow for incoming links |
| `ViewsTemplateEditorView.swift` | Full editor: view/edit mode toggle, blocks, intervals, share button, update banner, Make a Copy |
| `WorkoutSessionView.swift` | iOS workout playback with controls, progress bar |
| `LocationManager.swift` | CoreLocation GPS distance tracking (background-capable) |
| `PhoneWorkoutSession.swift` | iOS 26+ iPhone `HKWorkoutSession`: keeps workouts running while locked, saves to Health |
| `ViewsProfileView.swift` | Profile tab: name/handle setup, health stats, units, search toggle, Workout History link |
| `ProfileCloudService.swift` | CloudKit public DB: handle availability/claim, public profile |
| `HealthProfileImporter.swift` | Reads body stats and heart rates from Apple Health |
| `FriendsCloudService.swift` | Friends in CloudKit: overview, search, requests, block, report |
| `ViewsFriends.swift` | Friends list, Add Friend (search, QR code, link), profile card, report sheet |
| `InboxCloudService.swift` | Routine shares, push subscriptions, `InboxModel` (badge), notification app delegate |
| `ViewsInbox.swift` | Inbox tab, routine preview + Download, Send to Friend picker |
| `GroupWorkout.swift` | SharePlay group workouts: activity, transport, `GroupWorkoutCoordinator` (start/join, routine hand-off, save routine afterwards) |
| `PhoneWatchLink.swift` | Group workouts with Apple Watch: mirrored-workout link to the watch, `GroupWatchBridge` (launch watch app, relay timing/status/commands, record hand-off) |
| `ModelsWorkoutTemplate.swift` | WorkoutTemplate @Model — in `IntervalTimerCore` package |
| `ModelsIntervalBlock.swift` | IntervalBlock @Model with nesting — in `IntervalTimerCore` package |
| `ModelsIntervalItem.swift` | IntervalItem @Model — in `IntervalTimerCore` package |
| `WorkoutPlayer.swift` | Flattens template hierarchy into linear PlaybackSteps, handles timing/controls — in `IntervalTimerCore` package |
| `ModelsMigration.swift` | VersionedSchema (SchemaV1) + SchemaMigrationPlan — in `IntervalTimerCore` package |
| `UtilitiesTimeFormatter.swift` | Time formatting utilities — in `IntervalTimerCore` package |
| `SharingModels.swift` | Codable transfer structs for JSON serialization — in `IntervalTimerCore` package |
| `SharingRoutineSerializer.swift` | Convert between SwiftData models and Codable payloads — in `IntervalTimerCore` package |
| `SharingCloudKitService.swift` | CloudKit public DB: publish, fetch, unpublish, update check |
| `SharingUpdateChecker.swift` | On-launch update checking, accept/unlink flows |
| `ShareRoutineView.swift` | Publishing UI: creator name, link copy/share, push update, unpublish |

### Watch Target (IntervalTimerWatch Watch App/)
| File | Purpose |
|------|---------|
| `IntervalTimerWatchApp.swift` | @main entry, ModelContainer setup |
| `WatchContentView.swift` | Routine list, seed data (5 sample routines) |
| `WorkoutSessionView.swift` | Watch workout: TabView (primary metrics + secondary metrics), inline controls, heart rate zone background |
| `HealthKitManager.swift` | HKWorkoutSession, heart rate, calories, distance, heart rate zones (220 - age), mirroring to iPhone |
| `WatchGroupWorkout.swift` | Group workouts opened by the iPhone: `WatchGroupSession` (mirrored link, follows group timing), app delegate, presenter |
| Models, player, recorder | From the `IntervalTimerCore` package |


## Key Features & Implementation Details

### View/Edit Mode (ViewsTemplateEditorView)
- `@State private var isEditing` toggles between read-only view and full editor
- Edit mode: pencil toolbar button enters, Done saves + exits, Cancel reverts via child ModelContext
- `@State private var editMode` synced with `isEditing` via `.onChange`, passed as `.environment(\.editMode, $editMode)` to enable drag handles
- `.navigationBarBackButtonHidden(isEditing)` prevents accidental navigation

### Transactional Editing
- TemplateEditorView creates a child `ModelContext` for editing
- Cancel discards by re-fetching from the container
- Done saves the child context

### Keyboard Handling (iOS)
- `NumericTextField` and `DecimalTextField` are `UIViewRepresentable` wrappers
- Use UIKit `UIToolbar` as `inputAccessoryView` with bold "Done" button
- Must use explicit `title: "Done"` (not `.barButtonSystemItem: .done` which renders as checkmark in iOS 26)
- `.scrollDismissesKeyboard(.immediately)` on the editor list

### Pace Indicator (replaced live heart rate zones)
- For timed intervals with a distance goal: `PaceGuide` (package) projects the finish from your speed over the last ~20 s (no verdict in the first 10 s) → on pace (green), speed up (orange, projected below a bar that rises from 95% of the goal at the start to 100% at the end), ease off (blue, >110%)
- Watch: background tint at 30% + a narrow column on the right edge (▲/✓/▼ over the current pace); iPhone: tint at 15% + ▲ 9:42/mi label under the countdown
- Heart rate zones are no longer shown live and the per-routine toggle is gone; `showHeartRateZones` stays in the model (unused) to avoid a schema change. Time in zones is still recorded on the watch for summaries (max HR from the profile, else 220 − age)

### Distance Tracking
- iOS: CoreLocation (`LocationManager`), 5m filter, ignores >20m accuracy and >100m jumps
- Watch: HealthKit `distanceWalkingRunning` from HKWorkoutSession
- Per-interval toggle + optional distance goal (stored in meters, displayed in km or mi per the units setting)
- Primary page shows goal progress; secondary page shows total distance only

### Untimed Intervals (Manual Advance)
- Duration of 0 means "no timer" — interval only advances when user presses Next
- `WorkoutPlayer.isCurrentStepUntimed` returns true when `currentStep.duration <= 0`
- Auto-advance logic skips untimed steps (`duration > 0` check)
- UI shows elapsed time counting up in gray (instead of countdown)
- DurationPickerView has "No Timer (manual advance)" toggle that sets duration to 0
- `formatDuration` returns "Manual" for duration ≤ 0
- An untimed interval with a distance goal ends automatically when the goal is reached (`WorkoutPlayer.finishUntimedStep()`; completes the workout if it's the last step). In group workouts only the leader's phone distance moves the group on

### Workout Playback (WorkoutPlayer)
- Flattens nested blocks into linear `[PlaybackStep]` array respecting repeatCount
- States: `.running`, `.paused`, `.ended`
- Skip to next/previous (previous rewinds if >3s into step)
- Auto-advances when step duration exceeded (skips untimed steps)
- Timer fires every 0.1 seconds

### Watch Workout UI
- Primary page: interval name, countdown (48pt), info row (HR · elapsed · step), NEXT label, backward/pause/forward buttons
- Secondary page (swipe right): calories, heart rate, total distance, elapsed time
- Pause overlay: Resume + End Workout buttons (swipe left to resume)
- Navigation bar hidden (`.toolbar(.hidden, for: .navigationBar)`)
- End Workout dismisses fullScreenCover back to routine list

## Code Style
- SwiftUI with @Observable (not Combine)
- PascalCase types, camelCase properties
- 4-space indentation
- `#if os(iOS)` / `#if os(macOS)` for platform-specific code
- Testing framework: Swift Testing (not XCTest)

## Naming
- User-facing: "Routines" (not "Templates" or "Workouts")
- Internal code still uses `template`/`WorkoutTemplate` variable names

## Rules

Reread this document with every prompt, and always follow the directions contained inside.

### Design Decisions
- **NEVER** make design decisions without explicitly checking with the user first. Always ask before removing features, changing approaches, or abandoning a requested feature. This is non-negotiable.

### Communication
- Be concise in responses. Don't over-explain or narrate your thought process at length.
- Don't flip-flop between approaches. Pick a direction, commit to it, and only change course if the user says it's wrong.

### Git
- **NEVER** commit, push, or pull without the user explicitly asking for it.
- **Do not** add `Co-Authored-By: Claude` or cite Claude as an author on commits. Use only the user's identity.
