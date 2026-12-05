# Social Features & Group Workouts — Design Plan

Status: **design / discussion** (nothing implemented yet). Implementation will happen on a dedicated branch.
Last updated: 2026-12-03

This is a large overhaul. It adds user identity, friends, in-app sharing, and live group workouts where one person controls the timer for everyone. It also lays groundwork for group analytics. This document records the intended product behavior, the technical design, and the decisions still open.

---

## 1. Product vision (as specified)

### Profile
- A profile section showing your name, health stats you set (height, weight, etc.), and your workout history (the existing History tab moves here).
- Instagram-style identity: a non-unique **profile name** and a unique **handle** (e.g. `@roger`) that others can use to find and add you.

### Friends
- Add people by **phone number**, **Apple ID**, or **username**.
- Requests work like LinkedIn connections: send a request, the other person accepts or declines.

### Sharing routines
- Share a routine **as a link through any channel** (already exists: `intervaltimer://routine/<recordName>`).
- Or send it **directly to a friend in the app**, through a mailbox / chat feature.

### Group workouts
1. When starting a routine, you can **invite friends from your friends list**. They get a **push notification**.
2. When an invitee responds, their routine copy is checked:
   - **Has it and it's up to date:** it opens automatically.
   - **Has it but it's out of date:** two choices: (1) update the routine, or (2) make a copy first (keeps their version), then join.
   - **Doesn't have it:** asks permission to download it, then downloads it and joins.
