import Foundation
import Observation
import OpenCircuitKit
import os
import ZeppKit

// The Amazfit Helio Strap as a `WearableSession` (#215 phase 3). One session per connection, like
// `RingSession`. It holds no CoreBluetooth: `HelioConnection` moves bytes between the radio and this
// class through `HelioTransport`, so the whole flow runs in tests against `FakeZeppDevice`.
//
// Connection sequence, mirroring HelioVerify (proven on a real strap, ZEPP_PROTOCOL.md §10.1):
//   read DIS hardware revision + battery level → enable notify on …0017 (+ …0016) → auth (§4) →
//   services list (§5.2) → device info (§5.3) → battery (§5.3) → set the clock (§5.1, decision 9) →
//   HEALTH recording switches (§5.5) → find-device capabilities (§11.2) → alarm list (§12) →
//   haptic alert settings (§13.4, read-only) → history fetch over Path A (§6), then Apple Health.
// Without a usable key the session stays keyless: standard 0x2A37 heart rate only, if the strap
// sends it unauthenticated (§7.1 Tier 0, decision 7). Nothing is ever written at setup except the
// clock (§15.1); alarm writes happen only on an explicit user edit, one slot at a time.

let helioLog = Logger(subsystem: "com.standardsoftwaresolutions.opencircuit", category: "helio")

/// The link-level half of a strap connection. `HelioConnection` implements it over CoreBluetooth;
/// the tests implement it over `FakeZeppDevice`.
@MainActor
protocol HelioTransport: AnyObject {
    /// The characteristic was discovered on this connection.
    func has(_ characteristic: ZeppCharacteristic) -> Bool
    /// The characteristic supports notifications.
    func canNotify(_ characteristic: ZeppCharacteristic) -> Bool
    /// The standard Heart Rate service (`0x180D`, §2) was discovered on this connection. Only read
    /// when `0x2A37` is missing, to say whether the whole service or just the characteristic is gone.
    var heartRateServiceDiscovered: Bool { get }
    /// How many `0x2A37` characteristics this connection's discovery found (decision 121h, counts only).
    var heartRateCharacteristicCount: Int { get }
    /// The "(MTU − 3)" term for chunking (§3.2): the OS-negotiated value, never a hard-coded one.
    var maxWriteLength: Int { get }
    func write(_ write: ZeppWrite)
    func setNotify(_ characteristic: ZeppCharacteristic, enabled: Bool)
    func read(_ characteristic: ZeppCharacteristic)
}

/// One reading shown in the app only (stress, PAI: decision 15).
struct HelioReading: Equatable {
    let value: Double
    let at: Date
}

/// Test transports model a full strap: the service is there unless a test says otherwise.
/// `HelioConnection` provides the real answer from its discovery.
extension HelioTransport {
    var heartRateServiceDiscovered: Bool { true }
    var heartRateCharacteristicCount: Int { has(.heartRateMeasurement) ? 1 : 0 }
}

/// What one history sync delivered.
struct HelioSyncResult: Equatable {
    /// The strap's staged nights stored this sync (manually edited nights excluded), for Apple Health.
    var nights: [HelioSleepSelection.Night] = []
    var roundsStored = 0
    var roundsFailed = 0
    /// Types the strap had nothing new for.
    var typesEmpty = 0
    var todaySteps: Int?
    var latestStress: HelioReading?
    var latestPAI: HelioReading?
    /// The sync ended early (link lost, or no progress for too long).
    var interrupted = false
    /// A background run owned this sync (#215 phase 4): the run flushes Apple Health and logs it, so
    /// the connection doesn't do it a second time.
    var endedInBackgroundRun = false
    /// The strap's identity when the sync ended, so its Health flush names the strap even if the
    /// person switched devices meanwhile (review-224 S3: attribution follows the row).
    var identity: WearableIdentity?
    /// The sync was handed over by a Sleep Focus run (review-225b S-B): the time T that Focus ended.
    /// Its nights skip the 20-minute quiet margin in the post-sync hook's flush, as they would have in
    /// the run's own, if that flush starts within 30 minutes of T (decision 31).
    var nightsFinalized: Date?
    /// Decision 72: counts for the diagnostics line when this sync fetched a sleep-session round; nil
    /// otherwise.
    var sleepRound: StrapSleepRoundSummary?
    /// Each failed round's type code and a short failure word (`"01 ctrgap"`), in order, for the sync
    /// line. Counts and codes only, never a value, so the diagnostics privacy header stays true.
    var roundsFailedDetails: [String] = []
    /// Endpoint-`0x004B` fetch-control messages that arrived while this sync's fetch or walk ran.
    /// The app drives Path A (§6.1) and never writes to `0x004B`, and no unsolicited fetch message
    /// exists (§16.2 row 16), so these are another app's concurrent sync of the same strap over the
    /// shared iOS link — the Zepp app still installed and signed in, usually.
    var foreignFetchMessages = 0
}

extension HelioSyncResult {
    /// The sync line's counts (machine text), shared by the foreground and the background run's log
    /// lines so the two can't drift: rounds stored and failed (each failure with its type code and
    /// failure word), nights, and any foreign fetch traffic seen during the sync.
    var roundsDetail: String {
        var out = "\(roundsStored) round(s) stored, \(roundsFailed) failed"   // i18n: machine (the activity log line)
        if !roundsFailedDetails.isEmpty {
            let shown = roundsFailedDetails.prefix(9)
            let more = roundsFailedDetails.count - shown.count
            out += " (" + shown.joined(separator: ", ") + (more > 0 ? ", +\(more) more" : "") + ")"   // i18n: machine
        }
        out += ", \(nights.count) night(s)"   // i18n: machine
        if foreignFetchMessages > 0 {
            out += "; unasked fetch message(s)=\(foreignFetchMessages) (another app syncing this strap)"   // i18n: machine
        }
        return out
    }
}

/// What a session reports to its connection beyond a finished sync (#233): breadcrumbs and wakes.
enum HelioSessionEvent: Equatable {
    /// A history sync started on this session.
    case syncStarted
    /// A message the strap sent on its own, outside any request this session started: its endpoint,
    /// opcode bytes and length only (never the payload, which can hold health data; §16.5).
    case strapMessage(endpoint: UInt16, opcode: [UInt8], length: Int)
    /// A notification on a standard characteristic that nothing on this connection asked for.
    case strapNotification(ZeppCharacteristic)
    /// The strap's sleep events on `0x001D` (§16.2 rows 1–2): `06 01` fell asleep, `06 00` woke up. 🔴
    /// whether the Helio sends them at all, so they are only ever a hint (§16.4). They carry no time.
    case fellAsleep
    case wokeUp
    /// The realtime step stream a workout turned on was turned off, or its connection ended (decision
    /// 84c): counts and control bytes only, for the breadcrumb.
    case stepStream(StrapStepStreamReport)
    /// An outcome of the strap's workout mode (decision 89c, 89f): control bytes and outcome words only,
    /// never a value, for the breadcrumb.
    case workoutMode(String)
    /// A Measure stream ended with no valid reading (triage 2026-12-18): counts and control bytes
    /// only, for the breadcrumb — the one place a bundle can tell a refused start from a stream of
    /// no-reading placeholders.
    case liveMeasureNoReading(StrapLiveMeasureReport)
    /// A workout's stream saw no valid reading in its first 30 s, its notify enable failed, or it
    /// ended with none (triage 2026-12-18): the same counts-only report, at most once per workout stream.
    case workoutHeartRateNoReading(StrapLiveMeasureReport)
    /// Authenticated setup finished and the standard heart-rate stream can't run on this connection
    /// (triage 2026-12-18): `0x2A37` was never discovered, or the live-HR control endpoint `0x001D`
    /// isn't in the services list. Flags only, so the bundle says which. Once per connection.
    case heartRateStreamUnavailable(characteristicDiscovered: Bool, serviceDiscovered: Bool, endpointListed: Bool)
    /// Decision 121h: a stream whose Heart Rate Broadcast fallback ran got valid frames: the same
    /// counts-only report with the fallback's outcome word, once per stream.
    case heartRateBroadcastFallback(StrapLiveMeasureReport, workout: Bool)
    /// Decision 121h: a restore of Heart Rate Broadcast became owed, or was done (outcome words only).
    case heartRateBroadcastRestore(String)
    /// The strap accepted the key (`10 05 01`).
    case authenticated
    /// The strap answered `10 05 25` on a session that passes a wrong key on (`passesWrongKeyOn`,
    /// #372): this strap isn't the key's strap, and the key was NOT marked rejected.
    /// `otherTraffic`: what this connection counted before the refusal (`otherTrafficBeforeAuth`),
    /// for the search's run-out line (122i, 122m).
    case keyRefusedByStrap(otherTraffic: Int)
    /// Decision 122i: the strap refused the key on this connection (counts, times and codes only).
    case keyRefusal(HelioKeyRefusalReport)
    /// Decision 122i: the strap accepted the key after refusals.
    case keyAcceptedAfterRefusals(HelioKeyAcceptanceReport)
}

/// What a Measure stream that ended with no valid reading saw (triage 2026-12-18): counts and
/// control bytes only, never a heart-rate value, so the diagnostics line can say whether frames
/// arrived at all, how many were the `00`/`ff` no-reading placeholders (§9 row 5), and what the
/// strap answered to the `04 01` start (§7.1's `05 <status>`, SPEC-GAP: statuses beyond `00`).
struct StrapLiveMeasureReport: Equatable {
    /// Frames inside `LiveHR.validBPM` (always 0 when this report is emitted; kept explicit so the
    /// line is self-describing).
    var validFrames = 0
    /// Frames parsed but outside 30…220 bpm — the strap's "no reading" placeholders.
    var droppedFrames = 0
    /// The status byte of the last `05` reply on `0x001D` during this measurement; nil when none came.
    var controlStatus: UInt8?
    /// Seconds from the start to the no-reading stop.
    var elapsed: TimeInterval = 0
    /// The `0x2A37` notify enable's fate on this connection (triage 2026-12-18): confirmed by iOS,
    /// failed (with the `CBError`/`CBATTError` code when one was given), or never confirmed. Before
    /// this, a failed enable was dropped on the floor and the bundle couldn't tell dead air (notify
    /// off, e.g. a declined pairing prompt) from a strap that sent nothing.
    var notify = NotifyOutcome.unconfirmed
    /// `0x2A37` was discovered on this connection. false: the start was refused and nothing was sent.
    var characteristicDiscovered = true
    /// The standard Heart Rate service (`0x180D`) was discovered (read when the characteristic wasn't).
    var serviceDiscovered = true
    /// The live-HR control endpoint (`0x001D`, §7.1) is in the services list.
    var endpointListed = true
    /// Decision 121h: `0x2A37` frames `ZeppHeartRateMeasurement.parse` couldn't read (they used to
    /// vanish at its guard), and how many `0x2A37` characteristics discovery found.
    var unparseableFrames = 0
    var heartRateCharacteristics = 1
    /// Decision 121h: the Heart Rate Broadcast fallback's outcome word; nil when it never ran.
    var fallback: String?

    enum NotifyOutcome: Equatable {
        /// iOS never confirmed the enable (within the stream's lifetime).
        case unconfirmed
        /// iOS confirmed notifications are on.
        case confirmed
        /// The enable failed; `code` is the `CBError`/`CBATTError` code number, when iOS gave one
        /// (15 = insufficient encryption, e.g. a declined pairing prompt).
        case failed(code: Int?)
    }
}

/// Why a Measure ended with the no-reading notice (triage 2026-12-18), so the notice can say
/// something actionable and TRUE for each cause, never claiming one the data doesn't prove.
enum StrapMeasureNoReadingCause: Equatable {
    /// Frames never arrived (or only placeholders) with nothing else wrong that we can see.
    case silence
    /// iOS reported the `0x2A37` notify enable failed (e.g. a declined pairing prompt).
    case notifyFailed
    /// The stream can't run on this connection: `0x2A37` not discovered, or `0x001D` not listed.
    case streamUnavailable
}

/// What one connection's realtime step stream did (decision 84c): counts only, so a diagnostics bundle
/// shows whether the strap sends steps at all (🔴 on the Helio, decision 84a). Never a step count.
struct StrapStepStreamReport: Equatable {
    /// `07` frames received while the stream was ours.
    var frames = 0
    /// Seconds from the first `05 01` to the first frame; nil when none arrived.
    var firstFrameDelay: TimeInterval?
    /// The status and enabled bytes of the last `06` ack, as received; nil when none arrived.
    var ackStatus: UInt8?
    var ackEnabled: UInt8?
    /// Frames that were too short to read.
    var unreadable = 0
}

/// Decision 84b: the strap's realtime step stream PERSISTS across connections (§16.2 row 5), so every
/// `05 01` this app sends is owed a `05 00`. Persisted, because the process can die with it on:
///   • `turnedOn`: set BEFORE a `05 01` goes out, cleared only once a `05 00` was sent on a live link;
///   • `offOwed`: a journal said a workout ended or was killed with the stream on (the recorder's
///     launch recovery, like the owed `04 00` of `StrapWorkoutOrphanStop`).
/// Either one makes the next authenticated connection send `05 00` (`HelioSession.sendOwedStepsOff`).
struct StrapStepStreamFlag {
    nonisolated static let turnedOnKey = "strapWorkout.stepStreamOn.v1"
    nonisolated static let offOwedKey = "strapWorkout.stepStreamOffOwed.v1"
    let defaults: UserDefaults
    init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }

    var turnedOn: Bool {
        get { defaults.bool(forKey: Self.turnedOnKey) }
        nonmutating set { if newValue { defaults.set(true, forKey: Self.turnedOnKey) } else { defaults.removeObject(forKey: Self.turnedOnKey) } }
    }

    var offOwed: Bool {
        get { defaults.bool(forKey: Self.offOwedKey) }
        nonmutating set { if newValue { defaults.set(true, forKey: Self.offOwedKey) } else { defaults.removeObject(forKey: Self.offOwedKey) } }
    }

    var owesOff: Bool { turnedOn || offOwed }

    func clear() {
        turnedOn = false
        offOwed = false
    }
}

/// Decision 89f: "OpenCircuit started a strap workout" (`ZeppWorkoutModeMarker`), persisted beside the
/// workout journal: it must outlive the process AND the journal, which End drops before the strap has
/// confirmed its end. The session sets it before `02` goes out and clears it once the strap no longer
/// holds that workout; the recorder records its active seconds and its end. Every write is one field
/// on the marker of ONE start time, so neither writer can overwrite the other's newer fields, or a
/// newer workout's marker.
struct StrapWorkoutModeMarkerStore {
    nonisolated static let key = "strapWorkout.workoutModeMarker.v1"
    let defaults: UserDefaults
    init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }

    var marker: ZeppWorkoutModeMarker? {
        guard let data = defaults.data(forKey: Self.key) else { return nil }
        return try? JSONDecoder().decode(ZeppWorkoutModeMarker.self, from: data)
    }

    func set(_ marker: ZeppWorkoutModeMarker) {
        if let data = try? JSONEncoder().encode(marker) { defaults.set(data, forKey: Self.key) }
    }

    /// Changes the marker of `startTime`, if that is the one persisted.
    func update(startTime: UInt32, _ body: (inout ZeppWorkoutModeMarker) -> Void) {
        guard var current = marker, current.startTime == startTime else { return }
        body(&current)
        set(current)
    }

    /// Clears the marker of `startTime`, if that is the one persisted.
    func clear(startTime: UInt32) {
        guard marker?.startTime == startTime else { return }
        defaults.removeObject(forKey: Self.key)
    }

    func clearAll() { defaults.removeObject(forKey: Self.key) }
}

/// Where fetched rounds go. `HelioStoreSink` is the `LocalStore` implementation.
@MainActor
protocol HelioHistorySink: AnyObject {
    /// Each type's persisted watermark on `timeline`, at the sync's own `now`. `now` is the session
    /// clock, not `Date()`: the one-time backfills the store runs here bound their rewind by it
    /// (review-248 SF-1), so every time in a sync comes from one source.
    func fetchCursors(timeline: SyncDeviceID, now: Date) -> [ZeppFetchType: Date]
    /// No fetch starts before this (decision 28: the strap's current ownership start).
    func notBefore(timeline: SyncDeviceID, now: Date) -> Date?
    func beginSync(timeline: SyncDeviceID, now: Date)
    /// Store one round and advance its type's watermark. true only when both are durably saved.
    func persist(_ round: ZeppFetchRound, timeline: SyncDeviceID, now: Date) -> Bool
    /// Every round of this sync is in: finish the per-night work and report.
    func finishSync(timeline: SyncDeviceID, now: Date) -> HelioSyncResult

    // The strap's own workout records (#226, decision 91a), walked after every other type.
    /// The first pass's *since*, or nil for no walk this sync.
    func workoutWalkSince(timeline: SyncDeviceID, now: Date) -> Date?
    /// Judge (and keep, or not) one delivered record. true when that is durably done.
    func persistWorkout(_ record: ZeppWorkoutRecord, timeline: SyncDeviceID, now: Date) -> Bool
    /// A round of the walk failed: its record delivered nothing.
    func workoutRoundFailed(recordStart: Date?, timeline: SyncDeviceID, now: Date)
    /// The walk is over (finished, stopped or interrupted).
    func finishWorkoutWalk(timeline: SyncDeviceID, now: Date)
    /// Decision 125d: a walk is due after this sync (the strap owns the present), so a sync whose
    /// history finished owes it until a walk finishes. No side effects.
    func workoutWalkDue(timeline: SyncDeviceID, now: Date) -> Bool
    /// Decision 125b: the walk was stopped and its end may never be seen (the task is ending): save
    /// the cursor as it stands now (it never passes a record not judged for good).
    func checkpointWorkoutWalk(timeline: SyncDeviceID, now: Date)
}

