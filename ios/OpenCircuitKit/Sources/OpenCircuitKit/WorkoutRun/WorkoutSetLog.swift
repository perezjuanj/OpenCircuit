// The set log (#504, decision 132k): one versioned JSON file, `WorkoutSetLogs.json`, in the style of
// `SavedWorkoutFile`. An actor, written atomically, readable after first unlock. An unreadable file is
// kept aside and never overwritten; a file from a newer version is read but never written over. Every
// write re-reads the file under a lock, so two writers (two file objects, two processes) never lose each
// other's sets. The newest 1,000 entries are kept.
//
// An entry is one run of a saved workout over one recorded workout, linked by the device and the
// workout's start date. It is written after every set, skip and undo, so a kill between any two actions
// loses at most the action in flight, and a crash never shows a set that wasn't logged. Sets, reps and
// weights stay here: nothing of this goes to Apple Health.

import Foundation

public struct WorkoutSetLogEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var device: WorkoutRunDevice
    /// The recorded workout's start, as its recorder holds it.
    public var workoutStart: Date
    public var savedWorkoutId: UUID
    public var savedWorkoutName: String
    /// The rows as planned when the run started.
    public var planned: [WorkoutItem]
    public var sets: [WorkoutLoggedSet]
    /// Rows the person skipped (their other sets left undone).
    public var skipped: [UUID]
    /// nil while the workout may still be running; set by any end of it.
    public var closedAt: Date?
    public var updatedAt: Date

    public init(id: UUID = UUID(), device: WorkoutRunDevice, workoutStart: Date, savedWorkoutId: UUID,
                savedWorkoutName: String, planned: [WorkoutItem], sets: [WorkoutLoggedSet] = [],
                skipped: [UUID] = [], closedAt: Date? = nil, updatedAt: Date) {
        self.id = id
        self.device = device
        self.workoutStart = workoutStart
        self.savedWorkoutId = savedWorkoutId
        self.savedWorkoutName = savedWorkoutName
        self.planned = planned
        self.sets = sets
        self.skipped = skipped
        self.closedAt = closedAt
        self.updatedAt = updatedAt
    }

    public var isOpen: Bool { closedAt == nil }

    /// Within a second of `start`, on `device`: the history's match rule (132m).
    public func matches(device: WorkoutRunDevice, start: Date) -> Bool {
        self.device == device && abs(workoutStart.timeIntervalSince(start)) <= WorkoutSetLogs.matchTolerance
    }

    /// The time of its last set, or the workout's start when none was logged.
    public var lastActivity: Date { sets.map(\.at).max() ?? workoutStart }

    /// The run's sets and skips, as of `at`: what is written after every set, skip and undo.
    public mutating func record(_ run: WorkoutRun, at: Date) {
        sets = run.logged
        skipped = run.rows.map(\.id).filter { run.skipped.contains($0) }
        updatedAt = at
    }
}

public enum WorkoutSetLogs {
    public static let fileName = "WorkoutSetLogs.json"
    public static let currentVersion = 1
    public static let cap = 1000
    public static let matchTolerance: TimeInterval = 1

    struct File: Codable {
        var version: Int
        var entries: [WorkoutSetLogEntry]
    }

    private struct VersionOnly: Decodable { var version: Int }

    public enum Decoded: Equatable, Sendable {
        case entries([WorkoutSetLogEntry])
        case newer(version: Int, entries: [WorkoutSetLogEntry])
        case unreadable
    }

    public static func encode(_ entries: [WorkoutSetLogEntry]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(File(version: currentVersion, entries: entries))
    }

    public static func decode(_ data: Data) -> Decoded {
        let decoder = JSONDecoder()
        guard let version = try? decoder.decode(VersionOnly.self, from: data).version else { return .unreadable }
        let entries = try? decoder.decode(File.self, from: data).entries
        if version > currentVersion { return .newer(version: version, entries: entries ?? []) }
        guard let entries else { return .unreadable }
        return .entries(entries)
    }

    /// The newest `cap` entries by workout start.
    static func trimmed(_ entries: [WorkoutSetLogEntry]) -> [WorkoutSetLogEntry] {
        guard entries.count > cap else { return entries }
        return Array(entries.sorted { $0.workoutStart > $1.workoutStart }.prefix(cap))
    }

    // MARK: Reading the history

    /// The last logged weight per exercise: from the newest workout that logged one, its last set
    /// tapped (the order logged, not the times, which a clock change can tie or reverse; 132q-3). Sets
    /// logged without a weight don't count.
    public static func lastWeights(_ entries: [WorkoutSetLogEntry], excluding: UUID? = nil) -> [String: WorkoutWeight] {
        var weights: [String: WorkoutWeight] = [:]
        for entry in entries.sorted(by: { $0.workoutStart < $1.workoutStart }) where entry.id != excluding {
            for set in entry.sets {
                if let weight = set.weight { weights[set.exerciseId] = weight }
            }
        }
        return weights
    }