3. **Anyone with the most up-to-date version can send the invite**, not just the creator.
4. **Edge case:** the original creator has unpublished changes and is invited by someone else. Ask whether they want to push their changes immediately before beginning. (If they do, everyone else's copy becomes out of date and goes through step 2.)
5. **The inviter controls the session for everyone:** begin, end, pause, play, rewind (previous), skip.
6. **Each person's own devices collect their own health data:** heart rate where available, distance, gait/running metrics, etc. Everyone gets their own stats in their own History, and this lays the groundwork for group analytics later.

### Later
- **Group analytics** (comparing members' data within a session or over time).
- **Watch-only participation** (no iPhone on you), once there's a dedicated server.
- **Forum of posted workouts** (server-based).

---

## 2. What already exists and can be reused

| Need | Existing piece |
|---|---|
| Routine serialization for sending | `SharedRoutinePayload` / `RoutineSerializer` (`SharingModels.swift`, `SharingRoutineSerializer.swift`) |
| Public routine hosting + links | `SharingCloudKitService` (CloudKit public DB, `intervaltimer://` URLs) |
| "Same routine" identity across users | `WorkoutTemplate.originalTemplateID`, `publishedRecordName`, `sourceRecordName`, `sourceUpdatedAt` |
| Update / Keep current / Make a copy | `RoutineUpdateChecker` accept/unlink flows, `ViewsTemplateEditorView` Make a Copy |
| Timer engine | `WorkoutPlayer` (flattened steps, pause/resume/skip, step events) |
| Per-person stats | `WorkoutRecorder` → `WorkoutRecord` (splits, HR series, zones, recovery, distance) |
| History & reports | History tab, `WorkoutSummaryView`, `WorkoutIntervalsView`, routine stats |
| Signals | `WorkoutFeedback` (haptics/sounds), lead-in countdown |

**Missing today:** user identity, a friend graph, messaging, push notifications for social events, a live session channel, and a "has unpublished changes" flag on routines. The iPhone app also has to keep running while locked (today the iPhone timer stops in the background).

---

## 3. Architecture overview

Three layers, deliberately separated so the live layer can move to a dedicated server later without touching the others:

```
┌───────────────────────────────────────────────────────────────┐
│ 1. Social layer (persistent): identity, friends, mailbox,      │
│    invites, shared results  →  CloudKit now, server later      │
├───────────────────────────────────────────────────────────────┤
│ 2. Content layer: routines + versions  →  existing CloudKit    │
│    public-DB publishing                                        │
├───────────────────────────────────────────────────────────────┤
│ 3. Live session layer: leader → followers timer control        │
│    → transport-agnostic protocol; SharePlay or CloudKit now,   │
│      server (WebSocket) later                                  │
└───────────────────────────────────────────────────────────────┘
        Each device: own WorkoutPlayer + WorkoutRecorder + HealthKit/GPS
```

### Key principle: control is shared, data is not
Only **timer control state** crosses the network. Every participant runs their own `WorkoutPlayer` (driven by the leader's state) and their own `WorkoutRecorder` (fed by their own watch/phone sensors). So individual stats work the same whichever transport carries the control messages, including SharePlay.

---

## 4. Live session layer (the part to discuss first)

### 4.1 Protocol (transport-agnostic)
The leader publishes a **state snapshot**, not commands:

```
SessionState {
  sessionID, routineRecordName, routineUpdatedAt,
  leaderID, version (monotonic counter),
  phase: lobby | countdown | running | paused | ended,
  stepIndex,
  stepStartedAt: Date?   // shared wall-clock time the current step started (running)
  stepElapsed: TimeInterval   // frozen elapsed (paused)
  scheduledStart: Date?  // for the 3-2-1 lead-in
}
```

- **Followers derive everything locally** from the latest snapshot. Auto-advance between intervals happens on each device's own clock, so no message is needed. Only the leader's start, pause, resume, previous, skip and end produce new snapshots.
- **Late joiners and dropped connections** just apply the latest snapshot and catch up.
- **Clock sync:** devices use network-synced wall clocks (typically within ~100 ms). The start is scheduled a few seconds ahead ("starts in 3-2-1"), so everyone begins together.
- **Leader handoff:** the leader publishes `leaderID = <other member>`; that device starts publishing. Rule: only the current leader's snapshots are accepted, and the highest `version` wins.
- **Leader drops out:** followers keep running from the last snapshot (auto-advance continues) and see "Take control". The first valid claim becomes leader.
- **Messages a follower can send:** joined / left / ready / "pause for me" (shown to the leader as "Alex needs a break", never obeyed automatically).
- **Group size:** max 10 participants.

In code, `WorkoutPlayer` gets a "follower mode" that applies snapshots. The existing `pause()`, `resume()`, `skip…` methods stay as the leader's local actions, and a `GroupSessionController` maps them to snapshots. A `SessionTransport` protocol hides how snapshots travel.

### 4.2 Transport options

| | SharePlay (GroupActivities) | CloudKit (no server) | Dedicated server (later) |
|---|---|---|---|
| Latency of pause/skip | Near-instant | ~1–3 s (followers poll the session record) | Near-instant (WebSocket) |
| Individual stats | ✅ unaffected | ✅ unaffected | ✅ unaffected |
| Joining flow | **Must be in a FaceTime call or Messages conversation** (or nearby iPhones over AirDrop). A push notification from our friends list **cannot** put someone into a SharePlay session. | Push notification → tap → joined | Push notification → tap → joined |
| Watch-only users | ❌ (Group Activities isn't available on watchOS; the iPhone relays to the watch) | ❌ in practice (the phone runs it) | ✅ |
| Offline / bad signal | Partially (nearby) | ❌ needs internet | ❌ needs internet |
| Cost | Free | Free (within CloudKit quotas; polling during sessions adds requests) | Hosting + accounts |

**The central tension:** the desired flow is "invite from friends list → push notification → tap to join". **SharePlay can't do that by itself.** It handles stats fine, but joining always goes through a FaceTime call or Messages conversation. Options:
- **A. CloudKit live session:** matches the desired flow exactly. Pause/skip reach followers ~1–3 s late (scheduled start and auto-advance stay in sync). Swap in a server later for instant control and watch-only support.
- **B. Hybrid:** friends list + push invite via CloudKit, and tapping Join opens a SharePlay hand-off. Two steps to join, more moving parts.
- **C. SharePlay-only invites for now:** invite through the system SharePlay sheet / group chats and skip in-app push invites until the server exists.

→ **Decided (2026-12-03): B, the hybrid.** Invites come from the in-app friends list as CloudKit push notifications. Tapping Join hands off to a SharePlay session (FaceTime/Messages), which carries the live control messages so they arrive instantly. The `SessionTransport` protocol keeps this swappable for a server later.

Hybrid flow details to design:
- The invite notification opens the app on a "Join group workout" screen that runs the routine version checks (§5.4). The app then starts or joins the SharePlay activity for that session (`sessionID` in the activity's metadata), using the system UI to join the leader's FaceTime/Messages conversation.
- The leader's app starts the SharePlay activity when sending invites, so a conversation exists for invitees to join.
- A participant who can't or won't join SharePlay sees "Waiting for the group…" with instructions; a fallback could follow a CloudKit copy of the session state with the ~1–3 s lag.
- Map SharePlay participants to app users with a "hello" message carrying the CloudKit user record ID.

### 4.3 Keeping devices alive
- **iPhone:** must keep running while locked during a group session (currently it suspends). Use an iPhone `HKWorkoutSession` (supported since iOS 17), or background location for GPS workouts. Required for both leader and followers.
- **Watch:** already keeps running via its `HKWorkoutSession`. In a group session the watch follows its paired iPhone (WatchConnectivity) for control state, while still recording its own sensors locally.

---

## 5. Social layer on CloudKit (until there's a server)

### 5.1 Identity
- Identify users by their CloudKit **user record ID** (stable, private, no sign-up needed).
- `UserProfile` record (public DB) holding a profile name (non-unique), handle (unique), searchable flag, and optionally a photo. Health stats stay **private** (see 5.5).
- **Unique handles:** CloudKit has no unique constraints, so claim a handle by creating a `Username` record whose **record name is the lowercased handle**. Creating a duplicate fails, which enforces uniqueness. Changing handle = claim the new one, then release the old.

### 5.2 Adding friends: decided approach (2026-12-03)
Instagram-style identity:
- **Profile name:** a non-unique display name, freely editable (e.g. "Roger Brockett").
- **Handle:** unique, e.g. `@roger`, claimed via the `Username` record-name trick (§5.1). Used for search, links, and @-mentions.

Ways to add someone in v1 (all three):
1. **Handle search:** "starts with" search over handles (and possibly profile names) in the public DB → profile card → **Add friend** (sends a request).
2. **Profile link:** `intervaltimer://user/<handle>` (becomes an `https://` universal link once a web domain exists). Shareable anywhere; opens the app on that profile.
3. **QR code:** the profile shows a QR code of the same link, for in-person adds via the Camera app.
4. *(Optional)* suggest adding a routine's creator after downloading their shared routine.

Privacy: **searchable by default**, with a setting to hide from search (link/QR still work). Public profile shows only handle, profile name, and optional photo.

Required alongside friends (App Store rules for user-to-user features): **block** and **report** users.

Not possible until the server phase: **phone number / Apple ID lookup** and contact matching. iCloud's user-discovery APIs appear to have been deprecated since iOS 17, and there's no way to verify phone ownership without SMS. Handles carry over unchanged when the server arrives.

### 5.3 Friend requests, mailbox, invites
- `FriendRequest` (from, to, status), `Message` (routine shares / text), and `SessionInvite` records.
- **Notifications:** CloudKit query subscriptions on records addressed to me give visible pushes ("Alex sent you a friend request", "Roger invited you to 3x HIIT"). CloudKit may delay or coalesce these by a few seconds. That's fine for invites, but not for timer control.
- **Privacy:** the CloudKit **public DB is readable by any user of the app**. Anything private (messages, health/results) should live in **CloudKit shares**, i.e. private zones shared only with the friends involved (e.g. one shared zone per friendship or per group), not in the public DB. The public DB holds only discoverable things (profiles, usernames, published routines).
- These records live outside SwiftData: SwiftData's automatic CloudKit sync doesn't support shared zones. Use CloudKit directly (e.g. `CKSyncEngine`) for the social layer; routines and history stay in SwiftData.

### 5.4 Routine versions in invites
- An invite carries `routineRecordName` + `routineUpdatedAt`. The invitee compares them against their local copy (`sourceRecordName` / `sourceUpdatedAt`, or `publishedRecordName` if they're the creator) to pick the flow in §1 step 2, reusing the existing update / copy logic.
- **"Can send the invite":** the inviter's copy must match the latest published version (checked against the public record before sending).
- **Creator edge case:** needs a new routine field (e.g. `lastPublishedAt`, or `hasUnpublishedChanges` set whenever an edit is saved after publishing). When the creator is invited and has unpublished changes: "You have unpublished changes. Push them now before starting?" → Push (publish, which updates the session's version and prompts others) / Start with the published version.
- Model change → new SwiftData schema version (V4) with a migration stage, per CLAUDE.md rules.

### 5.5 Profile health stats
- Height, weight, age/birthday, max HR: prefer reading from HealthKit (with permission), with manual overrides. Already partly used: max HR from date of birth for zones.
- Stored privately (SwiftData / private CloudKit). Shared with others only by explicit opt-in.

---

### 5.6 Operating cost (pre-server)
All logic runs in the app; data lives in the app's CloudKit container. Expected cost to the developer is **$0 beyond the Apple Developer Program**:
- **CloudKit public DB** (profiles, handles, search, published routines): free within Apple's limits, which scale with active users. As far as we know, exceeding them throttles requests rather than billing, but check the current terms and usage in the CloudKit Console.
- **Private/shared zones** (inbox, friend-only data, shared results): stored against the *users'* iCloud quota.
- **Push notifications** (APNs), **SharePlay**, and on-device **QR codes**: free.
- **Optional:** Universal Links (`https://` links that open the app) need a small website. Free on GitHub Pages, or about $10–15/year for a custom domain.
- **Non-monetary costs:** moderation (reviewing block/report submissions) and the development effort.
- **Full chat** would also be $0 on CloudKit, but much more work, and without live typing indicators or instant delivery. A hosted chat service (paid per user) only makes sense alongside the future server.

## 6. Individual data collection (per participant)
Unchanged pipeline (`WorkoutRecorder` → `WorkoutRecord`), extended with:
- **Watch (HealthKit, outdoor runs, Apple Watch SE / Series 6+):** heart rate, distance, active energy, plus running speed, stride length, running power, ground contact time, vertical oscillation. Store per-split averages in `IntervalSplit` (new optional fields, so it's a model change → schema version).
- **iPhone only:** GPS distance/pace; cadence/pace from Core Motion (pedometer).
- Group-session metadata on each `WorkoutRecord`: `groupSessionID`, `leaderID`, participant list. Enough to line records up for group analytics later.

## 7. Group analytics (later, groundwork now)
- After a group workout, each member can **opt in** to share a summary of their `WorkoutRecord` to the group's shared zone: totals, per-split HR/pace/recovery, no raw sample series by default.
- Health data shared with others needs explicit consent and must follow App Store health-data rules (no advertising use, clear disclosure).

## 8. Long-term architecture & future server (decided 2026-12-03)

**Near term: build to operate with no server.** CloudKit + SharePlay only, $0 operating cost.

**Long term:** a small server for exactly two things:
1. **Group sessions:** live relay of leader state (WebSocket). Replaces/augments SharePlay; enables instant control without the Messages/FaceTime step and **watch-only participants**. Ephemeral, so nothing needs storing long-term.
2. **Forum of posted workouts:** posts (routine + description), comments, likes, reports, search, ranking. **Waits for the server**; not built on CloudKit first. Existing published routines in the CloudKit public DB can be imported to seed it.

**Stays on CloudKit permanently** (never migrates): profiles, handles, friends, inbox, workout history/stats, private/shared data.

Server identity: **Sign in with Apple**, linked once to the user's CloudKit `@handle` (outside servers can't verify CloudKit identities). Adds the App Store in-app account-deletion requirement for the server account.

Expected server cost: a hosted backend's free tier at first; roughly $0–25/month until thousands of active users (verify current pricing). Phone-number verification (per-SMS cost) isn't needed, since friends stay on handles. Phone/Apple-ID friend lookup stays a possible later add-on.

Transition effort is low by design: sessions plug in through the `SessionTransport` protocol (same `SessionState` format), the forum is new, and nothing personal moves.

---

## 9. Open decisions (to discuss before implementation)
1. ~~Live transport for v1~~ → **Decided: B, the hybrid** (CloudKit push invite → SharePlay hand-off). See §4.2.
2. ~~Adding friends without a server~~ → **Decided:** profile name + unique handle; handle search + profile link + QR in v1; searchable by default with opt-out; phone / Apple ID in the server phase. See §5.2.
3. ~~Mailbox vs. chat~~ → **Decided: inbox first.** Shared routines (with an optional short note), friend requests, and group-workout invites. Built on per-conversation shared zones, so full chat can be added later without rework.
4. ~~Follower controls~~ → **Decided: request a pause.** A "Pause for me" button sends the leader a request ("Alex needs a break"); only the leader pauses the group. Followers can always leave.
5. ~~Leader drop-out~~ → **Decided: offer to take control.** Timers keep running from the last state; everyone sees "Take control" and the first to tap becomes leader (first valid claim wins, via the `version`/`leaderID` rules in §4.1).
6. ~~Maximum group size~~ → **Decided: 10 people.**
7. ~~Profile ↔ History~~ → **Decided: move into Profile.** Tabs become My Routines, Downloaded, Inbox, Profile (History inside Profile).

All open decisions are resolved as of 2026-12-03. Next step: create the feature branch and start phase 1.

## 10. Phases (each shippable), reordered 2026-12-03 so profiles come before group sessions
1. ✅ **Shared code package:** `Packages/IntervalTimerCore` (models, player, recorder) with Swift Testing tests.
2. ✅ **iPhone background running:** iOS 26+ iPhone `HKWorkoutSession` (saved to Health); iOS 18–25 GPS routines via background location; keep-screen-on toggle; audio only in background when a session or GPS legitimately keeps the app alive. Device-tested.
3. ✅ **Unpublished changes:** `hasUnpublishedChanges` on routines (schema V4), warning in the Share sheet. Device-tested.
4. ✅ **Identity & profile:** profile name + unique `@handle` (CloudKit public DB), health stats with heart rates from Health, imperial/metric units, History moved under Profile (schema V5). Device-tested.
5. ✅ **Group-session metadata** on `WorkoutRecord`: `groupSessionID`, `groupLeaderID`, participants (schema V6), set through `WorkoutRecorder.group`.
6. ✅ **Follower mode** in `WorkoutPlayer` (`timing()` / `apply(_:)`) + `SessionTransport` protocol with `LocalSessionHub` for tests; `GroupSessionController` implements the §4.1 rules (leader-only snapshots, version/ID ranking, pause requests, handoff, take control); hold button, lead-in (`LeadInCountdown`, can target a shared start time) and goal check (`IntervalDistanceTracker`) moved into the package. Not wired into the UI yet (phase 7).
7. **Live group sessions** over SharePlay: leader controls, handoff, take control, late join, per-person records.
   - 7a (built, untested on devices): iPhone. "Work Out Together" in the routine's … menu starts SharePlay (`GroupWorkout.swift`). Published routines (own or downloaded) always run the currently published version, fetched fresh; a creator with unpublished changes chooses Push & Start / Use Published Version. Followers run a temporary copy and afterwards can "Save to Downloaded" (linked to the published record, nothing republished) or "Save a Copy" (never-published routines). Lobby with Start (leader) / waiting (followers); followers get "Pause for Me" instead of controls; leader sees pause requests; "Take Control" when the leader disconnects; participants sheet with "Make Leader". On iOS 18–25 the screen is kept on during group workouts.
   - 7b (built, untested on devices): Apple Watch. Only iPhones are in SharePlay; each watch links to its own iPhone over a mirrored HealthKit workout (`PhoneWatchLink`/`GroupWatchBridge` on iPhone, `WatchGroupSession` on watch, `WatchLinkMessage` in the package). The phone launches the watch app when the lobby opens; the lobby shows ⌚ connecting/ready per person and never waits for watches. The watch follows the group's timing; the leader's watch buttons control the group, followers get Pause for Me / Leave / Take Control. Watch connected before Start: the watch saves the record + Health workout, the phone discards its own. Late watch: the phone keeps the full record and splices in the watch's heart rate (`WorkoutRecord.splice`); the watch's Health workout is discarded. Open question for device testing: whether an iPhone running its own workout session (iOS 26) can also accept a late watch's mirrored session.
8. **Friends** (built, untested on devices): handle/name search, profile link, QR, requests, block and report. Mutual friendships as one-way `FriendLink` records (each person writes their own side), `Block` and `Report` records, all in the public DB with user IDs only. Lives in Profile → Friends. No pushes yet (request badge refreshes when Profile opens).
9. **Inbox** (built, untested on devices): routines sent by friends (no notes; any future text must be private), friend requests, push notifications via CloudKit subscriptions, Inbox tab badge. Send to Friend publishes if needed. Group-workout invites land here in phase 10.
10. **Friends-list invites into live sessions**, with the version-check / update / copy / creator-push flows.
11. **Group analytics** (opt-in shared summaries, comparison views).
12. **Server (later, separate effort):** live session relay (instant control, watch-only) + workout forum, with Sign in with Apple. See §8.

## 11. Risks
- iPhone background execution during group sessions, which has to work on locked phones.
- CloudKit quotas/latency if used for live control; push delivery isn't guaranteed.
- Privacy of health data and messages (public DB is world-readable within the app).
- Shared files are duplicated between the iOS and watch targets (see CLAUDE.md). New shared session code doubles that maintenance; consider moving shared code into a Swift package as part of phase 1.