/// A sink that doesn't take workout records never starts the walk.
extension HelioHistorySink {
    func workoutWalkSince(timeline: SyncDeviceID, now: Date) -> Date? { nil }
    func persistWorkout(_ record: ZeppWorkoutRecord, timeline: SyncDeviceID, now: Date) -> Bool { false }
    func workoutRoundFailed(recordStart: Date?, timeline: SyncDeviceID, now: Date) {}
    func finishWorkoutWalk(timeline: SyncDeviceID, now: Date) {}
    func workoutWalkDue(timeline: SyncDeviceID, now: Date) -> Bool { false }
    func checkpointWorkoutWalk(timeline: SyncDeviceID, now: Date) {}
}

/// The find-device machine outlives a connection: it carries a stop owed since the link dropped
/// mid-find to the next connection (§11.4, §15.4). `HelioConnection` owns one and lends it to each
/// session.
@MainActor
final class HelioFindState {
    var machine: ZeppFindDevice

    /// Decision 18: the app stops a find after 60 s. Decision 19: a buzz is 2 s.
    static let configuration = ZeppFindDevice.Configuration(maxDuration: 60, buzzLength: 2)
    /// "A find may still be running on the strap" (#215 phase 4). The machine's owed stop lives in
    /// memory, so a process the system ends (in the background, or killed while suspended) would
    /// forget it; this flag hands it to the next process, whose first connection sends the `06`.
    nonisolated static let stopOwedKey = "helio.findStopOwed.v1"

    /// nil `defaults`: nothing persisted (the tests' default).
    private let defaults: UserDefaults?

    init(configuration: ZeppFindDevice.Configuration? = nil, defaults: UserDefaults? = nil) {
        self.defaults = defaults
        machine = ZeppFindDevice(configuration: configuration ?? Self.configuration,
                                 stopOwed: defaults?.bool(forKey: Self.stopOwedKey) ?? false)
    }

    /// Record whether a stop may be owed: set while a find runs or after a link loss mid-find,
    /// cleared once the `06` went out.
    func persist() {
        defaults?.set(machine.isBuzzing || machine.isStopOwed, forKey: Self.stopOwedKey)
    }
}

@Observable
@MainActor
final class HelioSession: WearableSession {

    enum Phase: Equatable {
        /// Characteristics discovered; the basics are being read.
        case starting
        /// No key saved: standard heart rate only, if the strap sends it (decision 7).
        case keyless
        case authenticating
        /// The key is marked rejected (the strap answered `10 05 25`, decision 122: a proven key only
        /// on the 4th time in a row). A proven key is still tried now and then (122c).
        case keyRejected
        /// Decision 122b: the strap refused a key that worked before, fewer than 4 times in a row. Not
        /// marked rejected; this connection ends its auth like a busy strap, and a later one retries.
        case keyRefused
        /// Auth failed another way, or the strap didn't answer: another phone or app probably holds
        /// it (§9 "Competing central"). Not retried on this connection.
        case strapBusy
        /// The strap lacks the characteristics this app needs.
        case unsupported
        case settingUp
        case ready
        case syncing
    }

    /// Which auth path set `.strapBusy` (decision 78d, #316): a reason word for the `helio-link`
    /// breadcrumb. What counts as busy is unchanged. §9's "Competing central": the strap answered auth
    /// with a status other than `25` (it refused us); a reply we couldn't use, or a local failure, is
    /// "auth failed other".
    enum BusyReason: String, Equatable {
        case authTimeout = "auth timeout"
        case notifyEnableFailed = "notify enable failed"
        case authFailedOther = "auth failed other"
        case competingCentral = "competing central"

        init(_ failure: ZeppAuthFailure) {
            switch failure {
            case .publicKeyRejected, .sessionRejected: self = .competingCentral
            case .wrongAuthKey, .malformedReply, .invalidDevicePublicKey, .localCryptoFailure: self = .authFailedOther
            }
        }
    }

    /// Why this session's auth ended `.strapBusy`, nil otherwise.
    @ObservationIgnored private(set) var busyReason: BusyReason?

    /// Decision 8: v1 always acks keep-on-strap (`03 09`). There is no delete path in the app.
    static let ackPolicy: ZeppAckPolicy = .keepOnDevice
    /// How long after this session last sent to an endpoint a message there still counts as a reply
    /// rather than something the strap sent on its own (twice a setup step's timeout).
    static let replyWindow: TimeInterval = 10
    /// The workout endpoint (§16.2 rows 8–9, §18.9). Only the strap's workout mode is sent there
    /// (decision 89, `ZeppWorkoutModeMachine`); anything else that arrives is logged.
    static let workoutEndpoint: UInt16 = ZeppEndpoint.workout
    /// How long auth may take before the strap is reported busy.
    static let authTimeout: TimeInterval = 10
    /// How long a setup step waits for its reply (the same 5 s HelioVerify and ZeppKit use).
    static let stepTimeout: TimeInterval = 5
    /// A sync with no fetch traffic for this long is aborted (with `03 09`).
    static let syncStallTimeout: TimeInterval = 90
    /// Decision 125i, 125n: how long a stopped background walk may go without hearing from the strap. The
    /// strap still owes the start reply to its `01 05`/`01 06`, or the `10 03` to its `03 09`; after a
    /// `03 09` sent mid-transfer it first finishes the round (the rest of its data and its transfer done,
    /// §6.3), and the reply follows the end of that transfer. So every frame of the open round restarts
    /// this wait; silence (a suspension included) for this long abandons the walk and resets the link
    /// (`abandonBackgroundWalk`): a reply that comes later can't be told from the answer to the next
    /// round's first write (§6.2: neither `10 01 01 …` nor `10 03 01` names its type). Not measured.
    static let walkStopReplyWait: TimeInterval = 1.5
    /// Decision 125n: however long the open round keeps streaming, a stopped walk is abandoned this long
    /// after its first stop, so a sync asked for behind it never waits longer.
    static let walkStopCap: TimeInterval = 6
    /// A Measure stream with no valid frame for this long since its start is stopped and reported
    /// (triage 2026-12-18): the strap streams 1/s when it measures (§7.1 🟢), so 30 s with nothing
    /// valid means this measurement is not going to lock. Never applied to a workout's stream.
    static let measureNoReadingTimeout: TimeInterval = 30
    /// Decision 11's name for the strap in Apple Health and on screen.
    static let displayName = "Helio Strap"

    // MARK: Identity

    /// The strap's CoreBluetooth peripheral UUID: per install, never its MAC.
    let identityID: String
    let model: ZeppDeviceModel
    /// Where everything this strap measures is stored: `zeppos:<identityID>` (decision 10).
    let timeline: SyncDeviceID
    private(set) var hardwareVersion: String?
    private(set) var firmwareVersion: String?

    // MARK: Observable state

    private(set) var phase: Phase = .starting
    private(set) var isLinkConnected = true
    private(set) var lastFrameAt: Date?
    private(set) var batteryPercent: Int?
    /// When the battery endpoint last answered, even with an unchanged level: the battery widget re-stamps
    /// its reading time on it (#465, decision 117g), as it does on the ring's `batteryFetchedAt`.
    private(set) var batteryReadAt: Date?
    private(set) var charging = false
    private(set) var liveHR: Int?
    private(set) var liveHRAt: Date?
    /// Beat-to-beat (RR) intervals received in `0x2A37` frames on this connection (§7.1 flag bit 4).
    /// Whether the Helio sends them at all is 🔴 (ZEPP_PROTOCOL.md §7.1, §10 item 11); the strap's
    /// workout summary reports this count so a phone can answer it. Not observed: it changes every
    /// second during a stream and nothing renders it live.
    @ObservationIgnored private(set) var rrIntervalsReceived = 0
    /// The authenticated heart-rate stream (§7.1) is running.
    private(set) var liveHeartRateRunning = false
    /// Who started the running stream: the Measure control (90 s), or a workout (until it ends, #227).
    private(set) var liveHeartRateOwner: LiveHeartRateOwner?
    /// The last Measure stream ended with no valid reading (triage 2026-12-18): the UI shows an
    /// actionable notice instead of the card silently reverting. Cleared by the next stream and by
    /// leaving the foreground; never set by a manual stop or a workout's stream.
    private(set) var measureEndedWithoutReading = false
    /// Why (`measureEndedWithoutReading`'s companion): silence, a failed notify enable, or a stream
    /// this connection can't run at all. Set and cleared with it.
    private(set) var measureNoReadingCause: StrapMeasureNoReadingCause?
    /// The running (or last) workout stream has produced no valid reading (triage 2026-12-18): set
    /// when the workout's counts-only report is emitted, cleared by the first valid frame and by the
    /// next workout stream, so the workout screen can say the strap's heart rate isn't arriving.
    private(set) var workoutHeartRateNoReading = false
    /// Authenticated and set up, but the standard heart-rate stream can't run on this connection
    /// (`0x2A37` never discovered, or `0x001D` not in the services list): live HR is impossible
    /// until a reconnect, and the Measure card says so instead of silently hiding its control.
    var heartRateStreamUnavailable: Bool {
        (phase == .ready || phase == .syncing) && isAuthenticated && services != nil && !canStreamHeartRate
    }
    /// Standard heart-rate notifications arrived without auth (Tier 0) on this connection.
    private(set) var tierZeroHeartRateSeen = false
    /// Decision 121g: the re-read confirmed Heart Rate Broadcast on for the running stream, turned on
    /// by this app's fallback (`HelioSession+HeartRateBroadcast.swift`). Set and cleared there only.
    var heartRateBroadcastFallbackOn = false
    /// Decision 121: the fallback's and the restore's state for this connection.
    @ObservationIgnored var broadcast = HelioBroadcastState()
    private(set) var steps: Int?
    private(set) var syncStatus: String? { didSet { syncStatusIsRoutine = false } }
    /// The status is a plain "Synced"/"Up to date" (#397: the card decides on this, not on the words,
    /// which a translation changes). Any other status assignment clears it.
    private(set) var syncStatusIsRoutine = false
    private(set) var lastSyncAt: Date?
    private(set) var lastSyncResult: HelioSyncResult?
    private(set) var services: ZeppServicesList?
    private(set) var controlCapabilities: ZeppControlCapabilities = .disconnected
    /// HEALTH switches that are off, so the matching history comes back empty (§5.5).
    private(set) var recordingWarnings: [String] = []
    /// The strap confirmed the clock set on this connection (`06 01`, decision 9).
    private(set) var clockSet = false
    private(set) var alarmEditor: ZeppAlarmEditor?
    /// The last alarm outcome, in plain language, for the alarm screen.
    private(set) var alarmNotice: String?
    private(set) var configCapabilities: ZeppConfigCapabilities?
    private(set) var hapticAlerts: ZeppHapticAlertSettings?
    /// The strap's own settings (measurement, alerts, workout detection), changed one at a time
    /// through §17.8 (#228, #229, #230). Built with the services list; nothing is read or written
    /// until a settings screen asks.
    private(set) var settingsEditor: ZeppSettingsEditor?
    /// The last settings outcome, in plain language, for the settings screens.
    private(set) var settingsNotice: HelioSettingsNotice?
    /// Mirrors of the shared find machine, so the find screen re-renders.
    private(set) var findPhase: ZeppFindDevice.State = .idle
    private(set) var findVersion: UInt8?
    /// Every acknowledgement byte sent for a fetch round on this connection, in order (always `09`).
    private(set) var fetchAcksSent: [UInt8] = []
    /// Syncs that ended on this connection, finished or interrupted (`lastSyncResult` is the latest).
    /// The background run waits on it (#215 phase 4).
    private(set) var syncsFinished = 0
    /// The sync whose body-alert pass was claimed (`StrapSyncAlertPass`, review-236 S1). On the session,
    /// so a new session (a reconnect) starts unclaimed (review-225f SF-1).
    @ObservationIgnored var alertPassClaimedSync: Int?
    /// #372: every Helio Strap advertises the same name, so a foreground connect can reach someone
    /// else's strap. Set by `HelioConnection` for a connect made with the app in front: a `10 05 25`
    /// then means "not this key's strap", so the key is not marked rejected, nothing else is started,
    /// and `.keyRefusedByStrap` lets the connection look for another strap. Off (decision 7 unchanged)
    /// for every background path, which can't search.
    @ObservationIgnored var passesWrongKeyOn = false
    /// Why this connection was made, for decision 122's retry spacing. Set by `HelioConnection` before
    /// `start()`; a test or background connection is `.automatic`.
    @ObservationIgnored var keyAttempt: HelioKeyAttempt = .automatic
    /// Chunks that weren't this session's own before auth ended (122i's "another app's replies").
    @ObservationIgnored private(set) var otherTrafficBeforeAuth = 0
    /// Set by a background run while it owns this connection's syncs (`HelioSyncResult.endedInBackgroundRun`).
    @ObservationIgnored var backgroundRunOwnsSyncs = false {
        // Decision 91h (B2): a run that adopts this session mid-walk stops the walk at once. Decision
        // 125a: that includes the walk a finished run started after its flush (`startBackgroundWorkoutWalk`).
        didSet { if backgroundRunOwnsSyncs, !oldValue { stopWorkoutWalkForBackgroundRun() } }
    }
    /// Set by a Sleep Focus run that hands its sync to the app (review-225b S-B): the time T that Focus
    /// ended. Carried into the next `HelioSyncResult.nightsFinalized`, then cleared, so later syncs
    /// don't inherit it.
    @ObservationIgnored var finalizeNightsOnHandOff: Date?

    // MARK: Collaborators

    @ObservationIgnored private weak var transport: (any HelioTransport)?
    @ObservationIgnored private let key: ZeppAuthKey?
    @ObservationIgnored private let keyStore: (any HelioKeyStoring)?
    @ObservationIgnored private let sink: (any HelioHistorySink)?
    @ObservationIgnored private let findState: HelioFindState
    @ObservationIgnored private let onSyncFinished: @MainActor (HelioSyncResult, SyncDeviceID) async -> Void
    @ObservationIgnored let onEvent: @MainActor (HelioSessionEvent) -> Void
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private let random: ZeppRandom
    @ObservationIgnored private let autoTick: Bool
    @ObservationIgnored private let autoSyncOnConnect: Bool
    /// True while the app records a workout on this strap (#227): history syncs wait until it ends.
    @ObservationIgnored private let workoutHoldsLink: @MainActor () -> Bool
    /// OpenCircuit's strap workout running in this process, if any (decision 89f's reconciliation).
    @ObservationIgnored private let workoutModeOwner: @MainActor () -> ZeppWorkoutModeMachine.Owner?
    /// Every valid heart-rate reading, as it arrives (the workout recorder, #227).
    @ObservationIgnored var heartRateObserver: (@MainActor (Int, Date) -> Void)?
    /// The `04 00` owed after an interrupted workout (#227, review-238 SF2).
    @ObservationIgnored var orphanStop = StrapWorkoutOrphanStop()
    /// The `05 00` owed for a step stream this app turned on (decision 84b).
    @ObservationIgnored var stepStreamFlag = StrapStepStreamFlag()
    /// "OpenCircuit started a strap workout" (decision 89f).
    @ObservationIgnored var workoutModeMarker = StrapWorkoutModeMarkerStore()
    /// Every workout-mode event of this connection, after the session's own handling: the workout
    /// recorder (swings, the strap's kcal, whether the mode runs).
    @ObservationIgnored var workoutModeObserver: (@MainActor (ZeppWorkoutModeMachine.Event) -> Void)?
    /// Every realtime step frame of the workout's stream, as it arrives: the strap's running counter
    /// (the indoor-run recorder, decision 84c). Frames nothing on this connection asked for never reach it.
    @ObservationIgnored var stepCounterObserver: (@MainActor (Int, Date) -> Void)?
    /// Every alarm editor event, after the session's own handling: Shortcuts' wake alarm (#260, decision
    /// 52b) records its slot only from the re-read that confirms its write (`StrapWakeAlarmApplier`).
    @ObservationIgnored var alarmEventObserver: (@MainActor (ZeppAlarmEditor.Event) -> Void)?
    /// Called right after setup's alarm list read, once per connection (the clock was set before it):
    /// where a Shortcuts wake alarm saved while the strap was away is applied (decision 52b).
    @ObservationIgnored var onSetupAlarmsRead: (@MainActor () -> Void)?

    // MARK: Protocol state