    /// "Last time": the same set number in the newest other entry that logged this exercise, else that
    /// entry's last set of it.
    public static func lastTime(_ exerciseId: String, setNumber: Int, in entries: [WorkoutSetLogEntry],
                                excluding: UUID?) -> WorkoutLoggedSet? {
        let previous = entries.filter { $0.id != excluding && $0.sets.contains { $0.exerciseId == exerciseId } }
            .max { $0.lastActivity < $1.lastActivity }
        guard let sets = previous?.sets.filter({ $0.exerciseId == exerciseId }), !sets.isEmpty else { return nil }
        return sets.first { $0.setNumber == setNumber } ?? sets.last
    }

    /// When each saved workout was last done: its newest entry with a logged set.
    public static func lastDone(_ entries: [WorkoutSetLogEntry]) -> [UUID: Date] {
        var out: [UUID: Date] = [:]
        for entry in entries where !entry.sets.isEmpty {
            out[entry.savedWorkoutId] = max(out[entry.savedWorkoutId] ?? .distantPast, entry.workoutStart)
        }
        return out
    }

    /// 132n: the saved workout's rows with the weight of their last logged set (by row id, the last one
    /// tapped). A row whose
    /// last set had no weight is left as it was; reps, sets and rest stay as planned. nil = nothing changes.
    /// A row with per-set weights takes each logged set's weight into its own entry and is never
    /// flattened to one number; its flat weight mirrors the last stated set (135d).
    public static func carryWeights(_ entry: WorkoutSetLogEntry, into workout: SavedWorkout) -> SavedWorkout? {
        var out = workout
        var changed = false
        for (i, item) in out.items.enumerated() {
            if var perSet = item.perSetWeights {
                // The last set TAPPED per set number (132q-3).
                var rowChanged = false
                for set in entry.sets where set.rowId == item.id {
                    guard let weight = set.weight, set.setNumber >= 1 else { continue }
                    if set.setNumber > perSet.count {
                        perSet += Array(repeating: nil, count: set.setNumber - perSet.count)
                    }
                    if perSet[set.setNumber - 1] != weight {
                        perSet[set.setNumber - 1] = weight
                        rowChanged = true
                    }
                }
                guard rowChanged else { continue }
                out.items[i].perSetWeights = perSet
                out.items[i].weight = perSet.compactMap { $0 }.last ?? item.weight
                changed = true
                continue
            }
            // The last set TAPPED (132q-3): the order logged, whatever the times say.
            guard let last = entry.sets.last(where: { $0.rowId == item.id }),
                  let weight = last.weight, weight != item.weight else { continue }
            out.items[i].weight = weight
            // A real weight logged on a stated-bodyweight row replaces the statement (review M5):
            // otherwise the flag would make the run ignore this weight next time.
            if item.bodyweight == true, weight.kg > 0 {
                out.items[i].bodyweight = nil
            }
            changed = true
        }
        return changed ? out : nil
    }

    /// One exercise's line in the summary (132m).
    public struct RowResult: Equatable, Sendable {
        public enum Status: Equatable, Sendable { case done, partly, skipped }
        public let row: WorkoutItem
        public let sets: [WorkoutLoggedSet]
        public let status: Status
    }

    /// Each planned row with its sets: done, partly done, or skipped (none logged).
    public static func results(_ entry: WorkoutSetLogEntry) -> [RowResult] {
        entry.planned.map { row in
            let sets = entry.sets.filter { $0.rowId == row.id }.sorted { $0.setNumber < $1.setNumber }
            let status: RowResult.Status = sets.isEmpty ? .skipped : (sets.count >= row.sets ? .done : .partly)
            return RowResult(row: row, sets: sets, status: status)
        }
    }
}

