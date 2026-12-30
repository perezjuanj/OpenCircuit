// The text box of the workout builder (#504, decision 131j). Apple's on-device model turns a typed
// message into the builder's buttons, nothing else: no exercise names, no numbers of its own, no advice.
// The model itself lives in the app (Foundation Models, iOS 26); this is the model-free glue around it,
// so the rules are tested with a stub: the prefix, the 200-character cap, "not stated" keeping the
// current value, minutes clamped to the buttons, one retry with a fresh session, and a 15 s timeout.
//
// The message, the reply and any error are never logged, stored or put in diagnostics.

import Foundation

/// What the model read from a message. nil (or empty for a list) = not stated.
public struct WorkoutRequestReading: Equatable, Sendable {
    public var minutes: Int?
    /// nil = not stated. The empty set = "no equipment" was stated.
    public var gear: Set<Gear>?
    public var focus: WorkoutFocus?
    /// nil, empty or every area = not stated.
    public var skipped: Set<BodyArea>?
    public var effort: WorkoutEffort?

    public init(minutes: Int? = nil, gear: Set<Gear>? = nil, focus: WorkoutFocus? = nil,
                skipped: Set<BodyArea>? = nil, effort: WorkoutEffort? = nil) {
        self.minutes = minutes
        self.gear = gear
        self.focus = focus
        self.skipped = skipped
        self.effort = effort
    }

    /// `current` with every stated field replaced. Not stated keeps the current value; minutes are
    /// clamped to 15...90 on the 5-minute grid.
    public func applied(to current: WorkoutRequest) -> WorkoutRequest {
        var out = current
        if let minutes, minutes > 0 { out.minutes = WorkoutRequest.clampMinutes(minutes) }
        if let gear { out.gear = gear }
        if let focus { out.focus = focus }
        // Every area at once is a misreading ("I'm wiped, something light" came back so), never a wish.
        if let skipped, !skipped.isEmpty, skipped.count < BodyArea.allCases.count { out.skipped = skipped }
        if let effort { out.effort = effort }
        return out
    }

    /// Which fields were stated, for "set effort" bookkeeping in the screen.
    public var statesEffort: Bool { effort != nil }
}

extension WorkoutRequest {
    /// One of the five options, for "which ones did the person choose".
    public enum Field: CaseIterable, Hashable, Sendable {
        case minutes, gear, focus, skipped, effort
    }

    /// The options whose value differs between this request and `other`.
    public func changedFields(to other: WorkoutRequest) -> Set<Field> {
        var out: Set<Field> = []
        if minutes != other.minutes { out.insert(.minutes) }
        if gear != other.gear { out.insert(.gear) }
        if focus != other.focus { out.insert(.focus) }
        if skipped != other.skipped { out.insert(.skipped) }
        if effort != other.effort { out.insert(.effort) }
        return out
    }

    /// This request with `fields` taken from `theirs`: the options the person chose stay as they set
    /// them, even when a choice was changed and then changed back to where it was.
    public func keeping(_ fields: Set<Field>, from theirs: WorkoutRequest) -> WorkoutRequest {
        var out = self
        if fields.contains(.minutes) { out.minutes = theirs.minutes }
        if fields.contains(.gear) { out.gear = theirs.gear }
        if fields.contains(.focus) { out.focus = theirs.focus }
        if fields.contains(.skipped) { out.skipped = theirs.skipped }
        if fields.contains(.effort) { out.effort = theirs.effort }
        return out
    }

    /// This request, except that whatever the person changed while a message was being read
    /// (`asked` became `current`) stays as they set it: their later choice wins over a late answer.
    /// Compares end states only; a caller that saw each choice uses `keeping(_:from:)`.
    public func keeping(changesFrom asked: WorkoutRequest, to current: WorkoutRequest) -> WorkoutRequest {
        keeping(asked.changedFields(to: current), from: current)
    }
}

/// One attempt at reading a message. The app's Foundation Models reader opens a fresh session per call.
public protocol WorkoutRequestReader: Sendable {
    func read(prompt: String) async throws -> WorkoutRequestReading
}

public enum WorkoutRequestReadingGlue {
    /// Bare gym messages were refused by the system's safety filter 5 times in 10; labelled ones 0 in
    /// 10 (spike, 2026-12-29). Pinned by a test.
    public static let prefix = "Workout request from a gym app user: " // i18n: machine
    public static let maxCharacters = 200
    public static let timeout: Duration = .seconds(15)
    /// One retry, with a fresh session.
    public static let attempts = 2

    /// Instructions for the session. The model fills a form; it never advises. Short on purpose: the
    /// first wording (which named pain and advice) was refused by the system's safety filter on 6 of 20
    /// ordinary gym messages and filled all eight skipped areas on 4 more; this one: 0 refusals, skipped
    /// areas right on 18 of the same 20 (real-model probe, 2026-12-29).
    // i18n: machine (model instructions stay English, like TodayBrief, 99d)
    public static let instructions = """
    Extract workout preferences from the person's message. Never guess: if something is not mentioned, \
    use the not-stated value. Naming a muscle or body part to TRAIN (legs, hamstrings, chest, back, \
    arms) is never a reason to list a body area to skip. List a body area to skip only when the \
    message says to avoid it, protect it, or that it hurts. When the message names both a broad area \
    (upper body, lower body) and a narrower push/pull/core word inside it (push, press, pull, row, \
    core), use the narrower one: it is the real ask, the broad word is just what it's part of.
    """

    /// The text a person may type: at most 200 characters.
    public static func capped(_ message: String) -> String { String(message.prefix(maxCharacters)) }

    /// The prompt for `message`: the prefix, then the capped message.
    public static func prompt(for message: String) -> String {
        prefix + capped(message).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public enum Failure: Error, Equatable, Sendable {
        case empty
        /// Refused, failed, timed out or unsupported: the screen shows one line and the buttons stay.
        case couldNotRead
    }

    /// Reads `message`, at most two attempts within one 15 s budget.
    public static func read(_ message: String, with reader: some WorkoutRequestReader,
                            timeout: Duration = timeout) async -> Result<WorkoutRequestReading, Failure> {
        let text = capped(message).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(.empty) }
        let prompt = prefix + text
        let gate = OnceGate<WorkoutRequestReading?>()
        let outcome: WorkoutRequestReading? = await withCheckedContinuation { continuation in
            gate.arm(continuation)
            let work = Task {
                for _ in 0..<attempts {
                    if Task.isCancelled { break }
                    // Never logged: the error can quote the message.
                    if let reading = try? await reader.read(prompt: prompt) { gate.finish(reading); return }
                }
                gate.finish(nil)
            }
            Task {
                try? await Task.sleep(for: timeout)
                work.cancel()
                gate.finish(nil)
            }
        }
        guard let outcome else { return .failure(.couldNotRead) }
        return .success(outcome)
    }
}

/// Resumes a continuation once: the first of the reply and the timeout wins, so a reader that ignores
/// cancellation can't hold the screen past the timeout.
private final class OnceGate<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var pending: Value?
    private var done = false

    func arm(_ continuation: CheckedContinuation<Value, Never>) {
        lock.lock(); defer { lock.unlock() }
        if done, let pending { continuation.resume(returning: pending); self.pending = nil; return }
        self.continuation = continuation
    }

    func finish(_ value: Value) {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return }
        done = true
        if let continuation { continuation.resume(returning: value); self.continuation = nil } else { pending = value }
    }
}