    @ObservationIgnored private var link: ZeppLink?
    @ObservationIgnored private var fetch: ZeppHistoryFetch?
    /// The walk over the strap's workout records (decision 91a), once `fetch` has finished every type.
    @ObservationIgnored private var workoutWalk: ZeppWorkoutWalk?
    /// Every type of this sync's history fetch finished: an interrupted walk after it doesn't make the
    /// sync an interrupted one (the walk can never cost a night or the day's samples, 91a).
    @ObservationIgnored private var historyFetchFinished = false
    /// Decision 125a: the walk is running on its own, after a background run's Health flush. It is not
    /// a sync: `phase` stays `.ready`, and its end moves no sync counter, result or time.
    @ObservationIgnored private(set) var backgroundWalkRunning = false
    /// That walk's first *since*, until its rounds start (the notify enables come first).
    @ObservationIgnored private var backgroundWalkSince: Date?
    /// How the last such walk ended; nil while one runs, or when one ended without finishing.
    @ObservationIgnored private(set) var lastBackgroundWalkEnd: ZeppWorkoutWalk.End?
    /// Decision 125c: a sync asked for while that walk ran (its `manual` flag). The walk is stopped,
    /// `phase` reads `.syncing` from the ask, and the fetch starts once the walk has ended.
    @ObservationIgnored private var syncQueuedBehindWalk: Bool?
    /// Decision 125d: this strap's walk is owed (persisted per strap timeline).
    @ObservationIgnored var walkOwed = StrapWorkoutWalkOwed()
    /// Decision 125i: when the running background walk was stopped with a reply still owed; nil while it
    /// walks on (or none runs). `walkStopReplyWait` after it, the walk is abandoned.
    @ObservationIgnored private(set) var backgroundWalkStoppedAt: Date?
    /// Decision 125n: the last frame the stopped walk's open round delivered (its wait restarts there).
    @ObservationIgnored private var backgroundWalkHeardAt: Date?
    /// Decision 125i: a background walk was abandoned with a reply still owed, so a frame on the activity
    /// characteristics can no longer be trusted to answer this link's next round. No history round is
    /// asked for on this link again: it is dropped (`onLinkResetNeeded`) and the reconnect syncs.
    @ObservationIgnored private(set) var needsLinkReset = false
    /// Decision 125i: drop this link and arm the standing connect (`HelioConnection`, one turn later: this
    /// runs from inside the session's own handling). Called once, when `needsLinkReset` is set and nothing
    /// else uses the link (`linkFreeForReset`); a workout's stream, live heart rate or a find keeps it
    /// until it ends (`tick` asks again).
    @ObservationIgnored var onLinkResetNeeded: (@MainActor () -> Void)?
    @ObservationIgnored private var linkResetRequested = false
    /// Nothing but the history channel uses this link: no workout holds it, no live heart rate, no find.
    var linkFreeForReset: Bool { !workoutHoldsLink() && !liveHeartRateRunning && !isFinding }
    @ObservationIgnored private var pendingNotify = Set<ZeppCharacteristic>()
    @ObservationIgnored private var notifyPurpose: NotifyPurpose?
    @ObservationIgnored private var authDeadline: Date?
    @ObservationIgnored private var setupQueue: [SetupStep] = []
    @ObservationIgnored private var currentStep: SetupStep?
    @ObservationIgnored private var stepDeadline: Date?
    @ObservationIgnored private var lastFetchProgressAt: Date?
    @ObservationIgnored private var syncCounts = (stored: 0, failed: 0, empty: 0)
    /// Each failed round's `"<type code> <failure word>"` this sync, in order (`HelioSyncResult`).
    @ObservationIgnored private var syncFailedDetails: [String] = []
    /// Endpoint-`0x004B` messages that arrived while this sync's fetch or walk ran (`HelioSyncResult`).
    @ObservationIgnored private var syncForeignFetchMessages = 0
    @ObservationIgnored private var liveHRKeepAliveAt: Date?
    @ObservationIgnored private var liveHREndsAt: Date?
    /// When the workout stream was last (re)started, for its restart watchdog.
    @ObservationIgnored private var liveHRStartedAt: Date?
    @ObservationIgnored private var disHardwareRevision: String?
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    /// When this session last sent to each endpoint, to tell a reply from a message the strap sent on
    /// its own (#233).
    @ObservationIgnored private var lastSentAt: [UInt16: Date] = [:]
    @ObservationIgnored private var liveHRStoppedAt: Date?
    /// Keyless standard heart rate is subscribed (Tier 0, decision 7): only with the app in front.
    @ObservationIgnored private var tierZeroSubscribed = false
    /// The app is in the background: nothing is subscribed for display (§16.5), so Tier 0 waits.
    @ObservationIgnored var appInBackground = false
    /// Decision 81b: this foreground's activation sync has been decided (started, or left alone by its
    /// throttle), or the connection's own on-connect sync has been asked for. Live heart rate on open
    /// waits for it, so it can never take the link ahead of the sync (a running stream would stop the
    /// activation sync from starting: `HelioActivationSync`). Observed, so the auto-start re-asks.
    private(set) var activationSyncSettled = false
    /// How many Measure streams this session has started: lets "live heart rate on open" tell its own stream
    /// from one the person started right after stopping it (decision 81g, N2).
    @ObservationIgnored private(set) var liveMeasureStarts = 0
    /// When the running Measure stream started, for the no-reading cutoff (nil for a workout's).
    @ObservationIgnored private var liveMeasureStartedAt: Date?
    /// What the running stream has seen so far: frame counts and the `05` status, for the
    /// no-reading breadcrumbs (counts and control bytes only). Reset at each stream start; counted
    /// for a Measure's owner AND a workout's (triage 2026-12-18), never for Tier 0.
    @ObservationIgnored private(set) var liveMeasureReport = StrapLiveMeasureReport()
    /// The `0x2A37` notify enable's fate on this connection, recorded from CoreBluetooth's
    /// `didUpdateNotificationState` (triage 2026-12-18). Before this, an enable that failed — iOS
    /// "Encryption is insufficient", a declined pairing prompt — was silently dropped, because only
    /// `pendingNotify` characteristics were handled, and live HR never goes through `pendingNotify`.
    @ObservationIgnored private var hrNotify: HRNotifyState = .idle
    /// When the current workout stream was FIRST started (`liveHRStartedAt` moves on every restart
    /// watchdog resend, so it can't time the 30 s no-reading check).
    @ObservationIgnored private var workoutStreamBeganAt: Date?
    /// The workout stream's no-reading report was emitted (at most one per workout stream).
    @ObservationIgnored private var workoutHRReportSent = false
    /// The per-connection "stream can't run" line was emitted (once per connection).
    @ObservationIgnored private var hrUnavailableReported = false

    private enum HRNotifyState: Equatable { case idle, requested, confirmed, failed(Int?) }
    /// §16.5's fail-safes, each sent at most once per connection.
    @ObservationIgnored private var heartRateFailSafeSent = false
    @ObservationIgnored private var realtimeStepsOffSent = false
    /// This connection sent `05 01` for a workout and no `05 00` since (decision 84b).
    @ObservationIgnored private(set) var workoutStepsOn = false
    @ObservationIgnored private var stepStreamReport = StrapStepStreamReport()
    @ObservationIgnored private var stepStreamFirstOnAt: Date?
    @ObservationIgnored private var chunkedWriteSubscribed = false
    /// The strap's workout mode on this connection (decision 89, §18.9).
    @ObservationIgnored private(set) var workoutMode = ZeppWorkoutModeMachine()

    private enum NotifyPurpose { case auth, fetch, walk }

    enum LiveHeartRateOwner: Equatable { case measure, workout }

    /// A workout started the heart-rate stream and no reading has arrived for this long: send the
    /// start again (#227).
    // SPEC-GAP: §7.1 says only that `04 02` every second keeps the stream running. Whether the strap
    // ever stops on its own (a maximum duration, or after the keep-alive paused while the app was
    // suspended), and whether `04 02` alone restarts it, is not specified. A stalled stream is
    // restarted with `04 01`, at most once per this interval.
    static let workoutStreamRestartAfter: TimeInterval = 10

    private enum SetupStep: Equatable {
        case servicesList, deviceInfo, battery, setTime, healthConfig
        case findCapabilities, alarms, alertCapabilities, alertSettings
    }

    init(transport: any HelioTransport, identityID: String, model: ZeppDeviceModel = .helioStrap,
         key: ZeppAuthKey?, keyStore: (any HelioKeyStoring)?, sink: (any HelioHistorySink)?,
         findState: HelioFindState,
         onSyncFinished: @escaping @MainActor (HelioSyncResult, SyncDeviceID) async -> Void = { _, _ in },
         onEvent: @escaping @MainActor (HelioSessionEvent) -> Void = { _ in },
         clock: @escaping () -> Date = Date.init, random: ZeppRandom = .system,
         autoTick: Bool = true, autoSyncOnConnect: Bool = true,
         workoutHoldsLink: @escaping @MainActor () -> Bool = { false },
         workoutModeOwner: @escaping @MainActor () -> ZeppWorkoutModeMachine.Owner? = { nil }) {
        self.transport = transport
        self.identityID = identityID
        self.model = model
        self.key = key
        self.keyStore = keyStore
        self.sink = sink
        self.findState = findState
        self.onSyncFinished = onSyncFinished
        self.onEvent = onEvent
        self.clock = clock
        self.random = random
        self.autoTick = autoTick
        self.autoSyncOnConnect = autoSyncOnConnect
        self.workoutHoldsLink = workoutHoldsLink
        self.workoutModeOwner = workoutModeOwner
        timeline = SyncDeviceID.timeline(for: .zeppOS(model: Self.displayName), identityID: identityID)
        findPhase = findState.machine.state
    }

    // MARK: WearableSession

    var deviceKind: WearableDeviceKind { .zeppOS(model: Self.displayName) }

    /// Decision 11: name "Helio Strap", manufacturer "Amazfit" (`WearableDeviceKind.brand`), model
    /// from the advertised product, hardware and firmware from the strap's own reads when present.
    var identity: WearableIdentity {
        WearableIdentity(id: identityID, kind: deviceKind, name: Self.displayName,
                         hardwareVersion: hardwareVersion, firmwareVersion: firmwareVersion)
    }

    /// The seam's flags, intersected with what THIS connection proved (`ZeppControlCapabilities`,
    /// decision 22): unknown is unsupported.
    var capabilities: WearableCapabilities {
        var caps: WearableCapabilities = []
        if isAuthenticated { caps.formUnion([.historySync, .skinTemperature]) }
        if batteryPercent != nil { caps.insert(.battery) }
        if canStreamHeartRate || tierZeroHeartRateSeen { caps.insert(.liveHeartRate) }
        if controlCapabilities.isSupported(.findDevice) { caps.insert(.findMyDevice) }
        if controlCapabilities.isSupported(.buzz) { caps.insert(.vibration) }
        if controlCapabilities.isSupported(.alarms), alarmEditor?.malformedList == nil { caps.insert(.alarm) }
        return caps
    }

    var ready: Bool { isLinkConnected && (phase == .ready || phase == .syncing) }
    var syncing: Bool { phase == .syncing }
    var isAuthenticated: Bool { link?.isAuthenticated == true }
    /// A find or buzz is running (from the observable mirror, so views re-render).
    var isFinding: Bool {
        if case .buzzing = findPhase { return true }
        return false
    }

    /// Authenticated heart-rate streaming is possible on this connection (§7.1).
    var canStreamHeartRate: Bool {
        isAuthenticated && services?.contains(ZeppEndpoint.heartRate) == true
            && transport?.has(.heartRateMeasurement) == true
    }

    func syncHistory(manual: Bool) {
        // Decision 125i: a stopped walk whose reply didn't come in time (the app was suspended in
        // between, say) ends here, before anything is asked of the strap; the link is then reset.
        endStaleBackgroundWalk(now: clock())
        guard !needsLinkReset else {
            helioLog.notice("helio: sync not started on a link whose activity replies can't be trusted; it is being reset")
            requestLinkResetIfFree()
            return
        }
        // A workout holds the link (#227), like the ring's (T6): the sync runs when it ends.
        // SPEC-GAP: whether a history fetch (…0004/…0005) and the heart-rate stream (`0x001D`) can
        // run together on one connection is not specified, so they never do.
        guard !workoutHoldsLink() else {
            if manual { syncStatus = String(localized: "Syncs after the workout ends") }
            helioLog.notice("helio: sync deferred, a workout holds the link")
            return
        }
        guard phase == .ready, isAuthenticated else {
            if manual { syncStatus = phase == .syncing ? String(localized: "Already syncing") : String(localized: "Not ready to sync") }
            return
        }
        guard let transport, transport.has(.activityControl), transport.has(.activityData), sink != nil else {
            syncStatus = String(localized: "This strap doesn't offer history over Bluetooth")
            return
        }
        phase = .syncing
        syncStatus = String(localized: "Syncing…")
        if backgroundWalkRunning {
            // Decision 125c: the walk after a background run's flush yields to a sync (the app came to
            // the front, a run adopted the session, a workout's end). It stops the `ZeppWorkoutWalk.stop()`
            // way; the fetch starts when it has ended (`finishBackgroundWalk`).
            syncQueuedBehindWalk = manual
            // Decision 125i: the asked-for sync has its own fresh progress clock from now. A walk that
            // went quiet (an app suspended across it) is then judged by the stop's reply wait, never
            // by a stall measured from the walk's last frame, which would cost this link.
            lastFetchProgressAt = clock()
            helioLog.notice("helio: sync asked for during the workout walk; it starts once the walk has stopped")
            onEvent(.syncStarted)
            stopBackgroundWalk()
            return
        }
        beginSyncFetch(manual: manual)
        onEvent(.syncStarted)
    }

    /// The fetch's notify enables (the fetch itself starts on their confirmation).
    private func beginSyncFetch(manual: Bool) {
        guard let transport else { return }
        lastFetchProgressAt = clock()
        notifyPurpose = .fetch
        pendingNotify = [.activityControl, .activityData]
        transport.setNotify(.activityControl, enabled: true)
        transport.setNotify(.activityData, enabled: true)
        helioLog.notice("helio: sync started (\(manual ? "manual" : "on connect", privacy: .public))")
    }

    // MARK: Connection lifecycle (called by HelioConnection)

    /// The characteristics are known: read the basics, then authenticate or stay keyless.
    func start() {
        guard let transport else { return }
        for characteristic in [ZeppCharacteristic.hardwareRevision, .batteryLevel] where transport.has(characteristic) {
            transport.read(characteristic)
        }
        if autoTick { startTicking() }
        let hold = key == nil ? nil : HelioKeyRetryRule.hold(keyStore, attempt: keyAttempt, now: clock())
        guard let key, hold == nil else {
            phase = hold ?? .keyless
            helioLog.notice("helio: \(hold == nil ? "no key" : "key held back (\(self.keyAttempt.rawValue))", privacy: .public); standard heart rate only")
            startTierZero()
            return
        }
        guard transport.has(.chunkedRead), transport.has(.chunkedWrite) else {
            phase = .unsupported
            helioLog.error("helio: chunked characteristics …0016/…0017 not found")
            return
        }
        keyStore?.trust?.attemptStarted(keyAttempt, now: clock())   // 122b: before the 04 goes out
        link = ZeppLink(authKey: key, random: random, maxWriteLength: transport.maxWriteLength)
        phase = .authenticating
        notifyPurpose = .auth
        pendingNotify = [.chunkedRead]
        if transport.canNotify(.chunkedWrite) {
            pendingNotify.insert(.chunkedWrite)
            chunkedWriteSubscribed = true
        }
        authDeadline = clock().addingTimeInterval(Self.authTimeout)
        for characteristic in pendingNotify { transport.setNotify(characteristic, enabled: true) }
    }

    /// CoreBluetooth reported a notification state change. `errorCode` is the `CBError`/`CBATTError`
    /// code number when the change failed (triage 2026-12-18); nil when none was given.
    func notificationStateChanged(_ characteristic: ZeppCharacteristic, enabled: Bool, failed: Bool,
                                  errorCode: Int? = nil) {
        // Triage 2026-12-18: the `0x2A37` enable from a Measure, a workout or Tier 0 never goes
        // through `pendingNotify`, so a FAILED enable — iOS "Encryption is insufficient", a declined
        // pairing prompt — used to be dropped on the floor and the stream ran as dead air to its end.
        // Recorded (and acted on) here, before the pendingNotify guard, which never holds `0x2A37`.
        if characteristic == .heartRateMeasurement {
            heartRateNotifyChanged(enabled: enabled, failed: failed, errorCode: errorCode)
        }
        // Only an ENABLE (or a failure) settles a pending entry: a late "off" from the previous
        // sync's teardown must not start the next fetch before notify is back on.
        guard pendingNotify.contains(characteristic), enabled || failed else { return }
        if failed {
            pendingNotify.removeAll()
            switch notifyPurpose {
            case .auth?: failAuthentication(busy: .notifyEnableFailed, reason: "notify on \(characteristic.rawValue) failed")   // i18n: machine (reason for the log)
            case .fetch?: finishFetch(interrupted: true)
            case .walk?: finishBackgroundWalk(end: nil)
            case nil: break
            }
            notifyPurpose = nil
            return
        }
        pendingNotify.remove(characteristic)
        guard pendingNotify.isEmpty else { return }
        let purpose = notifyPurpose
        notifyPurpose = nil
        switch purpose {
        case .auth?: startAuthentication()
        case .fetch?: startFetch()
        case .walk?: beginBackgroundWalkRounds()
        case nil: break
        }
    }