/// The file on disk.
public actor WorkoutSetLogFile {
    public enum State: Equatable, Sendable {
        case ok
        case recoveredUnreadable(keptAside: URL)
        case newerVersion(Int)
        /// An unreadable file couldn't be kept aside: nothing is written over it. The next read that
        /// finds the problem gone clears this.
        case unwritable
    }

    public enum WriteError: Error, Equatable {
        case readOnlyNewerVersion
        /// The file can't be read and couldn't be kept aside, so it is not written over.
        case unreadableNotKeptAside
    }

    public let url: URL
    public private(set) var state: State = .ok
    private var entries: [WorkoutSetLogEntry] = []
    private var loaded = false
    private let now: @Sendable () -> Date

    public init(url: URL, now: @escaping @Sendable () -> Date = Date.init) {
        self.url = url
        self.now = now
    }

    /// Every entry, newest workout first. Reads the file.
    public func load() -> [WorkoutSetLogEntry] {
        withLock { read() }
        return sorted()
    }

    private func sorted() -> [WorkoutSetLogEntry] { entries.sorted { $0.workoutStart > $1.workoutStart } }

    /// Reads the file into `entries`. Called under the lock.
    private func read() {
        loaded = true
        // A keep-aside that failed last time is tried again: this read decides (review S3).
        if state == .unwritable { state = .ok }
        guard FileManager.default.fileExists(atPath: url.path) else { entries = []; return }
        guard let data = try? Data(contentsOf: url) else { keepAside(); return }
        switch WorkoutSetLogs.decode(data) {
        case .entries(let list): entries = list
        case .newer(let version, let list): entries = list; state = .newerVersion(version)
        case .unreadable: keepAside()
        }
    }

    private func keepAside() {
        entries = []
        let stamp = Int(now().timeIntervalSince1970)
        let dir = url.deletingLastPathComponent()
        var aside = dir.appendingPathComponent("WorkoutSetLogs.unreadable-\(stamp).json")
        if FileManager.default.fileExists(atPath: aside.path) {
            aside = dir.appendingPathComponent("WorkoutSetLogs.unreadable-\(stamp)-\(UUID().uuidString).json")
        }
        do {
            try FileManager.default.moveItem(at: url, to: aside)
            state = .recoveredUnreadable(keptAside: aside)
        } catch {
            state = .unwritable
        }
    }

    /// Re-reads the file under the lock, applies `change` to what is on disk now, and writes it back.
    private func mutate(_ change: (inout [WorkoutSetLogEntry]) -> Void) throws -> [WorkoutSetLogEntry] {
        var failure: Error?
        withLock {
            read()
            if case .newerVersion = state { failure = WriteError.readOnlyNewerVersion; return }
            if state == .unwritable { failure = WriteError.unreadableNotKeptAside; return }
            var next = entries
            change(&next)
            next = WorkoutSetLogs.trimmed(next)
            do {
                try write(next)
                entries = next
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        return sorted()
    }

    /// Adds or replaces `entry` (by id).
    @discardableResult
    public func upsert(_ entry: WorkoutSetLogEntry) throws -> [WorkoutSetLogEntry] {
        try mutate { list in
            if let i = list.firstIndex(where: { $0.id == entry.id }) { list[i] = entry } else { list.append(entry) }
        }
    }

    /// Closes the open entries for that workout at `at`.
    @discardableResult
    public func close(device: WorkoutRunDevice, start: Date, at: Date) throws -> [WorkoutSetLogEntry] {
        try mutate { list in
            for i in list.indices where list[i].isOpen && list[i].matches(device: device, start: start) {
                list[i].closedAt = at
                list[i].updatedAt = at
            }
        }
    }

    /// Closes every open entry not in `keepOpen` at its last set (132l: its workout is gone).
    @discardableResult
    public func closeOrphans(keepOpen: [(WorkoutRunDevice, Date)]) throws -> [WorkoutSetLogEntry] {
        try mutate { list in
            for i in list.indices where list[i].isOpen {
                let entry = list[i]
                guard !keepOpen.contains(where: { entry.matches(device: $0.0, start: $0.1) }) else { continue }
                list[i].closedAt = entry.lastActivity
                list[i].updatedAt = entry.lastActivity
            }
        }
    }

    /// Deletes the entries for that workout (a deleted or discarded workout).
    @discardableResult
    public func delete(device: WorkoutRunDevice, start: Date) throws -> [WorkoutSetLogEntry] {
        try mutate { list in list.removeAll { $0.matches(device: device, start: start) } }
    }

    private func write(_ list: [WorkoutSetLogEntry]) throws {
        let data = try WorkoutSetLogs.encode(list)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    /// An advisory lock on a file beside the log, held for one read-change-write: two file objects (or
    /// two processes) on the same URL take turns instead of writing over each other.
    private func withLock(_ body: () -> Void) {
        let lockURL = url.appendingPathExtension("lock")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return body() }
        defer { Darwin.close(fd) }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }
        body()
    }

    /// The file for "Export health data", read without the actor (the export is synchronous). An
    /// unreadable file exports nothing and is never touched.
    public nonisolated static func readForExport(url: URL) -> [WorkoutSetLogEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        switch WorkoutSetLogs.decode(data) {
        case .entries(let list), .newer(_, let list): return list
        case .unreadable: return []
        }
    }
}
