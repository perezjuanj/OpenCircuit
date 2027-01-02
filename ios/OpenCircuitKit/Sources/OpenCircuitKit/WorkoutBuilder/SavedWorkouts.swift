// Saved workouts (#504, decision 131l): one versioned Codable JSON file in Application Support, in the
// style of `StrainHistoryStore`. Written atomically, off the main actor, readable after first unlock.
// An unreadable file is never overwritten: it is moved aside and the list starts empty, and the
// screen says so. A file from a newer version is read as far as possible and never written over.
// Rows whose exercise id a later bank lacks are kept as they are (their saved name shows).
// No SwiftData model, no Apple Health read or write.

import Foundation

public struct SavedWorkout: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    /// Last saved: the rotation reads this (decision 131h).
    public var savedAt: Date
    /// The buttons it was built from; nil for a workout started from scratch.
    public var request: WorkoutRequest?
    public var items: [WorkoutItem]

    public init(id: UUID = UUID(), name: String, createdAt: Date, savedAt: Date, request: WorkoutRequest?,
                items: [WorkoutItem]) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.savedAt = savedAt
        self.request = request
        self.items = items
    }
}

public enum SavedWorkouts {
    public static let fileName = "SavedWorkouts.json"
    /// The file format's version. Bump it whenever a new gear, body area, focus or effort value is
    /// added: an older app reading a saved workout with a value it doesn't know finds the whole file
    /// unreadable and keeps it aside, while a newer version number makes it read-only instead.
    /// Version 2 (decision 135c): rows with per-set weights, per-set reps or a stated bodyweight.
    /// `encode` writes 2 only when such a row exists, because an older build decodes the new keys
    /// silently and its next save would flatten them without a word; version 2 makes it read-only
    /// instead. Files without such rows stay version 1, so older builds keep full use of them.
    public static let currentVersion = 2
    public static let cap = 200
    public static let nameLimit = 60

    struct File: Codable {
        var version: Int
        var workouts: [SavedWorkout]
    }

    private struct VersionOnly: Decodable { var version: Int }

    public enum Decoded: Equatable, Sendable {
        case workouts([SavedWorkout])
        /// Written by a newer app: what could be read, and it must not be written over.
        case newer(version: Int, workouts: [SavedWorkout])
        case unreadable
    }

    /// The lowest version whose build can read `workouts` without losing data (135c).
    static func version(for workouts: [SavedWorkout]) -> Int {
        let usesPerSet = workouts.contains { workout in
            workout.items.contains { $0.perSetWeights != nil || $0.perSetReps != nil || $0.bodyweight != nil }
        }
        return usesPerSet ? 2 : 1
    }

    public static func encode(_ workouts: [SavedWorkout]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(File(version: version(for: workouts), workouts: workouts))
    }

    public static func decode(_ data: Data) -> Decoded {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let version = try? decoder.decode(VersionOnly.self, from: data).version else { return .unreadable }
        let workouts = try? decoder.decode(File.self, from: data).workouts
        if version > currentVersion { return .newer(version: version, workouts: workouts ?? []) }
        guard let workouts else { return .unreadable }
        return .workouts(workouts)
    }

    /// The last saved weight per exercise, newest workout first (decision 131k).
    public static func lastWeights(_ workouts: [SavedWorkout]) -> [String: WorkoutWeight] {
        var out: [String: WorkoutWeight] = [:]
        for w in workouts.sorted(by: { $0.savedAt > $1.savedAt }) {
            for item in w.items {
                if out[item.exerciseId] == nil, let weight = item.weight { out[item.exerciseId] = weight }
            }
        }
        return out
    }

    /// `base`, or `base 2`, `base 3` … : the first not already taken (case-insensitive).
    public static func uniqueName(_ base: String, taken: [String]) -> String {
        let trimmed = String(base.trimmingCharacters(in: .whitespacesAndNewlines).prefix(nameLimit))
        let used = Set(taken.map { $0.lowercased() })
        if !used.contains(trimmed.lowercased()) { return trimmed }
        var n = 2
        while used.contains("\(trimmed) \(n)".lowercased()) { n += 1 }
        return "\(trimmed) \(n)"
    }
}

/// The file on disk. An actor, so saves run off the main actor one at a time and two saves at once
/// never lose either.
public actor SavedWorkoutFile {
    public enum State: Equatable, Sendable {
        case ok
        /// The file couldn't be read; it was moved to `keptAside` and the list started empty.
        case recoveredUnreadable(keptAside: URL)
        /// Written by a newer version: shown, but never written over.
        case newerVersion(Int)
    }

    public enum SaveError: Error, Equatable {
        case readOnlyNewerVersion
        case full
    }

    public let url: URL
    private var workouts: [SavedWorkout] = []
    private var loaded = false
    public private(set) var state: State = .ok
    private let now: @Sendable () -> Date

    public init(url: URL, now: @escaping @Sendable () -> Date = Date.init) {
        self.url = url
        self.now = now
    }

    /// The saved workouts, newest saved first. Reads the file once.
    public func load() -> [SavedWorkout] {
        if !loaded { read() }
        return sorted()
    }

    private func sorted() -> [SavedWorkout] { workouts.sorted { $0.savedAt > $1.savedAt } }

    private func read() {
        loaded = true
        guard FileManager.default.fileExists(atPath: url.path) else { workouts = []; return }
        guard let data = try? Data(contentsOf: url) else { keepAside(); return }
        switch SavedWorkouts.decode(data) {
        case .workouts(let list): workouts = list
        case .newer(let version, let list): workouts = list; state = .newerVersion(version)
        case .unreadable: keepAside()
        }
    }

    private func keepAside() {
        workouts = []
        let stamp = Int(now().timeIntervalSince1970)
        let dir = url.deletingLastPathComponent()
        var aside = dir.appendingPathComponent("SavedWorkouts.unreadable-\(stamp).json")
        // Never replace an earlier kept-aside file: a second one in the same second gets a unique name.
        if FileManager.default.fileExists(atPath: aside.path) {
            aside = dir.appendingPathComponent("SavedWorkouts.unreadable-\(stamp)-\(UUID().uuidString).json")
        }
        do {
            try FileManager.default.moveItem(at: url, to: aside)
            state = .recoveredUnreadable(keptAside: aside)
        } catch {
            // Couldn't move it: treat as newer so nothing is ever written over it.
            state = .newerVersion(Int.max)
        }
    }

    /// Adds or replaces `workout` (by id) and writes the file. Returns the new list.
    @discardableResult
    public func upsert(_ workout: SavedWorkout) throws -> [SavedWorkout] {
        if !loaded { read() }
        if case .newerVersion = state { throw SaveError.readOnlyNewerVersion }
        var next = workouts
        if let i = next.firstIndex(where: { $0.id == workout.id }) {
            next[i] = workout
        } else {
            guard next.count < SavedWorkouts.cap else { throw SaveError.full }
            next.append(workout)
        }
        try write(next)
        workouts = next
        return sorted()
    }

    @discardableResult
    public func delete(_ id: UUID) throws -> [SavedWorkout] {
        if !loaded { read() }
        if case .newerVersion = state { throw SaveError.readOnlyNewerVersion }
        let next = workouts.filter { $0.id != id }
        try write(next)
        workouts = next
        return sorted()
    }

    private func write(_ list: [SavedWorkout]) throws {
        let data = try SavedWorkouts.encode(list)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }
}