    /// A read response or a notification.
    func received(_ characteristic: ZeppCharacteristic, _ bytes: [UInt8]) {
        let now = clock()
        lastFrameAt = now
        switch characteristic {
        case .hardwareRevision:
            let text = String(decoding: bytes, as: UTF8.self)
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
            disHardwareRevision = text.isEmpty ? nil : text
            if hardwareVersion == nil { hardwareVersion = disHardwareRevision }
        case .firmwareRevision:
            // Not exposed by the Helio (§1); kept for another Zepp OS model.
            let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if firmwareVersion == nil, !text.isEmpty { firmwareVersion = text }
        case .batteryLevel:
            if let level = ZeppBatteryLevelCharacteristic.parse(bytes), !isAuthenticated { batteryPercent = level }
        case .heartRateMeasurement:
            // With a key, `0x2A37` comes only from the stream this app starts (§7.1). Anything else
            // (the Heart Rate Broadcast setting, HEALTH 83, say) is the strap talking on its own: noted, never shown.
            if !(liveHeartRateRunning || (tierZeroSubscribed && !isAuthenticated)),
               !within(Self.replyWindow, of: liveHRStoppedAt, now: now) {
                onEvent(.strapNotification(.heartRateMeasurement))
                heartRateFailSafe()
                return
            }
            guard let measurement = ZeppHeartRateMeasurement.parse(bytes) else {
                if liveHeartRateOwner != nil { liveMeasureReport.unparseableFrames += 1 }   // 121h
                return
            }
            guard LiveHR.validBPM.contains(measurement.beatsPerMinute) else {
                // §9 row 5: `00`/`ff` are "no reading", never shown. Counted for the no-reading lines
                // (a Measure's AND a workout's since triage 2026-12-18; never Tier 0's).
                if liveHeartRateOwner != nil { liveMeasureReport.droppedFrames += 1 }
                return
            }
            if liveHeartRateOwner != nil {
                liveMeasureReport.validFrames += 1
                broadcastNoteValidFrame(now: now)   // decision 121
            }
            // A valid frame proves the workout's stream works: the "no heart rate arriving" notice
            // (if the first 30 s were silent) comes down.
            if liveHeartRateOwner == .workout { workoutHeartRateNoReading = false }
            liveHR = measurement.beatsPerMinute
            liveHRAt = now
            rrIntervalsReceived += measurement.rrIntervals.count
            if !isAuthenticated { tierZeroHeartRateSeen = true }
            heartRateObserver?(measurement.beatsPerMinute, now)
        case .chunkedRead, .chunkedWrite:
            // Mutated in place, not through a `guard var` copy: a copy shares the reassembly buffer's
            // storage with `self.link`, so every append would copy the whole message so far (CoW).
            guard link != nil else { return }
            let out = link!.receive(bytes)
            handle(out)
        case .activityControl:
            if workoutWalk != nil {
                lastFetchProgressAt = now
                noteStoppedWalkHeard(now)
                let actions = workoutWalk!.receiveControl(bytes)
                performWalk(actions)
                return
            }
            guard fetch != nil else {
                if !within(Self.replyWindow, of: lastFetchProgressAt, now: now) { onEvent(.strapNotification(.activityControl)) }
                return
            }
            lastFetchProgressAt = now
            let actions = fetch!.receiveControl(bytes)
            perform(actions)
        case .activityData:
            if workoutWalk != nil {
                lastFetchProgressAt = now
                noteStoppedWalkHeard(now)
                let actions = workoutWalk!.receiveData(bytes)
                performWalk(actions)
                return
            }
            guard fetch != nil else {
                if !within(Self.replyWindow, of: lastFetchProgressAt, now: now) { onEvent(.strapNotification(.activityData)) }
                return
            }
            lastFetchProgressAt = now
            // In place (see `.chunkedRead`): a copy made the round buffer's every append O(round size).
            let actions = fetch!.receiveData(bytes)
            perform(actions)
        case .currentTime:
            break
        }
    }

    /// The link dropped. A running find owes its stop to the next connection; a fetch round in
    /// progress can't be acked (the strap keeps unacked data, §6.3); what was stored stays stored.
    func linkLost() {
        isLinkConnected = false
        // Decision 84b: the stream can't be turned off on a dead link; the flag stays set, so the next
        // connection's setup sends the `05 00` (`sendOwedStepsOff`).
        if workoutStepsOn {
            workoutStepsOn = false
            onEvent(.stepStream(stepStreamReport))
        }
        findState.machine.connectionLost()
        findState.persist()
        findPhase = findState.machine.state
        // Decision 89f: a dropped link doesn't end the strap's workout (§18.4); the persisted marker
        // carries it to the next connection's reconciliation.
        workoutMode.linkLost()
        // Decision 125c: a walk after a background run's flush ends here, unfinished (it stays owed);
        // a sync asked for behind it ends below as interrupted, like any sync the link took down.
        if backgroundWalkRunning { finishBackgroundWalk(end: nil, startQueuedSync: false) }
        if fetch != nil || phase == .syncing { finishFetch(interrupted: true) }
        // Triage 2026-12-18: a workout stream the link took down with nothing valid leaves its one
        // report too (the event still reaches the connection before the session is dropped).
        if liveHeartRateOwner == .workout, !workoutHRReportSent, liveMeasureReport.validFrames == 0 {
            reportWorkoutNoReading(now: clock())
        }
        broadcastLinkLost(owner: liveHeartRateOwner)   // decision 121: the marker waits for the next connection
        liveHeartRateRunning = false
        liveHeartRateOwner = nil
        workoutStreamBeganAt = nil
        liveHRKeepAliveAt = nil
        liveHREndsAt = nil
        liveHRStartedAt = nil
        authDeadline = nil
        stepDeadline = nil
        tickTask?.cancel()
        tickTask = nil
        helioLog.notice("helio: link lost")
    }

    /// A user disconnect mid-sync: ack the open round `03 09` while the link is still up (the strap
    /// keeps the data either way), then let `linkLost` finish the sync as interrupted.
    func abortSync() {
        if var walk = workoutWalk {
            let actions = walk.abort()
            workoutWalk = walk
            performWalk(actions)
            return
        }
        guard var fetch else { return }
        let actions = fetch.abort()
        self.fetch = fetch
        perform(actions)
    }

    /// An expiry's teardown (review-225e SF-2): ack the open round `03 09` (queued first), then end the
    /// fetch now as interrupted. `abortSync` alone leaves the session "syncing" (the fetch machine emits
    /// no `.finished` on an abort), which made the caller's disconnect defer its cancel.
    func stopSyncForTeardown() {
        // Decision 125b: a walk after a background run's flush stops the `ZeppWorkoutWalk.stop()` way
        // (an open round's `03 09` is queued now) and ends in this call: the link goes right after.
        if backgroundWalkRunning {
            stopBackgroundWalk()
            finishBackgroundWalk(end: nil, startQueuedSync: false)
        }
        abortSync()
        if fetch != nil || phase == .syncing { finishFetch(interrupted: true) }
    }

    /// Decision 18: backgrounding stops a find; a Measure stream stops too, and so does the keyless
    /// Tier 0 subscription (§16.5: none for background work). A workout's stream keeps running (#227):
    /// the workout's location session keeps the app alive, as the ring's does.
    func appDidEnterBackground() {
        appInBackground = true
        activationSyncSettled = false
        stopFind()
        if liveHeartRateOwner != .workout { stopLiveHeartRate() }
        // The no-reading notice doesn't outlive the foreground that saw it (like the stream itself).
        measureEndedWithoutReading = false
        measureNoReadingCause = nil
        stopTierZero()
    }

    /// The activation sync has been decided for this foreground (decision 81b).
    func activationSyncWasDecided() {
        activationSyncSettled = true
    }

    /// Back in front: a keyless session listens for standard heart rate again (decision 7).
    func appDidBecomeActive() {
        appInBackground = false
        switch phase {
        case .keyless, .keyRejected, .keyRefused, .strapBusy: startTierZero()
        case .starting, .authenticating, .settingUp, .ready, .syncing, .unsupported: break
        }
    }

    // MARK: Time

    private func startTicking() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self else { return }
                self.tick(now: self.clock())
            }
        }
    }

    /// Timeouts, the find machine's stops, the alarm editor's reply timeouts, the live-HR
    /// keep-alive and the sync watchdog. Production calls it every 250 ms; tests call it directly.
    func tick(now: Date) {
        if let authDeadline, now >= authDeadline, phase == .authenticating {
            failAuthentication(busy: .authTimeout, reason: "no auth reply in \(Int(Self.authTimeout)) s")   // i18n: machine (reason for the log)
        }
        if findState.machine.nextDeadline.map({ now >= $0 }) == true {
            performFind(findState.machine.tick(now: now))
        }
        if var editor = alarmEditor, editor.nextDeadline.map({ now >= $0 }) == true {
            let out = editor.tick(now: now)
            alarmEditor = editor
            performAlarm(out)
        }
        if var editor = settingsEditor, editor.nextDeadline.map({ now >= $0 }) == true {
            let out = editor.tick(now: now)
            settingsEditor = editor
            performSettings(out)
        }
        if workoutMode.nextDeadline.map({ now >= $0 }) == true {
            // The end 89c sends on its own (no frames) carries the active seconds OpenCircuit recorded.
            if let active = workoutModeOwner()?.activeSeconds ?? workoutModeMarker.marker?.activeSeconds {
                workoutMode.noteActiveSeconds(active)
            }
            performWorkoutMode(workoutMode.tick(now: now))
        }
        if let stepDeadline, now >= stepDeadline {
            helioLog.notice("helio: setup step \(String(describing: self.currentStep), privacy: .public) timed out")
            nextSetupStep()
        }
        if liveHeartRateRunning {
            // Triage 2026-12-18: a workout stream with nothing valid in its first 30 s leaves ONE
            // counts-only report (the Measure cutoff below never covers workouts). The stream is NOT
            // stopped: the restart watchdog keeps trying, and a late first frame clears the notice.
            if liveHeartRateOwner == .workout, !workoutHRReportSent, liveMeasureReport.validFrames == 0,
               let began = workoutStreamBeganAt, now.timeIntervalSince(began) >= Self.measureNoReadingTimeout {
                reportWorkoutNoReading(now: now)
            }
            if liveHeartRateOwner == .measure, liveHR == nil, let started = liveMeasureStartedAt,
               now.timeIntervalSince(broadcast.fallback?.measureCutoffBase(measureStart: started) ?? started) >= Self.measureNoReadingTimeout {
                // Triage 2026-12-18: a measurement that got nothing valid is over; say so instead
                // of holding "measuring…" on screen to the 90 s end and silently reverting.
                endMeasureWithoutReading(now: now, started: started)
            } else if let end = liveHREndsAt, now >= end {
                if liveHeartRateOwner == .measure, liveHR == nil, let started = liveMeasureStartedAt {
                    endMeasureWithoutReading(now: now, started: started)   // a duration under the cutoff
                } else {
                    stopLiveHeartRate()
                }
            } else if liveHeartRateOwner == .workout, let started = liveHRStartedAt,
                      now.timeIntervalSince(max(liveHRAt ?? started, started)) >= Self.workoutStreamRestartAfter {
                helioLog.notice("helio: workout heart rate stalled; sending start again")
                send(ZeppEndpoint.heartRate, ZeppHeartRateControl.start)
                liveHRStartedAt = now
                liveHRKeepAliveAt = now.addingTimeInterval(1)
            } else if let next = liveHRKeepAliveAt, now >= next {
                send(ZeppEndpoint.heartRate, ZeppHeartRateControl.keepRunning)
                liveHRKeepAliveAt = now.addingTimeInterval(1)
            }
        }
        // Decision 125i: a stopped walk gets `walkStopReplyWait` for its owed reply, a walk on its own the
        // stall timeout; either way it is then abandoned, and a sync asked for behind it is never ended
        // here on its account (it hasn't started: the walk's own bound governs it).
        endStaleBackgroundWalk(now: now)
        if backgroundWalkRunning, let last = lastFetchProgressAt, now.timeIntervalSince(last) > Self.syncStallTimeout {
            abandonBackgroundWalk(reason: "stalled")
        }
        requestLinkResetIfFree()   // a reset a workout or a live stream held back, once it has ended
        if phase == .syncing, syncQueuedBehindWalk == nil, let last = lastFetchProgressAt,
           now.timeIntervalSince(last) > Self.syncStallTimeout {
            helioLog.error("helio: sync stalled; aborting with 03 09")
            if var fetch {
                let actions = fetch.abort()
                self.fetch = fetch
                perform(actions)
            }
            if var walk = workoutWalk {
                let actions = walk.abort()
                workoutWalk = walk
                performWalk(actions)
            }
            finishFetch(interrupted: true)
        }
        broadcastTick(now: now)   // decision 121: the fallback's trigger and an owed restore
    }

    // MARK: Auth (§4)

    private func startAuthentication() {
        guard var link else { return }
        helioLog.notice("helio: authenticating")
        let out = link.startAuthentication()
        self.link = link
        handle(out)
    }

    /// `busy`: why the strap reads as busy (decision 78d's reason word); nil for a refused key, which
    /// is `.keyRefused` while it will be retried (decision 122b) and `.keyRejected` once marked.
    private func failAuthentication(busy: BusyReason?, reason: String, willRetry: Bool = false) {
        authDeadline = nil
        link = nil
        busyReason = busy
        phase = busy != nil ? .strapBusy : (willRetry ? .keyRefused : .keyRejected)
        helioLog.error("helio: auth failed (\(reason, privacy: .public))")
        startTierZero()
    }

    private func handle(_ out: ZeppLink.Output) {
        for write in out.writes { transport?.write(write) }
        for event in out.events {
            switch event {
            case .authenticated:
                authDeadline = nil
                helioLog.notice("helio: authenticated")
                // §16.1/§16.5: the strap reaches an idle link through `…0017` only. `…0016` was
                // subscribed for auth (as HelioVerify proved it on a real strap) and carries nothing
                // but the strap's chunk acks to our own writes, which are not used; it's turned off for
                // the rest of the connection.
                if chunkedWriteSubscribed {
                    chunkedWriteSubscribed = false
                    transport?.setNotify(.chunkedWrite, enabled: false)
                }
                if let trust = keyStore?.trust,
                   let report = HelioKeyAcceptanceReport(before: trust.recordAcceptance(now: clock()), now: clock(), foreground: !appInBackground) {
                    onEvent(.keyAcceptedAfterRefusals(report))   // 122b, 122c: everything is cleared
                }
                onEvent(.authenticated)
                beginSetup()
            case .authenticationFailed(.wrongAuthKey) where passesWrongKeyOn:
                // #372: maybe another strap nearby, not a bad key. Nothing is retried here, and Tier 0
                // isn't started: the connection drops this link and searches for the key's strap.
                authDeadline = nil
                link = nil
                helioLog.error("helio: auth failed (10 05 25); this strap isn't the key's, looking for another")
                onEvent(.keyRefusedByStrap(otherTraffic: otherTrafficBeforeAuth))
            case .authenticationFailed(.wrongAuthKey):
                // Decision 122: a key that worked is refused up to 3 times in a row before it is marked
                // rejected; an unproven one is marked at once (decision 7). Never retried on this link.
                var willRetry = false
                if let trust = keyStore?.trust {
                    let (verdict, record) = trust.recordRefusal(now: clock())
                    willRetry = verdict == .willRetry
                    onEvent(.keyRefusal(HelioKeyRefusalReport(status: ZeppAuthenticator.statusWrongKey, trust: record, now: clock(),
                                                              foreground: !appInBackground, otherTraffic: otherTrafficBeforeAuth)))
                } else {
                    keyStore?.markRejected()
                }
                failAuthentication(busy: nil, reason: "10 05 25, wrong key", willRetry: willRetry)   // i18n: machine (reason for the log)
            case .authenticationFailed(let failure):
                failAuthentication(busy: BusyReason(failure), reason: "\(failure)")
            case .message(let message):
                if phase == .authenticating { otherTrafficBeforeAuth += 1 }
                handleMessage(message)
            case .undecryptable(let endpoint):
                if phase == .authenticating { otherTrafficBeforeAuth += 1 }
                helioLog.error("helio: could not decrypt a message on 0x\(String(format: "%04x", endpoint), privacy: .public)")
            case .droppedChunk:
                if phase == .authenticating { otherTrafficBeforeAuth += 1 }
            case .deviceChunkAck:
                break
            }
        }
    }

    private func send(_ endpoint: UInt16, _ payload: [UInt8]) {
        guard var link else { return }
        lastSentAt[endpoint] = clock()
        do {
            let writes = try link.send(endpoint: endpoint, payload: payload)
            self.link = link
            for write in writes { transport?.write(write) }
        } catch {
            helioLog.error("helio: cannot send to 0x\(String(format: "%04x", endpoint), privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    private func send(_ messages: [ZeppControlMessage]) {
        for message in messages { send(message.endpoint, message.payload) }
    }

    // MARK: Setup (§5, §11–§14)

    private func beginSetup() {
        phase = .settingUp
        setupQueue = [.servicesList, .deviceInfo, .battery, .setTime, .healthConfig,
                      .findCapabilities, .alarms, .alertCapabilities, .alertSettings]
        nextSetupStep()
    }

    private func nextSetupStep() {
        currentStep = nil
        stepDeadline = nil
        while !setupQueue.isEmpty {
            let step = setupQueue.removeFirst()
            // Marked current BEFORE the request goes out, so a reply that arrives within the same
            // call still finds its step.
            currentStep = step
            stepDeadline = clock().addingTimeInterval(Self.stepTimeout)
            if run(step) { return }
            currentStep = nil
            stepDeadline = nil
        }
        setupFinished()
    }

    /// Sends the step's request. true when a reply is awaited.
    private func run(_ step: SetupStep) -> Bool {
        let listed = { (endpoint: UInt16) in self.services?.contains(endpoint) == true }
        switch step {
        case .servicesList:
            send(ZeppEndpoint.servicesList, ZeppServicesList.request)
            return true
        case .deviceInfo:
            guard listed(ZeppEndpoint.deviceInfo) else { return false }
            send(ZeppEndpoint.deviceInfo, ZeppDeviceInfo.request)
            return true
        case .battery:
            guard listed(ZeppEndpoint.battery) else { return false }
            send(ZeppEndpoint.battery, ZeppBatteryStatus.request)
            return true
        case .setTime:
            // Decision 9: the phone's current local time on every connection, after auth. No DST
            // transition command (`07`) in v1.
            let now = clock()
            if listed(ZeppEndpoint.time) {
                send(ZeppEndpoint.time, ZeppTimeCommand.setTime(now, timeZone: .current))
                return true
            }
            if transport?.has(.currentTime) == true {
                // SPEC-GAP: the 0x2A2B fallback has no reply, so it never enables alarm edits (§14).
                transport?.write(ZeppWrite(.currentTime, ZeppTimeCommand.currentTimeBytes(now, timeZone: .current)))
                helioLog.notice("helio: clock set via 0x2A2B (no reply)")
            }
            return false
        case .healthConfig:
            guard listed(ZeppEndpoint.config) else { return false }
            // The hardware-validated read (#223): byte-identical to what HelioVerify sent on a real
            // strap (§10.1 item 8), `03 00 08 07 01 04 05 11 12 13 31`. It includes `0x04`, which is
            // read but never shown as a warning (`recordingWarnings`).
            let request = ZeppConfig.readRequest(group: ZeppConfig.healthGroup, arguments: ZeppConfig.healthReadArguments)
            let spaced = request.map { String(format: "%02x", $0) }.joined(separator: " ")
            helioLog.notice("helio: HEALTH read \(spaced, privacy: .public)")   // control bytes only
            send(ZeppEndpoint.config, request)
            return true
        case .findCapabilities:
            // Sends a stop owed since a link loss first (decision 18), then the read-only `01`.
            let out = findState.machine.connected(controlCapabilities)
            performFind(out)
            return controlCapabilities.isSupported(.findDevice)
        case .alarms:
            guard var editor = alarmEditor, controlCapabilities.isSupported(.alarms) else { return false }
            do {
                let out = try editor.read(now: clock())
                alarmEditor = editor
                performAlarm(out)
                return true
            } catch {
                return false
            }
        case .alertCapabilities:
            guard controlCapabilities.isSupported(.hapticAlerts) else { return false }
            send(ZeppEndpoint.config, ZeppConfigCapabilities.request)
            return true
        case .alertSettings:
            guard configCapabilities?.groups.contains(ZeppConfig.healthGroup) == true else { return false }
            send(ZeppEndpoint.config, ZeppHapticAlertSettings.readRequest)
            return true
        }
    }

    private func advance(from step: SetupStep) {
        guard currentStep == step else { return }
        nextSetupStep()
    }

    private func setupFinished() {
        phase = .ready
        helioLog.notice("helio: ready (clock \(self.clockSet ? "set" : "NOT set", privacy: .public), controls: find \(self.controlCapabilities.isSupported(.findDevice), privacy: .public), alarms \(self.controlCapabilities.isSupported(.alarms), privacy: .public))")
        // Triage 2026-12-18: an authenticated connection that can't run the standard heart-rate
        // stream says so once, flags only — the tester's hardware revision differs from the one the
        // GATT table was verified on (§2), so "0x2A37 was never discovered" must be visible in a
        // bundle even when no Measure or workout ran on this connection.
        if !canStreamHeartRate, !hrUnavailableReported {
            hrUnavailableReported = true
            onEvent(.heartRateStreamUnavailable(
                characteristicDiscovered: transport?.has(.heartRateMeasurement) == true,
                serviceDiscovered: transport?.heartRateServiceDiscovered == true,
                endpointListed: services?.contains(ZeppEndpoint.heartRate) == true))
        }
        sendOwedOrphanStop()   // before any stream or sync (review-238 SF2)
        sendOwedStepsOff()     // decision 84b: a step stream left on is turned off at every connect
        reconcileWorkoutMode() // decision 89f: a strap workout OpenCircuit started may still be running
        if autoSyncOnConnect {
            syncHistory(manual: false)
            if !appInBackground { activationSyncSettled = true }
        }
    }

    private func handleMessage(_ message: ZeppMessage) {
        let payload = message.payload
        if isStrapInitiated(message) {
            onEvent(.strapMessage(endpoint: message.endpoint, opcode: Self.opcode(of: message), length: payload.count))
        }
        switch message.endpoint {
        case ZeppEndpoint.servicesList:
            guard currentStep == .servicesList else { return }
            if let list = ZeppServicesList.parse(payload) {
                services = list
                link?.apply(servicesList: list)
                controlCapabilities = ZeppControlCapabilities(model: model, isAuthenticated: isAuthenticated, services: list)
                alarmEditor = ZeppAlarmEditor(capabilities: controlCapabilities)
                settingsEditor = ZeppSettingsEditor(capabilities: controlCapabilities)
                helioLog.notice("helio: services list, \(list.entries.count) endpoints")
            } else {
                helioLog.error("helio: malformed services list; controls stay off")
            }
            advance(from: .servicesList)
        case ZeppEndpoint.deviceInfo:
            if let info = ZeppDeviceInfo.parse(payload), !info.isAmbiguous {
                // A mis-located field could shift the serial number into a version (the SPEC-GAP in
                // ZeppDeviceInfo.parse). When DIS gave a hardware revision and this one differs, keep
                // neither version (HelioVerify's rule).
                if let dis = disHardwareRevision, let hardware = info.hardwareVersion, dis != hardware {
                    helioLog.notice("helio: device info disagrees with DIS; versions withheld")
                } else {
                    if let hardware = info.hardwareVersion { hardwareVersion = hardware }
                    if let firmware = info.firmwareVersion { firmwareVersion = firmware }
                }
            }
            advance(from: .deviceInfo)
        case ZeppEndpoint.battery:
            if let battery = ZeppBatteryStatus.parse(payload) {
                batteryPercent = battery.level
                charging = battery.isCharging ?? false
                batteryReadAt = clock()
            }
            advance(from: .battery)
        case ZeppEndpoint.time:
            guard currentStep == .setTime else { return }
            clockSet = ZeppTimeCommand.isSuccessReply(payload)
            if var editor = alarmEditor {
                editor.noteTimeSetReply(payload)
                alarmEditor = editor
            }
            helioLog.notice("helio: clock \(self.clockSet ? "set" : "set: unexpected reply", privacy: .public)")
            advance(from: .setTime)
        case ZeppEndpoint.config:
            handleConfig(payload)
        case ZeppEndpoint.findDevice:
            performFind(findState.machine.receive(payload, now: clock()))
        case ZeppEndpoint.alarms:
            guard var editor = alarmEditor else { return }
            let out = editor.receive(payload, now: clock())
            alarmEditor = editor
            performAlarm(out)
        case ZeppEndpoint.connection:
            switch payload.first {
            case 0x03?:
                // §3.5, §16.5: a ping `03` is answered `04` on the same endpoint, the one unsolicited
                // message that needs a reply. An unanswered ping may be what drops an idle link.
                send(ZeppEndpoint.connection, [0x04])
            case 0x02? where payload.count >= 3:
                // §16.2 row 13, §16.5: an MTU announce (u16 LE = MTU − 3). Chunk at the smaller of it
                // and what CoreBluetooth allows; nothing is sent back.
                let announced = Int(payload[1]) | Int(payload[2]) << 8
                if announced >= 20, var link {
                    link.setMaxWriteLength(min(announced, transport?.maxWriteLength ?? announced))
                    self.link = link
                }
            default:
                break
            }
        case ZeppEndpoint.heartRate:
            // §16.2 rows 1–2, §16.4: the sleep events arrive on the `…0017` subscription every session
            // has; nothing is written to the strap to get them (decision 33). 🔴 whether the Helio
            // sends them, so they are an opportunistic hint and nothing depends on them. They carry
            // no time: the connection fetches history, and only the night selection writes sleep.
            switch ZeppHeartRateControl.parse(payload) {
            case .fellAsleep?: onEvent(.fellAsleep)
            case .wokeUp?: onEvent(.wokeUp)
            case .controlReply(let status)?:
                // §7.1's `05 <status>`: recorded for the no-reading lines, nothing else (SPEC-GAP:
                // only `00` was ever observed, so no behaviour hangs off the value). For a Measure's
                // stream AND a workout's (triage 2026-12-18).
                if liveHeartRateOwner != nil { liveMeasureReport.controlStatus = status }
            case nil: break
            }
        case ZeppEndpoint.realtimeSteps where payload.first == 0x07 && workoutStepsOn:
            // Decision 84b/84c: the workout's own stream. The counter goes to the recorder; only the
            // counts go to the breadcrumb.
            guard case .steps(let counter)? = ZeppRealtimeSteps.parse(payload) else {
                stepStreamReport.unreadable += 1
                return
            }
            let now = clock()
            stepStreamReport.frames += 1
            if stepStreamReport.firstFrameDelay == nil, let on = stepStreamFirstOnAt {
                stepStreamReport.firstFrameDelay = max(0, now.timeIntervalSince(on))
            }
            stepCounterObserver?(Int(counter), now)
        case ZeppEndpoint.realtimeSteps where payload.first == 0x07:
            // §16.2 row 5, §16.5: realtime steps flowing unasked means someone else turned the
            // persistent stream on. `05 00` once undoes that and records nothing. `05 01` only ever
            // comes from `startWorkoutSteps` (decision 84b).
            if !realtimeStepsOffSent {
                realtimeStepsOffSent = true
                send(ZeppEndpoint.realtimeSteps, ZeppRealtimeSteps.disable)
            }
        case ZeppEndpoint.realtimeSteps where payload.first == 0x06:
            // The ack of our `05 xx` (§7.2): kept as received for the breadcrumb, never interpreted.
            if case .ack(let status, let enabled)? = ZeppRealtimeSteps.parse(payload) {
                stepStreamReport.ackStatus = status
                stepStreamReport.ackEnabled = enabled
                helioLog.notice("helio: realtime steps ack \(String(format: "06 %02x", status), privacy: .public)")
            }
        case ZeppEndpoint.workout:
            // §18.9: the strap's workout mode. Replies and frames for anything this connection doesn't
            // drive change nothing (they are logged above as strap-initiated when unasked).
            // 89o (a): a `06 00` reply is decided on the marker and the app's workout as they are NOW.
            workoutMode.noteCurrent(marker: workoutModeMarker.marker, owner: workoutModeOwner())
            performWorkoutMode(workoutMode.receive(payload, now: clock()))
        case ZeppEndpoint.activityFetch:
            // Path B fetch control (§6.1). This app drives Path A only (writes to `…0004`, replies
            // notified there; every stored round rides it, 🟢 §6.1 HW), it never writes to `0x004B`,
            // and no unsolicited fetch message exists (§16.2 row 16). So a message here is another
            // app's Path B sync of the same strap over the shared iOS link (plaintext on the Helio,
            // §3.5) — usually the Zepp app still installed and signed in. Feeding it into this
            // session's machines poisoned rounds with foreign announces, lengths and CRCs (a build
            // 114 tester: every sync "2 failed" while Zepp synced alongside). It is counted for the
            // sync line, logged above as strap-initiated, and never parsed.
            if fetch != nil || workoutWalk != nil { syncForeignFetchMessages += 1 }
        default:
            break
        }
    }

    private func handleConfig(_ payload: [UInt8]) {
        switch currentStep {
        case .healthConfig?:
            if let reply = ZeppConfig.parseReadReply(payload), reply.group == ZeppConfig.healthGroup {
                recordingWarnings = Self.recordingWarnings(ZeppHealthSettings(reply))
                helioLog.notice("helio: HEALTH reply read, \(self.recordingWarnings.count, privacy: .public) recording warning(s)")
            } else {
                helioLog.notice("helio: HEALTH reply unreadable; no recording warnings")
            }
            advance(from: .healthConfig)
        case .alertCapabilities?:
            configCapabilities = ZeppConfigCapabilities.parse(payload)
            settingsEditor?.noteConfigCapabilities(configCapabilities)
            advance(from: .alertCapabilities)
        case .alertSettings?:
            let reply = ZeppConfig.parseReadReply(payload)
            hapticAlerts = ZeppHapticAlertSettings(capabilities: controlCapabilities,
                                                   configCapabilities: configCapabilities, healthReply: reply)
            advance(from: .alertSettings)
        default:
            // Outside setup, config replies belong to the settings editor (#228, #229, #230).
            guard var editor = settingsEditor else { return }
            // §17.8 step 1, checked again NOW: a pre-read's reply releases the write only if no sync
            // started and the app didn't go to the background since the tap (review-240 S1, S2).
            settingsWriteBlockedReason = settingsWriteBlockedNow
            let serving = editor.changeInFlight   // decision 121k: which read this reply answers
            let appsOwn = broadcast.exchange != nil
            let out = editor.receive(payload, now: clock(), mayWrite: settingsWriteBlockedReason == nil && broadcastMayReleaseWrite)
            settingsEditor = editor
            performSettings(out)
            if !appsOwn { broadcastObservePersonRead(out.events, serving: serving, now: clock()) }
        }
    }

    // MARK: History fetch (§6), decisions 8, 10

    private func startFetch() {
        guard let sink else { return finishFetch(interrupted: true) }
        let now = clock()
        let plan = HelioFetchPlan.plan(cursors: sink.fetchCursors(timeline: timeline, now: now), now: now,
                                       notBefore: sink.notBefore(timeline: timeline, now: now))
        sink.beginSync(timeline: timeline, now: now)
        syncCounts = (0, 0, 0)
        syncFailedDetails = []
        syncForeignFetchMessages = 0
        historyFetchFinished = false
        var machine = ZeppHistoryFetch(plan: plan, now: now, configuration: .init(ackPolicy: Self.ackPolicy))
        let actions = machine.start()
        fetch = machine
        lastFetchProgressAt = now
        perform(actions)
    }

    private func perform(_ actions: [ZeppHistoryFetch.Action]) {
        for action in actions {
            switch action {
            case .sendControl(let bytes):
                if bytes.count == 2, bytes[0] == ZeppFetchCommand.ackMarker { fetchAcksSent.append(bytes[1]) }
                transport?.write(ZeppWrite(.activityControl, bytes))
            case .roundReady(let round):
                let durable = sink?.persist(round, timeline: timeline, now: clock()) ?? false
                if durable { syncCounts.stored += 1 } else {
                    syncCounts.failed += 1
                    syncFailedDetails.append("\(Self.fetchTypeCode(round.type.rawValue)) notstored")
                }
                helioLog.notice("helio: round \(round.type.displayName, privacy: .public) \(round.parsed.records.count) record(s) \(durable ? "stored" : "NOT stored", privacy: .public); ack 03 09")
                guard var machine = fetch else { continue }
                let next = machine.commit(roundID: round.id, durable: durable)
                fetch = machine
                perform(next)
            case .roundFailed(let type, let failure):
                syncCounts.failed += 1
                syncFailedDetails.append("\(Self.fetchTypeCode(type.rawValue)) \(failure.logWord)")
                helioLog.error("helio: round \(type.displayName, privacy: .public) failed (\(String(describing: failure), privacy: .public))")
            case .noData:
                syncCounts.empty += 1
            case .finished:
                historyFetchFinished = true
                // Decision 125d: the sync is complete; its walk is owed until one finishes. Written
                // BEFORE the walk (in this sync, or after a background run's flush) can start.
                if sink?.workoutWalkDue(timeline: timeline, now: clock()) == true { walkOwed.mark(timeline, now: clock()) }
                if !startWorkoutWalk() { finishFetch(interrupted: false) }
            }
        }
    }

    // MARK: The strap's own workout records (§22, decision 91a)

    /// After every other type: the walk, when the sink asks for one. false = no walk this sync.
    /// Decision 91g (2a): not started in a sync a BGTask run owns. There the walk would come before the
    /// run's Health flush, and a long walk could outlast the task's budget and cost the night (91a). A run
    /// that adopts the session once the walk is under way stops it (`stopWorkoutWalkForBackgroundRun`,
    /// 91h), so no walk round is asked for after the adoption. Decision 125a: the run walks AFTER its
    /// flush instead (`startBackgroundWorkoutWalk`), so the records still arrive in the background.
    private func startWorkoutWalk() -> Bool {
        let now = clock()
        guard !backgroundRunOwnsSyncs else { return false }
        guard let sink, let since = sink.workoutWalkSince(timeline: timeline, now: now) else {
            walkOwed.clear(timeline)   // 125d: nothing to walk is nothing owed
            return false
        }
        fetch = nil
        var walk = ZeppWorkoutWalk(since: since, now: now)
        let actions = walk.start()
        workoutWalk = walk
        lastFetchProgressAt = now
        performWalk(actions)
        return true
    }

    /// Decision 91h (B2): a BGTask run adopted this session while its walk ran. No walk round is asked
    /// for after this: an open round gets its `03 09` (a start reply still due is waited for and acked),
    /// the records already judged stay, the cursor stops before the open record (a later unowned sync
    /// resumes there), and the sync ends uninterrupted (`.finished(.stopped)`): every history type had
    /// finished.
    private func stopWorkoutWalkForBackgroundRun() {
        if backgroundWalkRunning {
            helioLog.notice("helio: a background run adopted the session; workout walk stopped")
            stopBackgroundWalk()
            return
        }
        guard var walk = workoutWalk else { return }
        helioLog.notice("helio: a background run adopted the sync; workout walk stopped")
        let actions = walk.stop()
        workoutWalk = walk
        walkStoppedForBackgroundRun = true
        performWalk(actions)
    }

    /// Set once a background run stopped the walk: its open round is not a failed round.
    @ObservationIgnored private var walkStoppedForBackgroundRun = false

    // MARK: Decision 125: the walk after a background run's flush

    /// Decision 125a: a background run whose sync ended `.synced` has flushed to Apple Health; now the
    /// walk, on this live session, on its own. It is NOT a second sync: no history type is fetched, no
    /// sync-end hook runs, nothing is flushed, and `syncsFinished`, `lastSyncResult` and `lastSyncAt`
    /// don't move. Only on an idle, ready, unowned session (a run hands the session back before its
    /// flush, and a run adopting it later stops the walk at once, 91h B2). false = not started; with
    /// nothing to walk (the strap doesn't own the present) the owed mark is cleared.
    func startBackgroundWorkoutWalk() -> Bool {
        guard phase == .ready, isAuthenticated, isLinkConnected, !needsLinkReset, !backgroundRunOwnsSyncs, !backgroundWalkRunning,
              fetch == nil, workoutWalk == nil, !workoutHoldsLink(), !liveHeartRateRunning, !isFinding,
              let transport, transport.has(.activityControl), transport.has(.activityData), let sink else { return false }
        let now = clock()
        guard let since = sink.workoutWalkSince(timeline: timeline, now: now) else {
            walkOwed.clear(timeline)
            return false
        }
        backgroundWalkRunning = true
        backgroundWalkSince = since
        lastBackgroundWalkEnd = nil
        lastFetchProgressAt = now
        notifyPurpose = .walk
        pendingNotify = [.activityControl, .activityData]
        transport.setNotify(.activityControl, enabled: true)
        transport.setNotify(.activityData, enabled: true)
        helioLog.notice("helio: workout walk after the background run's flush")
        return true
    }

    /// The notify enables are confirmed: the walk's first round.
    private func beginBackgroundWalkRounds() {
        guard backgroundWalkRunning, let since = backgroundWalkSince else { return }
        // Never in an owned sync before its flush (91h B2 stands): a run that adopted the session
        // while the enables were in flight gets the link with nothing asked of the strap.
        guard !backgroundRunOwnsSyncs, syncQueuedBehindWalk == nil else { return finishBackgroundWalk(end: .stopped) }
        let now = clock()
        var walk = ZeppWorkoutWalk(since: since, now: now)
        let actions = walk.start()
        workoutWalk = walk
        lastFetchProgressAt = now
        performWalk(actions)
    }

    /// Decision 125b, 125c: the deadline, the task's end, or something else on the link stops the walk
    /// through `ZeppWorkoutWalk.stop()`: no round is asked for after this, an open round gets `03 09`
    /// (a start reply still due is waited for and acked), the records already judged stay, and the
    /// cursor stops before the open record. The cursor is saved now, since the walk's end may never be
    /// seen (the app can be suspended first); the walk stays owed. Never `03 01`.
    func stopBackgroundWalk() {
        guard backgroundWalkRunning else { return }
        guard var walk = workoutWalk else {
            // Still turning notify on: nothing was asked of the strap.
            if notifyPurpose == .walk { notifyPurpose = nil }
            pendingNotify.subtract([.activityControl, .activityData])
            return finishBackgroundWalk(end: .stopped)
        }
        let actions = walk.stop()
        workoutWalk = walk
        performWalk(actions)
        if backgroundWalkRunning {
            sink?.checkpointWorkoutWalk(timeline: timeline, now: clock())
            // 125i: the strap owes a reply; the wait for it starts at the first stop.
            if backgroundWalkStoppedAt == nil { backgroundWalkStoppedAt = clock() }
        }
    }

    /// Decision 125n: a frame of the stopped walk's open round: the strap is answering.
    private func noteStoppedWalkHeard(_ now: Date) {
        if backgroundWalkRunning, backgroundWalkStoppedAt != nil { backgroundWalkHeardAt = now }
    }

    /// Decision 125i, 125n: a stopped walk that heard nothing from the strap for `walkStopReplyWait` (since
    /// the stop or the open round's last frame), or is still going `walkStopCap` after the stop, is
    /// abandoned. true when it was.
    @discardableResult
    func endStaleBackgroundWalk(now: Date) -> Bool {
        guard backgroundWalkRunning, let stoppedAt = backgroundWalkStoppedAt else { return false }
        let heard = max(stoppedAt, backgroundWalkHeardAt ?? stoppedAt)
        if now.timeIntervalSince(stoppedAt) >= Self.walkStopCap {
            abandonBackgroundWalk(reason: "still answering \(Int(Self.walkStopCap)) s after the stop")   // i18n: machine (reason for the log)
            return true
        }
        guard now.timeIntervalSince(heard) >= Self.walkStopReplyWait else { return false }
        abandonBackgroundWalk(reason: "nothing heard \(Int(Self.walkStopReplyWait * 1000)) ms")   // i18n: machine (reason for the log)
        return true
    }

    /// Decision 125i: end the background walk without its reply. An open data round gets `03 09` (the
    /// strap keeps it), the cursor stays where the stop saved it, the walk stays owed. A reply may still
    /// come and can't be told from the next round's (§6.2), so this link asks for no history round again
    /// (`needsLinkReset`) and is dropped; a sync asked for behind the walk is not ended or recorded (it
    /// never started): the reconnect runs it, in front on connect, in the background by the next run.
    func abandonBackgroundWalk(reason: String) {
        guard backgroundWalkRunning else { return }
        helioLog.error("helio: workout walk abandoned (\(reason, privacy: .public)); the link is reset")
        if var walk = workoutWalk {
            let actions = walk.abort()
            workoutWalk = walk
            performWalk(actions)
        }
        let queued = syncQueuedBehindWalk != nil
        sink?.checkpointWorkoutWalk(timeline: timeline, now: clock())
        finishBackgroundWalk(end: nil, startQueuedSync: false)
        if queued, phase == .syncing, fetch == nil {
            phase = .ready
            syncStatus = nil
        }
        needsLinkReset = true
        requestLinkResetIfFree()
    }

    /// Decision 125n: the owner's reset turn has come (one turn after `onLinkResetNeeded`). true: drop the
    /// link now. A workout, live heart rate or a find that started in between keeps it: the reset stays
    /// needed and is asked for again once the link is free (`tick`).
    func linkResetDue() -> Bool {
        guard needsLinkReset, isLinkConnected else { return false }
        guard linkFreeForReset else {
            linkResetRequested = false
            return false
        }
        return true
    }

    /// 125i: ask for the link reset once, when nothing else uses the link.
    private func requestLinkResetIfFree() {
        guard needsLinkReset, !linkResetRequested, isLinkConnected, linkFreeForReset else { return }
        linkResetRequested = true
        onLinkResetNeeded?()
    }

    /// The walk after a background run's flush is over (`end` nil: it ended without finishing). Its
    /// cursor is saved and the inbox reconciled (`finishWorkoutWalk`), the owed mark cleared only by a
    /// finished walk, and a sync asked for behind it starts now.
    private func finishBackgroundWalk(end: ZeppWorkoutWalk.End?, startQueuedSync: Bool = true) {
        guard backgroundWalkRunning else { return }
        backgroundWalkRunning = false
        backgroundWalkSince = nil
        backgroundWalkStoppedAt = nil
        backgroundWalkHeardAt = nil
        lastBackgroundWalkEnd = end
        workoutWalk = nil
        walkStoppedForBackgroundRun = false
        if notifyPurpose == .walk { notifyPurpose = nil }
        pendingNotify.subtract([.activityControl, .activityData])
        sink?.finishWorkoutWalk(timeline: timeline, now: clock())
        if let end, StrapWorkoutWalkOwed.clears(after: end) { walkOwed.clear(timeline) }
        helioLog.notice("helio: workout walk after the flush ended (\(end.map { String(describing: $0) } ?? "not finished", privacy: .public))")
        let queued = syncQueuedBehindWalk
        syncQueuedBehindWalk = nil
        if let manual = queued, startQueuedSync, isLinkConnected, phase == .syncing {
            beginSyncFetch(manual: manual)   // its own progress clock starts there
        } else if queued == nil, isLinkConnected {
            transport?.setNotify(.activityControl, enabled: false)
            transport?.setNotify(.activityData, enabled: false)
        }
    }

    private func performWalk(_ actions: [ZeppWorkoutWalk.Action]) {
        for action in actions {
            switch action {
            case .sendControl(let bytes):
                if bytes.count == 2, bytes[0] == ZeppFetchCommand.ackMarker { fetchAcksSent.append(bytes[1]) }
                transport?.write(ZeppWrite(.activityControl, bytes))
            case .recordReady(let id, let record):
                let stored = sink?.persistWorkout(record, timeline: timeline, now: clock()) ?? false
                helioLog.notice("helio: workout record \(record.summary.durationSeconds / 60, privacy: .public) min, \(record.heartRate.count, privacy: .public) reading(s) \(stored ? "judged" : "NOT stored", privacy: .public); ack 03 09")
                guard var walk = workoutWalk else { continue }
                let next = walk.commit(recordID: id, stored: stored)
                workoutWalk = walk
                performWalk(next)
            case .roundFailed(let type, let failure, let recordStart):
                if !walkStoppedForBackgroundRun {
                    syncCounts.failed += 1
                    syncFailedDetails.append("\(Self.fetchTypeCode(type.rawValue)) \(failure.logWord)")
                }
                sink?.workoutRoundFailed(recordStart: recordStart, timeline: timeline, now: clock())
                helioLog.error("helio: round \(type.displayName, privacy: .public) failed (\(String(describing: failure), privacy: .public)); kept on the strap")
            case .finished(let end):
                helioLog.notice("helio: workout walk finished (\(String(describing: end), privacy: .public))")
                if backgroundWalkRunning { finishBackgroundWalk(end: end); continue }
                if StrapWorkoutWalkOwed.clears(after: end) { walkOwed.clear(timeline) }
                walkStoppedForBackgroundRun = false
                finishFetch(interrupted: false)
            }
        }
    }

    private func finishFetch(interrupted: Bool) {
        guard phase == .syncing || fetch != nil || workoutWalk != nil else { return }
        fetch = nil
        if workoutWalk != nil {
            workoutWalk = nil
            sink?.finishWorkoutWalk(timeline: timeline, now: clock())
        }
        walkStoppedForBackgroundRun = false
        let interrupted = interrupted && !historyFetchFinished
        historyFetchFinished = false
        pendingNotify.subtract([.activityControl, .activityData])
        if isLinkConnected {
            transport?.setNotify(.activityControl, enabled: false)
            transport?.setNotify(.activityData, enabled: false)
        }
        var result = sink?.finishSync(timeline: timeline, now: clock()) ?? HelioSyncResult()
        result.roundsStored = syncCounts.stored
        result.roundsFailed = syncCounts.failed
        result.roundsFailedDetails = syncFailedDetails
        result.foreignFetchMessages = syncForeignFetchMessages
        result.typesEmpty = syncCounts.empty
        result.interrupted = interrupted
        result.endedInBackgroundRun = backgroundRunOwnsSyncs
        result.identity = identity
        result.nightsFinalized = finalizeNightsOnHandOff
        finalizeNightsOnHandOff = nil
        let now = clock()
        lastSyncResult = result
        syncsFinished += 1
        if let today = result.todaySteps { steps = today }
        if !interrupted { lastSyncAt = now }
        if phase == .syncing { phase = .ready }
        syncStatus = Self.status(for: result)
        syncStatusIsRoutine = Self.isRoutine(result)
        helioLog.notice("helio: sync finished: \(result.roundsStored, privacy: .public) stored, \(result.roundsFailed, privacy: .public) failed, \(result.typesEmpty, privacy: .public) empty, \(result.nights.count, privacy: .public) night(s)\(interrupted ? ", interrupted" : "", privacy: .public)")
        if isLinkConnected, services?.contains(ZeppEndpoint.battery) == true {
            send(ZeppEndpoint.battery, ZeppBatteryStatus.request)
        }
        let timeline = self.timeline
        Task { @MainActor in await self.onSyncFinished(result, timeline) }
    }

    /// Plain-language warnings for the HEALTH switches that stop the strap RECORDING something
    /// (§5.5), off only when the strap reported them off (unknown is not off). HEALTH `0x04` ("Active
    /// HR monitoring") is a sampling boost during activity, not a recording switch, so it is never a
    /// warning; neither is heart-rate sharing, which only affects live broadcast without a key.
    static func recordingWarnings(_ settings: ZeppHealthSettings) -> [String] {
        var out: [String] = []
        if settings.heartRateMonitoring == 0x00 {
            out.append(String(localized: "All-day heart rate is off, so heart rate, resting heart rate and HRV history may be missing."))
        }
        if settings.highAccuracySleep == false {
            out.append(String(localized: "High-accuracy sleep monitoring is off, so sleep stages may be missing."))
        }
        if settings.sleepBreathingQuality == false {
            out.append(String(localized: "Sleep breathing quality is off, so sleep respiratory rate may be missing."))
        }
        if settings.stressMonitoring == false { out.append(String(localized: "Stress monitoring is off, so stress will be empty.")) }
        if settings.allDaySpO2 == false { out.append(String(localized: "All-day SpO₂ is off, so automatic SpO₂ readings will be empty.")) }
        return out
    }

    /// A finished sync with nothing to report beyond "Synced" / "Up to date".
    static func isRoutine(_ result: HelioSyncResult) -> Bool { !result.interrupted && result.roundsFailed == 0 }

    /// A fetch type's two-hex code for the sync line (`0x01` → `"01"`): codes, never names, so the
    /// line stays short and greppable against §6.5 / §22.
    static func fetchTypeCode(_ raw: UInt8) -> String { String(format: "%02x", raw) }   // i18n: machine

    static func status(for result: HelioSyncResult) -> String {
        if result.interrupted { return String(localized: "Sync interrupted: what arrived is saved, the rest stays on the strap") }
        if result.roundsFailed > 0 { return String(localized: "Synced with \(String(result.roundsFailed)) failed round(s); they stay on the strap for next time") }
        return result.roundsStored == 0 ? String(localized: "Up to date") : String(localized: "Synced")
    }

    // MARK: What the strap sends on its own (#233)

    /// A message this session didn't ask for: one of the strap-to-phone messages the spec lists (§16.2),
    /// or anything on an endpoint this session hasn't sent to in the last `replyWindow`. Its time is its
    /// arrival, which is "at or before now" for the strap: whether it queues messages is unknown.
    private func isStrapInitiated(_ message: ZeppMessage) -> Bool {
        let first = message.payload.first
        switch message.endpoint {
        case ZeppEndpoint.heartRate where first == 0x06: return true                     // sleep events, §16.2
        case ZeppEndpoint.connection where first == 0x03 || first == 0x02: return true   // ping, MTU, §16.2
        case ZeppEndpoint.realtimeSteps where first == 0x07: return !workoutStepsOn     // steps, §16.2 row 5 (unasked)
        case Self.workoutEndpoint where first == 0x14 && workoutMode.isActive: return false  // our workout's frames, §18.9
        case Self.workoutEndpoint where first == 0x20 || first == 0x11: return true      // workout, §16.2 rows 8–9
        case ZeppEndpoint.alarms where first == 0x0f: return true                        // edited on the strap, §12.5
        case ZeppEndpoint.findDevice where [0x07, 0x11, 0x13].contains(first): return true  // §11.3, §11.5
        default: return !within(Self.replyWindow, of: lastSentAt[message.endpoint], now: clock())
        }
    }

    /// The opcode bytes logged for a message: its first byte, and the event byte too for the sleep
    /// events (`06 01` / `06 00`). Never more: the rest can be a measurement.
    static func opcode(of message: ZeppMessage) -> [UInt8] {
        let isSleepEvent = message.endpoint == ZeppEndpoint.heartRate && message.payload.first == 0x06
        return Array(message.payload.prefix(isSleepEvent ? 2 : 1))
    }

    /// §16.5: standard heart rate that nothing on this connection asked for. Do what Gadgetbridge does,
    /// once: `04 00` on `0x001D` (with a key) and unsubscribe. It only stops a stream.
    private func heartRateFailSafe() {
        // Never the workout's own stream (#227, review-238 B1 d). It can't reach here today (a running
        // stream is never "unasked for"); the guard keeps it that way.
        guard !heartRateFailSafeSent, liveHeartRateOwner != .workout else { return }
        heartRateFailSafeSent = true
        if isAuthenticated, services?.contains(ZeppEndpoint.heartRate) == true {
            send(ZeppEndpoint.heartRate, ZeppHeartRateControl.stop)
        }
        transport?.setNotify(.heartRateMeasurement, enabled: false)
    }

    /// The chunk size this connection's link uses (for tests of the MTU announce).
    var chunkWriteLength: Int? { link?.transport.maxWriteLength }

    private func within(_ window: TimeInterval, of time: Date?, now: Date) -> Bool {
        guard let time else { return false }
        return now >= time && now.timeIntervalSince(time) <= window
    }

    // MARK: Live heart rate (§7.1)

    /// Tier 0 (decision 7): listen to standard heart rate without auth. Shown only if it arrives.
    private func startTierZero() {
        // §16.5: nothing is subscribed for display while the app is in the background.
        guard !appInBackground, !tierZeroSubscribed, let transport, transport.has(.heartRateMeasurement),
              transport.canNotify(.heartRateMeasurement) else { return }
        tierZeroSubscribed = true
        noteHeartRateNotifyRequested()
        transport.setNotify(.heartRateMeasurement, enabled: true)
    }

    private func stopTierZero() {
        // The 0x2A37 subscription is the workout stream's too: never dropped under it (#227).
        guard tierZeroSubscribed, liveHeartRateOwner != .workout else { return }
        tierZeroSubscribed = false
        transport?.setNotify(.heartRateMeasurement, enabled: false)
    }

    /// The authenticated stream: start, then `04 02` every second, stop after `duration`.
    func startLiveHeartRate(duration: TimeInterval = 60) {
        guard !liveHeartRateRunning, let transport else { return }
        guard canStreamHeartRate else {
            // Triage 2026-12-18: an authenticated connection that can't run the stream (`0x2A37`
            // never discovered on this hardware, or `0x001D` not listed) used to refuse silently —
            // "live HR start silently does nothing". Nothing is sent (the wire is unchanged); the
            // notice and one counts-only report say what's missing.
            if isAuthenticated, services != nil {
                measureEndedWithoutReading = true
                measureNoReadingCause = .streamUnavailable
                onEvent(.liveMeasureNoReading(unavailableReport()))
            }
            return
        }
        stopBackgroundWalk()   // decision 125c: live heart rate takes the link from the walk
        liveMeasureStarts += 1
        // A new measurement shows only its own readings (decision 30), never the last one's.
        liveHR = nil
        liveHRAt = nil
        measureEndedWithoutReading = false
        measureNoReadingCause = nil
        liveMeasureReport = StrapLiveMeasureReport()
        liveMeasureReport.heartRateCharacteristics = transport.heartRateCharacteristicCount
        noteHeartRateNotifyRequested()
        transport.setNotify(.heartRateMeasurement, enabled: true)
        send(ZeppEndpoint.heartRate, ZeppHeartRateControl.start)
        let now = clock()
        liveMeasureStartedAt = now
        liveHRKeepAliveAt = now.addingTimeInterval(1)
        liveHREndsAt = now.addingTimeInterval(duration)
        liveHeartRateRunning = true
        liveHeartRateOwner = .measure
        broadcastStreamStarted(now: now)   // decision 121
    }

    /// A Measure is "delivering" while its last reading is at most this old (the strap sends one a second).
    nonisolated static let measureFreshFor: TimeInterval = 10

    /// The running Measure ends `duration` from now instead. Nothing is sent: the 1 s keep-alive simply
    /// goes on. False, with nothing changed, without a recent reading, so a stream that went quiet still
    /// ends on time and can be started afresh. Never a workout's stream, which has no end.
    @discardableResult
    func extendLiveHeartRate(duration: TimeInterval) -> Bool {
        let now = clock()
        guard liveHeartRateRunning, liveHeartRateOwner == .measure, liveHR != nil,
              let at = liveHRAt, now.timeIntervalSince(at) <= Self.measureFreshFor else { return false }
        liveHREndsAt = now.addingTimeInterval(duration)
        return true
    }

    /// A workout's stream (#227): the same start and 1 s `04 02` keep-alive, with no time limit, until
    /// `stopWorkoutHeartRate()` (or the link drops). A running Measure is taken over, not restarted.
    // SPEC-GAP: §7.1 gives no maximum stream duration; none is applied here (see
    // `workoutStreamRestartAfter` for a strap that stops by itself).
    func startWorkoutHeartRate() {
        guard let transport else { return }
        guard canStreamHeartRate else {
            // Triage 2026-12-18: a workout on a connection that can't run the stream recorded
            // 0 HR with nothing said. One counts-only report; nothing is sent.
            if isAuthenticated, services != nil, !workoutHRReportSent {
                workoutHRReportSent = true
                workoutHeartRateNoReading = true
                onEvent(.workoutHeartRateNoReading(unavailableReport()))
            }
            return
        }
        stopBackgroundWalk()   // decision 125c: a workout takes the link from the walk
        measureEndedWithoutReading = false
        measureNoReadingCause = nil
        workoutHeartRateNoReading = false
        workoutHRReportSent = false
        let now = clock()
        workoutStreamBeganAt = now
        if liveHeartRateRunning {
            liveHeartRateOwner = .workout
            liveHREndsAt = nil
            liveHRStartedAt = now
            return
        }
        liveMeasureReport = StrapLiveMeasureReport()
        liveMeasureReport.heartRateCharacteristics = transport.heartRateCharacteristicCount
        noteHeartRateNotifyRequested()
        transport.setNotify(.heartRateMeasurement, enabled: true)
        send(ZeppEndpoint.heartRate, ZeppHeartRateControl.start)
        liveHRKeepAliveAt = now.addingTimeInterval(1)
        liveHREndsAt = nil
        liveHRStartedAt = now
        liveHeartRateRunning = true
        liveHeartRateOwner = .workout
        broadcastStreamStarted(now: now)   // decision 121
    }

    /// Stops the stream only if a workout owns it.
    func stopWorkoutHeartRate() {
        guard liveHeartRateOwner == .workout else { return }
        stopLiveHeartRate()
    }

    /// Review-238 SF2: a killed process's workout stream is owed one `04 00` (§7.1), set by the
    /// recorder's launch recovery (`StrapWorkoutOrphanStop`). Sent at this connection's first
    /// authenticated `ready` (`setupFinished`, before any stream or sync) or at once if already ready,
    /// then cleared. A stream this connection runs itself means the strap streams for us now: nothing
    /// to stop, so it's only cleared. A strap without the heart-rate endpoint never streamed: cleared.
    func sendOwedOrphanStop() {
        guard orphanStop.owed, isAuthenticated else { return }
        if canStreamHeartRate, !liveHeartRateRunning {
            send(ZeppEndpoint.heartRate, ZeppHeartRateControl.stop)
            helioLog.notice("helio: sent the 04 00 owed since an interrupted workout")
        }
        orphanStop.owed = false
    }

    // MARK: Realtime steps for an indoor workout (decision 84b)

    /// The step stream is possible on this connection: authenticated, and the services list has
    /// `0x0016` (§16.2 row 5). Nothing is ever sent to a strap that doesn't list it.
    var canStreamSteps: Bool {
        isAuthenticated && isLinkConnected && services?.contains(ZeppEndpoint.realtimeSteps) == true
    }

    /// Decision 84b: `05 01` only at the start (and resume) of an indoor workout, on an authenticated
    /// connection whose services list has `0x0016`. The recorder calls this for an indoor run or walk
    /// only; the session also refuses unless a workout holds its link. The persisted flag is set BEFORE
    /// the write, so a process killed right after it still owes the `05 00`. true when sent.
    @discardableResult
    func startWorkoutSteps() -> Bool {
        guard canStreamSteps, workoutHoldsLink(), !workoutStepsOn else { return false }
        stepStreamFlag.turnedOn = true
        workoutStepsOn = true
        if stepStreamFirstOnAt == nil { stepStreamFirstOnAt = clock() }
        send(ZeppEndpoint.realtimeSteps, ZeppRealtimeSteps.enable)
        helioLog.notice("helio: realtime steps on (05 01) for an indoor workout")
        return true
    }

    /// `05 00` for the workout's stream (End, pause, cancel). On a live link the flag clears once it is
    /// sent; on a link that is gone it stays, and the next connection's setup sends it.
    func stopWorkoutSteps() {
        guard workoutStepsOn else { return }
        workoutStepsOn = false
        if isLinkConnected, isAuthenticated {
            send(ZeppEndpoint.realtimeSteps, ZeppRealtimeSteps.disable)
            stepStreamFlag.clear()
            helioLog.notice("helio: realtime steps off (05 00)")
        }
        onEvent(.stepStream(stepStreamReport))
    }

    /// Decision 84b: at every connect, a `05 00` when the persisted flag says this app turned the stream
    /// on, or a journal said a workout ended or was killed with it on. Sent at this connection's first
    /// authenticated `ready` (`setupFinished`, before any workout can turn it on again), then cleared. A
    /// strap whose services list lacks `0x0016` never got a `05 01`: cleared, nothing sent.
    func sendOwedStepsOff() {
        guard stepStreamFlag.owesOff, isAuthenticated, !workoutStepsOn else { return }
        if canStreamSteps {
            send(ZeppEndpoint.realtimeSteps, ZeppRealtimeSteps.disable)
            helioLog.notice("helio: sent the 05 00 owed for a step stream left on")
        }
        stepStreamFlag.clear()
    }

    // MARK: The strap's workout mode (decision 89, §18.9)

    /// The workout mode is possible on this connection: authenticated, up, and the services list has
    /// `0x0019`. Nothing is ever sent there otherwise.
    var canUseWorkoutMode: Bool {
        isAuthenticated && isLinkConnected && services?.contains(ZeppEndpoint.workout) == true
    }

    /// Decision 89a: §18.9's start sequence for `sport`, right after OpenCircuit's own start, with the
    /// start time OpenCircuit records. Refused (false, nothing sent) unless the connection can and a
    /// workout holds the link; the recorder then records phone-side, as before.
    @discardableResult
    func startWorkoutMode(_ sport: ZeppWorkoutSport, startTime: UInt32) -> Bool {
        guard canUseWorkoutMode, workoutHoldsLink() else { return false }
        stopBackgroundWalk()   // decision 125c: a strap workout takes the link from the walk
        helioLog.notice("helio: workout mode start (01, 06 00, then 02 \(String(format: "%02x", sport.code), privacy: .public))")
        performWorkoutMode(workoutMode.start(sport, startTime: startTime, now: clock()))
        return true
    }

    /// `03 02` with OpenCircuit's active seconds, if the strap's workout is ours on this connection.
    func pauseWorkoutMode(activeSeconds: UInt32) {
        guard isLinkConnected else { return }
        performWorkoutMode(workoutMode.pause(activeSeconds: activeSeconds, now: clock()))
    }

    /// `03 03` with OpenCircuit's active seconds.
    func resumeWorkoutMode(activeSeconds: UInt32) {
        guard isLinkConnected else { return }
        performWorkoutMode(workoutMode.resume(activeSeconds: activeSeconds, now: clock()))
    }

    /// `03 02` then `03 04` (save) with the final active seconds (89a). On a link that is gone, the
    /// marker (already marked ended by the recorder) carries it to the next connection.
    func endWorkoutMode(activeSeconds: UInt32) {
        guard isLinkConnected else { return }
        performWorkoutMode(workoutMode.end(activeSeconds: activeSeconds, now: clock()))
    }

    /// Decision 89f, at this connection's first authenticated `ready`: a persisted marker is settled
    /// with `06 00`. A strap whose services list lacks `0x0019` never got a `02`: cleared, nothing sent.
    func reconcileWorkoutMode() {
        guard isAuthenticated, let marker = workoutModeMarker.marker else { return }
        guard services?.contains(ZeppEndpoint.workout) == true else {
            workoutModeMarker.clear(startTime: marker.startTime)
            return
        }
        helioLog.notice("helio: workout mode marker set; checking the strap's state (06 00)")
        performWorkoutMode(workoutMode.reconcile(marker, owner: workoutModeOwner(), now: clock()))
    }

    private func performWorkoutMode(_ out: ZeppWorkoutModeMachine.Output) {
        // The marker first: it is set before `02` goes out (89f).
        for event in out.events {
            switch event {
            // 89p (b): merged, never overwritten: an End the recorder persisted stays.
            case .setMarker(let marker): workoutModeMarker.set(marker.merged(over: workoutModeMarker.marker))
            case .markStrapPaused(let paused):
                if let start = workoutMode.marker?.startTime {
                    workoutModeMarker.update(startTime: start) { $0.strapPaused = paused }
                }
            case .clearMarker(let start): workoutModeMarker.clear(startTime: start)
            default: break
            }
        }
        for payload in out.messages { send(ZeppEndpoint.workout, payload) }
        for event in out.events {
            if let line = Self.workoutModeBreadcrumb(event) {
                helioLog.notice("helio: workout mode: \(line, privacy: .public)")
                onEvent(.workoutMode(line))
            }
            workoutModeObserver?(event)
        }
    }

    /// One breadcrumb line per outcome (89c: control bytes and outcome only, never values); nil for
    /// the events that aren't outcomes (frames, marker bookkeeping).
    nonisolated static func workoutModeBreadcrumb(_ event: ZeppWorkoutModeMachine.Event) -> String? {
        switch event {
        case .running: return "running (first 14 frame after 03 01)"
        case .unavailable(let reason):
            switch reason {
            case .noReply(let step): return "fallback, phone-side: no reply to \(Self.stepBytes(step)) in 8 s"
            case .refused(let step, let status): return String(format: "fallback, phone-side: %@ answered status %02x", Self.stepBytes(step), status)
            case .notIdle: return "fallback, phone-side: 06 00 not idle; nothing started or touched"
            case .noFrames: return "fallback, phone-side: no 14 frame in 15 s; ended 03 02 + 03 04"
            case .unavailable: return "fallback, phone-side: another 0x0019 exchange in progress"
            }
        case .ended: return "ended 03 02 + 03 04, both 10 03 01"
        case .endUnconfirmed: return "end not confirmed; the marker stays for the next connection"
        case .reconciled(let outcome):
            switch outcome {
            case .carriedOn: return "reconnect: 06 00 ours and the app's workout runs; carried on"
            case .endedForApp: return "reconnect: 06 00 ours and the app's workout ended; sending 03 02 + 03 04"
            case .idle: return "reconnect: 06 00 idle; marker cleared"
            case .foreign: return "reconnect: 06 00 running but not ours; not touched, marker cleared"
            case .noReply: return "reconnect: no 06 00 reply in 8 s; marker kept"
            case .unplaced(let shape): return "reconnect: 06 00 answered with \(shape); not touched, marker kept"
            }
        case .frame, .setMarker, .markStrapPaused, .clearMarker:
            return nil
        }
    }

    private nonisolated static func stepBytes(_ step: ZeppWorkoutModeMachine.Step) -> String {
        switch step {
        case .capability: return "01"
        case .state: return "06 00"
        case .start: return "02"
        case .started: return "03 01"
        }
    }

    func stopLiveHeartRate() {
        guard liveHeartRateRunning else { return }
        let owner = liveHeartRateOwner
        // Triage 2026-12-18: a workout stream that ends before the 30 s check with nothing valid
        // still leaves its one report (End, cancel, a disconnect's teardown).
        if liveHeartRateOwner == .workout, !workoutHRReportSent, liveMeasureReport.validFrames == 0 {
            reportWorkoutNoReading(now: clock())
        }
        liveHeartRateRunning = false
        liveHeartRateOwner = nil
        workoutStreamBeganAt = nil
        liveHRStoppedAt = clock()
        liveHRKeepAliveAt = nil
        liveHREndsAt = nil
        liveHRStartedAt = nil
        liveMeasureStartedAt = nil
        send(ZeppEndpoint.heartRate, ZeppHeartRateControl.stop)
        transport?.setNotify(.heartRateMeasurement, enabled: false)
        broadcastStreamEnded(now: clock(), owner: owner)   // decision 121c: restore now if it may
    }

    /// Decision 121a: the stream's start once more, after the fallback turned Heart Rate Broadcast on.
    func resendLiveHeartRateStart(now: Date) {
        guard liveHeartRateRunning else { return }
        send(ZeppEndpoint.heartRate, ZeppHeartRateControl.start)
        if liveHeartRateOwner == .workout { liveHRStartedAt = now }   // the restart watchdog counts from it
        liveHRKeepAliveAt = now.addingTimeInterval(1)
    }

    /// The `0x2A37` notify enable failed on this connection (decision 121a's trigger needs it not to).
    var heartRateNotifyFailed: Bool {
        if case .failed = hrNotify { return true }
        return false
    }

    /// The running Measure got no valid frame (triage 2026-12-18): stop it, flag the UI notice, and
    /// emit the counts-only report for the breadcrumb (what arrived, what was dropped, the `05`
    /// status, and the `0x2A37` notify enable's fate).
    private func endMeasureWithoutReading(now: Date, started: Date,
                                          cause: StrapMeasureNoReadingCause = .silence) {
        var report = liveMeasureReport
        report.elapsed = now.timeIntervalSince(started)
        report.notify = notifyOutcome
        broadcastDecorate(&report)   // decision 121h
        measureEndedWithoutReading = true
        measureNoReadingCause = cause
        stopLiveHeartRate()
        onEvent(.liveMeasureNoReading(report))
    }

    // MARK: The 0x2A37 subscription's fate (triage 2026-12-18)

    /// An enable is about to be sent for a stream this session starts. A connection that already
    /// confirmed notifications stays confirmed (iOS re-confirms an enable on an already-notifying
    /// characteristic; a missing re-confirm must not read as "never confirmed").
    private func noteHeartRateNotifyRequested() {
        if hrNotify != .confirmed { hrNotify = .requested }
    }

    /// CoreBluetooth's verdict on a `0x2A37` notify change. A FAILED enable means no frame can ever
    /// arrive: a running Measure is over now (with the code in its report), a workout's stream leaves
    /// its one report and the screen notice, and keeps its restart watchdog (nothing else is sent).
    private func heartRateNotifyChanged(enabled: Bool, failed: Bool, errorCode: Int?) {
        if failed {
            hrNotify = .failed(errorCode)
            helioLog.error("helio: 0x2A37 notify change failed (code \(errorCode.map(String.init) ?? "none", privacy: .public))")
            guard liveHeartRateRunning else { return }
            if liveHeartRateOwner == .measure, let started = liveMeasureStartedAt {
                endMeasureWithoutReading(now: clock(), started: started, cause: .notifyFailed)
            } else if liveHeartRateOwner == .workout {
                reportWorkoutNoReading(now: clock())
            }
        } else if enabled {
            hrNotify = .confirmed
        } else {
            hrNotify = .idle
        }
    }

    /// The report's notify field, from this connection's record.
    private var notifyOutcome: StrapLiveMeasureReport.NotifyOutcome {
        switch hrNotify {
        case .confirmed: return .confirmed
        case .failed(let code): return .failed(code: code)
        case .idle, .requested: return .unconfirmed
        }
    }

    /// One counts-only report per workout stream with no valid reading (the 30 s check, a failed
    /// notify enable, or an end with none), and the workout screen's notice flag. Never stops the
    /// stream and never sends anything.
    private func reportWorkoutNoReading(now: Date) {
        guard !workoutHRReportSent else { return }
        workoutHRReportSent = true
        workoutHeartRateNoReading = true
        var report = liveMeasureReport
        report.elapsed = workoutStreamBeganAt.map { max(0, now.timeIntervalSince($0)) } ?? 0
        report.notify = notifyOutcome
        broadcastDecorate(&report)   // decision 121h
        onEvent(.workoutHeartRateNoReading(report))
    }

    /// A report for a start the connection refused outright (`canStreamHeartRate` false while
    /// authenticated): which piece is missing, with nothing sent and no elapsed time.
    private func unavailableReport() -> StrapLiveMeasureReport {
        var report = StrapLiveMeasureReport()
        report.characteristicDiscovered = transport?.has(.heartRateMeasurement) == true
        report.serviceDiscovered = transport?.heartRateServiceDiscovered == true
        report.endpointListed = services?.contains(ZeppEndpoint.heartRate) == true
        report.heartRateCharacteristics = transport?.heartRateCharacteristicCount ?? 0
        report.notify = notifyOutcome
        return report
    }

    // MARK: Find my strap and buzz (§11, §13.2), decisions 18, 19, 22

    /// Starts "find device". Stops by itself after 60 s. nil on success, else why it didn't start.
    @discardableResult
    func startFind() -> String? {
        do {
            let out = try findState.machine.start(now: clock())
            stopBackgroundWalk()   // decision 125c: find takes the link from the walk
            helioLog.notice("helio: find START")
            performFind(out)
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    func stopFind() {
        guard findState.machine.isBuzzing else { return }
        helioLog.notice("helio: find STOP (user or screen left)")
        performFind(findState.machine.stop())
    }

    /// One short buzz (2 s): find start, then stop.
    @discardableResult
    func buzz() -> String? {
        do {
            let out = try findState.machine.buzz(now: clock())
            stopBackgroundWalk()   // decision 125c
            helioLog.notice("helio: buzz")
            performFind(out)
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    private func performFind(_ out: ZeppFindDevice.Output) {
        send(out.messages)
        findState.persist()
        findPhase = findState.machine.state
        for event in out.events {
            switch event {
            case .capabilities(let version):
                findVersion = version
                advance(from: .findCapabilities)
            case .stopped(let reason):
                helioLog.notice("helio: find stopped (\(String(describing: reason), privacy: .public))")
            case .owedStopSent:
                helioLog.notice("helio: sent the find stop owed since the link dropped")
            default:
                break
            }
        }
    }

    // MARK: Alarms (§12, §15.2), decision 20

    /// Re-reads the strap's list. Read-only.
    func readAlarms() {
        guard var editor = alarmEditor else { return }
        do {
            let out = try editor.read(now: clock())
            alarmEditor = editor
            performAlarm(out)
        } catch {
            alarmNotice = Self.describe(error)
        }
    }

    /// A new alarm in the lowest free slot. nil when the write went out. `quiet`: a write the person
    /// didn't make on the Alarms screen (Shortcuts' wake alarm, review-261 N2) leaves that screen's
    /// `alarmNotice` alone, from the write to its re-read.
    @discardableResult
    func addAlarm(hour: UInt8, minute: UInt8, days: ZeppAlarmDays, quiet: Bool = false) -> String? {
        editAlarm(quiet: quiet) { try $0.add(hour: hour, minute: minute, days: days, isEnabled: true, now: self.clock()) }
    }

    /// Replaces one slot (an edit, or enable/disable).
    @discardableResult
    func replaceAlarm(_ alarm: ZeppAlarm, quiet: Bool = false) -> String? {
        editAlarm(quiet: quiet) { try $0.replace(alarm, now: self.clock()) }
    }

    @discardableResult
    func deleteAlarm(slot: UInt8, quiet: Bool = false) -> String? {
        editAlarm(quiet: quiet) { try $0.delete(slot: slot, now: self.clock()) }
    }

    private func editAlarm(quiet: Bool, _ body: (inout ZeppAlarmEditor) throws -> ZeppAlarmEditor.Output) -> String? {
        guard var editor = alarmEditor else { return String(localized: "Alarms aren't available on this connection.") }
        do {
            let out = try body(&editor)
            alarmEditor = editor
            quietAlarmWrite = quiet
            if !quiet { alarmNotice = String(localized: "Saving to the strap…") }
            performAlarm(out)
            return nil
        } catch {
            let reason = Self.describe(error)
            if !quiet { alarmNotice = reason }
            return reason
        }
    }

    /// The write in flight is a quiet one (`addAlarm(…, quiet: true)`): its outcome leaves `alarmNotice`.
    @ObservationIgnored private var quietAlarmWrite = false

    private func performAlarm(_ out: ZeppAlarmEditor.Output) {
        send(out.messages)
        for event in out.events {
            switch event {
            case .listRead(let alarms):
                helioLog.notice("helio: alarm list read, \(alarms.count, privacy: .public) alarm(s)")
                if currentStep == .alarms { onSetupAlarmsRead?() }
                advance(from: .alarms)
            case .listUnreadable(let error):
                alarmNotice = String(localized: "Couldn't read the strap's alarms.")
                helioLog.error("helio: alarm list unreadable (\(String(describing: error), privacy: .public))")
                advance(from: .alarms)
            case .changedOnStrap:
                alarmNotice = String(localized: "The strap's alarms changed. Reading them again.")
                readAlarms()
            case .writeAcknowledged(let write):
                helioLog.notice("helio: alarm slot \(write.slot, privacy: .public) acknowledged; reading back")
            case .writeFailed(let write, let failure):
                if !quietAlarmWrite { alarmNotice = String(localized: "The strap didn't confirm the change. Nothing was retried.") }
                quietAlarmWrite = false
                helioLog.error("helio: alarm slot \(write.slot, privacy: .public) write failed (\(String(describing: failure), privacy: .public))")
            case .writeChecked(let check):
                if !quietAlarmWrite {
                    alarmNotice = check.slotMatches && check.otherSlotsUnchanged
                        ? String(localized: "Saved on the strap.")
                        : String(localized: "The strap's list doesn't match what was saved. Check it below.")
                }
                quietAlarmWrite = false
                helioLog.notice("helio: alarm slot \(check.write.slot, privacy: .public) re-read: matches \(check.slotMatches, privacy: .public), others unchanged \(check.otherSlotsUnchanged, privacy: .public)")
            case .writeUnverified:
                if !quietAlarmWrite { alarmNotice = String(localized: "Saved, but the strap's list couldn't be read back.") }
                quietAlarmWrite = false
            }
            alarmEventObserver?(event)
        }
    }

    // MARK: Strap settings (§17, §19), #228, #229, #230

    /// Settings can be read: authenticated, set up, the link up, and the config endpoint offered.
    /// Never during setup, whose own config reads are routed by step.
    var canReadStrapSettings: Bool {
        isLinkConnected && isAuthenticated && (phase == .ready || phase == .syncing)
            && settingsEditor?.capabilities.isSupported(.hapticAlerts) == true
    }

    /// Settings can be changed: as above, not during a history fetch (§17.8 step 1), and not from the
    /// background. Checked at the tap AND again when the write would leave (`settingsWriteBlockedNow`).
    var canChangeStrapSettings: Bool { canReadStrapSettings && settingsWriteBlockedNow == nil }

    /// Why a config write may not leave right now; nil when it may. `syncHistory` never waits on the
    /// editor: a sync always wins, and a change caught by one is refused, not queued.
    var settingsWriteBlockedNow: String? {
        if appInBackground { return String(localized: "Not saved: the app went to the background. Try again with the app open.") }
        if phase == .syncing { return String(localized: "Not saved: a sync started. Try again when it finishes.") }
        if phase != .ready || !isLinkConnected { return String(localized: "Not saved: the strap isn't ready for changes right now.") }
        return nil
    }

    /// The reason the latest pre-read reply was not allowed to release its write.
    @ObservationIgnored private var settingsWriteBlockedReason: String?

    /// Reads the groups in full, with constraints. Read-only. A fresh read clears the last outcome.
    func readStrapSettings(groups: [UInt8]) {
        guard canReadStrapSettings, var editor = settingsEditor else { return }
        if broadcastDefersPersonRead(groups) { return }   // decision 121: after the app's own exchange
        if editor.changeInFlight == nil { settingsNotice = nil }
        do {
            let out = try editor.read(groups: groups, now: clock())
            settingsEditor = editor
            performSettings(out)
        } catch {
            settingsNotice = HelioSettingsNotice(groups: groups, text: Self.describe(error))
        }
    }

    /// One user edit of one setting: `from` is the value the screen showed. nil when the change
    /// went out to the strap (a fresh read first, then the write, then a re-read), else why not.
    @discardableResult
    func changeStrapSetting(_ setting: ZeppSetting, from: ZeppConfigValue, to: ZeppConfigValue) -> String? {
        guard canChangeStrapSettings, var editor = settingsEditor else {
            // Refused, not queued: the user tries again.
            let reason: String
            if appInBackground {
                reason = String(localized: "Settings can be changed with the app open.")
            } else if phase == .syncing {
                reason = String(localized: "Settings can be changed when the sync finishes.")
            } else {
                reason = String(localized: "The strap isn't ready for changes right now.")
            }
            settingsNotice = HelioSettingsNotice(setting: setting, text: reason)
            return reason
        }
        do {
            let out = try editor.change(.init(setting: setting, from: from, to: to), now: clock())
            settingsEditor = editor
            settingsNotice = HelioSettingsNotice(setting: setting, text: String(localized: "Saving to the strap…"))
            if setting == .heartRateBroadcast { broadcastPersonChanged(to: to) }   // decision 121k
            performSettings(out)
            return nil
        } catch {
            let reason = Self.describe(error)
            settingsNotice = HelioSettingsNotice(setting: setting, text: reason)
            return reason
        }
    }

    private func performSettings(_ out: ZeppSettingsEditor.Output) {
        // Decision 121: the app's own exchange persists its marker before its write leaves, and never
        // shows the person's notices (restored below).
        let ours = broadcast.exchange != nil
        let personNotice = settingsNotice
        if ours { broadcastWillSend(out, now: clock()) }
        send(out.messages)
        // §17.8 step 7: group, arg, old and new value and the ack status, logged on the device only
        // (settings, not health data, but personal: never `.public`).
        for event in out.events {
            switch event {
            case .read(let group):
                if group == ZeppConfig.healthGroup, let snapshot = settingsEditor?.snapshot {
                    // The recording warnings follow the strap's current values.
                    recordingWarnings = Self.recordingWarnings(ZeppHealthSettings(snapshot))
                }
                cacheSettingsForDisplay()
                helioLog.notice("helio: config group \(group, privacy: .public) read")
            case .readFailed(let group, let failure):
                settingsNotice = HelioSettingsNotice(groups: [group], text: String(localized: "Couldn't read the strap's settings."))
                helioLog.error("helio: config group \(group, privacy: .public) unreadable (\(String(describing: failure), privacy: .public))")
            case .changedOnStrap(let change, _):
                settingsNotice = HelioSettingsNotice(setting: change.setting,
                                                     text: String(localized: "This setting changed on the strap since you opened the screen. Nothing was saved; check it and try again."))
                helioLog.notice("helio: config \(change.setting.group, privacy: .public)/\(change.setting.argument, privacy: .public) changed on the strap; not written")
            case .refused(let change, let error):
                // `.busy` here is the write gate (no other change can be in flight): say why.
                let text = error == .busy
                    ? (settingsWriteBlockedReason ?? String(localized: "Not saved: the strap isn't ready for changes right now."))
                    : Self.describe(error) + String(localized: " Nothing was saved.")
                settingsNotice = HelioSettingsNotice(setting: change.setting, text: text)
                helioLog.notice("helio: config \(change.setting.group, privacy: .public)/\(change.setting.argument, privacy: .public) refused after the fresh read")
            case .writeAcknowledged(let change):
                helioLog.notice("helio: config \(change.setting.group, privacy: .public)/\(change.setting.argument, privacy: .public) \(String(describing: change.from), privacy: .private) → \(String(describing: change.to), privacy: .private): 06 01; reading back")
            case .writeNotAcknowledged(let change, let failure):
                helioLog.error("helio: config \(change.setting.group, privacy: .public)/\(change.setting.argument, privacy: .public) \(String(describing: change.from), privacy: .private) → \(String(describing: change.to), privacy: .private): \(String(describing: failure), privacy: .public); reading back, no retry")
            case .writeChecked(let check):
                if check.change.setting.group == ZeppConfig.healthGroup, let snapshot = settingsEditor?.snapshot {
                    recordingWarnings = Self.recordingWarnings(ZeppHealthSettings(snapshot))
                }
                cacheSettingsForDisplay()
                settingsNotice = HelioSettingsNotice(setting: check.change.setting, text: Self.notice(for: check))
                helioLog.notice("helio: config \(check.change.setting.group, privacy: .public)/\(check.change.setting.argument, privacy: .public) re-read: took the change \(check.tookChange, privacy: .public), group version changed \(check.groupVersionChanged, privacy: .public)")
            case .writeUnverified(let change, let failure, let readFailure):
                settingsNotice = HelioSettingsNotice(setting: change.setting, text: failure == nil
                    ? String(localized: "The strap confirmed the change, but the setting couldn't be read back. Reopen this screen to check.")
                    : String(localized: "The strap didn't confirm the change, and the setting couldn't be read back. Reopen this screen to check."))
                helioLog.error("helio: config \(change.setting.group, privacy: .public)/\(change.setting.argument, privacy: .public) unverified (\(String(describing: readFailure), privacy: .public))")
            }
        }
        if ours {
            settingsNotice = personNotice
            broadcastHandle(out.events, now: clock())
        }
    }

    /// Decision 121's seam: one editor input, its output performed. false when there is no editor or
    /// the input threw (nothing was sent).
    @discardableResult
    func driveSettingsEditor(_ body: (inout ZeppSettingsEditor) throws -> ZeppSettingsEditor.Output) -> Bool {
        guard var editor = settingsEditor else { return false }
        do {
            let out = try body(&editor)
            settingsEditor = editor
            performSettings(out)
            return true
        } catch {
            return false
        }
    }

    /// Whether the Measurement screen can turn ON every recording switch that reads off right now
    /// (review-240 N3, review-240b N-a): the Today card only points there when it can. That means the
    /// HEALTH group was read on this connection, a change may be written now (`canChangeStrapSettings`),
    /// and for each switch that reads off the strap both allows a change (`availability == .available`)
    /// and offers a value other than off, which is the same condition the row uses to enable its
    /// control. An empty or off-only allowed list can't turn anything on (§17.6).
    var canFixRecordingWarningsHere: Bool {
        guard canChangeStrapSettings, let editor = settingsEditor, editor.hasRead(group: ZeppConfig.healthGroup) else { return false }
        let snapshot = editor.snapshot
        let off = ZeppSetting.measurement.filter { setting in
            guard let value = snapshot.value(setting) else { return false }
            return value == .bool(false) || value == .byte(0)
        }
        return off.allSatisfy { setting in
            snapshot.availability(setting) == .available
                && snapshot.options(setting).contains { $0 != .bool(false) && $0 != .byte(0) }
        }
    }

    private func cacheSettingsForDisplay() {
        if let snapshot = settingsEditor?.snapshot { HelioSettingsDisplayCache.store(snapshot, strap: identityID, at: clock()) }
    }

    /// The outcome of a write, from the strap's re-read value (§17.4: only `06 01` with the new value
    /// on re-read counts as taken).
    static func notice(for check: ZeppSettingsEditor.WriteCheck) -> String {
        if check.readBack == nil { return String(localized: "The strap no longer reports this setting, so it's hidden until the strap reconnects.") }
        if check.groupVersionChanged { return String(localized: "The strap's settings changed version, so they're read-only until the strap reconnects.") }
        return check.tookChange
            ? String(localized: "Saved on the strap.")
            : String(localized: "The strap didn't take the change. Its current value is shown. Nothing was retried.")
    }

    // MARK: Plain-language errors

    static func describe(_ error: Error) -> String {
        switch error {
        case ZeppControlError.unsupported:
            return String(localized: "The strap didn't report support for this on this connection.")
        case ZeppFindDevice.Error.alreadyActive:
            return String(localized: "The strap is already vibrating.")
        case let error as ZeppAlarmEditor.Error:
            switch error {
            case .busy: return String(localized: "Another alarm change is still in progress.")
            case .listMalformedThisConnection: return String(localized: "The strap's alarm list couldn't be read on this connection.")
            case .listNotRead: return String(localized: "The alarm list hasn't been read yet.")
            case .listChangedOnStrap: return String(localized: "The strap's alarms changed. Review them and try again.")
            case .timeNotSet: return String(localized: "The strap's clock wasn't confirmed on this connection, so alarms can't be edited.")
            case .noFreeSlot: return String(localized: "The strap already has 10 alarms.")
            case .slotEmpty: return String(localized: "That alarm is no longer on the strap.")
            case .smartWakeNotOffered: return String(localized: "Smart wake can't be changed in this version.")
            case .invalidAlarm: return String(localized: "That time isn't valid.")
            }
        case let error as ZeppSettingsEditor.Error:
            switch error {
            case .busy: return String(localized: "Another change is still being saved.")
            case .groupNotOffered: return String(localized: "The strap didn't offer these settings on this connection.")
            case .notRead: return String(localized: "The strap's settings haven't been read on this connection.")
            case .notReported: return String(localized: "The strap didn't report this setting.")
            case .readOnly: return String(localized: "The strap's version of these settings isn't one OpenCircuit knows, so they're read-only.")
            case .unchanged: return String(localized: "That's already the strap's setting.")
            case .valueNotAllowed: return String(localized: "The strap doesn't allow that value.")
            case .prerequisiteOff(_, let needs): return HelioSettingsCopy.needs(needs)
            }
        default:
            return String(localized: "That didn't work.")
        }
    }
}

// MARK: - Failure words for the sync line

extension ZeppRoundFailure {
    /// A short machine word for the diagnostics sync line; the full description is os_log only.
    var logWord: String {   // i18n: machine (the activity log line)
        switch self {
        case .startRefused: return "refused"
        case .malformedStartReply: return "badstart"
        case .announcedLengthTooLarge: return "toolong"
        case .tooManyRecords: return "toomany"
        case .packetCounterGap: return "ctrgap"
        case .dataOverflow: return "overflow"
        case .lengthMismatch: return "lenmiss"
        case .transferFailed: return "xferfail"
        case .malformedTransferDone: return "baddone"
        case .crcMismatch: return "crc"
        case .parseFailed: return "parse"
        case .aborted: return "aborted"
        }
    }
}

extension ZeppWorkoutWalk.Failure {
    /// As `ZeppRoundFailure.logWord`, for the walk's rounds (§22).
    var logWord: String {   // i18n: machine (the activity log line)
        switch self {
        case .round(let failure): return failure.logWord
        case .noCRC: return "nocrc"
        case .parse: return "parse"
        case .detailStartMismatch: return "startmiss"
        case .emptyDetail: return "nodetail"
        }
    }
}
