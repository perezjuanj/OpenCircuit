import CryptoKit
import Foundation

// Decision 128: the app keeps what iOS tells it about its own crashes and background exits, so a
// diagnostics export can carry them. This is instrumentation: it fixes no crash.
//
// Everything in this file works on plain values. `CrashEvidenceCapture` (the MetricKit subscriber) is
// the only code that touches an `MX…` object, and it turns each one into the values below.

// MARK: - Plain values (what the MetricKit adapter hands over)

/// One crash diagnostic as plain values (decision 128b). There is deliberately no field for an
/// Objective-C exception's message, format string or arguments: the composed message can carry a
/// person's data, so only the exception's name and class come across. No virtual memory region text.
struct CrashReportValues: Equatable, Sendable {
    /// Its position in its diagnostic payload: two identical crashes in one payload are two crashes.
    var ordinal: Int
    var windowStart: Date
    var windowEnd: Date
    /// The version and build that CRASHED, from the diagnostic. Never the running build.
    var appVersion: String?
    var appBuild: String?
    var osVersion: String?
    var exceptionType: Int?
    var exceptionCode: UInt64?
    var signal: Int?
    var terminationReason: String?
    var objcExceptionName: String?
    var objcExceptionClass: String?
    /// `MXCallStackTree.JSONRepresentation()`, parsed by `CallStackTreeParser`.
    var callStackJSON: Data?
}

/// Why iOS ended the app, as `MXAppExitMetric` counts it (decision 128c).
enum ExitReason: String, Codable, CaseIterable, Sendable {
    case memoryLimit, memoryPressure, cpuLimit, watchdog, suspendedWithLockedFile, backgroundTaskTimeout
    case badAccess, abnormal, illegalInstruction, normal
}

/// One metric payload's exit counts as plain values (decision 128c).
struct ExitReportValues: Equatable, Sendable {
    var windowStart: Date
    var windowEnd: Date
    var appVersion: String?
    var appBuild: String?
    var includesMultipleVersions: Bool
    var background: [ExitReason: Int]
    var foreground: [ExitReason: Int]
}

// MARK: - What the file holds

struct StoredFrame: Codable, Equatable, Sendable {
    var binary: String?
    var uuid: String?
    var offset: UInt64?
    /// The frame's address in the crashed process (decision 128m): randomised at every launch, not a
    /// person's data. With the offset it gives the load address, to check what the offset means.
    var address: UInt64?
}

struct StoredThread: Codable, Equatable, Sendable {
    /// `threadAttributed` in iOS's call stack tree: the thread the crash is attributed to.
    var crashed: Bool
    var frames: [StoredFrame]
    var framesNotKept: Int
}

struct StoredCrash: Codable, Equatable, Sendable {
    var key: String
    /// Its position in its payload: the order iOS gave, and the tie-break between crashes of one window.
    var ordinal: Int
    var receivedAt: Date
    var windowStart: Date
    var windowEnd: Date
    var appVersion: String?
    var appBuild: String?
    var osVersion: String?
    var exceptionType: Int?
    /// Hex text, so a 64-bit code survives JSON exactly.
    var exceptionCode: String?
    var signal: Int?
    var terminationReason: String?
    var objcExceptionName: String?
    var objcExceptionClass: String?
    var threads: [StoredThread]
    var threadsNotKept: Int
    /// False when iOS's call stack JSON was missing or broke off; the frames read before the break are kept.
    var stackComplete: Bool
}

struct ExitCount: Codable, Equatable, Sendable {
    var reason: ExitReason
    var count: Int
}

struct StoredExitRow: Codable, Equatable, Sendable {
    var key: String
    var receivedAt: Date
    var windowStart: Date
    var windowEnd: Date
    var appVersion: String?
    var appBuild: String?
    var includesMultipleVersions: Bool
    /// Non-zero counts only, in `ExitReason.allCases` order.
    var background: [ExitCount]
    var foreground: [ExitCount]
}

/// A payload already taken (decision 128k): one key per PAYLOAD, not per crash, so a re-delivery
/// (`pastDiagnosticPayloads` / `pastPayloads` at every launch) changes nothing however many crashes it
/// holds, even after some of them left the file through a cap.
struct SeenPayload: Codable, Equatable, Sendable {
    var key: String
    var windowEnd: Date
}

struct CrashEvidence: Codable, Equatable, Sendable {
    var version = 1
    var crashes: [StoredCrash] = []
    var exits: [StoredExitRow] = []
    var seen: [SeenPayload] = []
}

// MARK: - The store

/// One JSON file of its own in Application Support (decision 128d): readable after the first unlock,
/// written atomically, bounded. Not `UserDefaults` (stacks are large) and not SwiftData.
///
/// Kept by `SyncStateReset`: it is evidence of what happened, and it decides nothing about when a sync
/// runs.
final class CrashEvidenceStore: @unchecked Sendable {
    static let crashLimit = 10
    static let exitRowLimit = 14
    static let retention: TimeInterval = 30 * 24 * 3600
    /// The whole file. A crash holds at most `CallStackTreeParser.threadLimit` threads of
    /// `framesPerThread` frames (~50 KB), and a taken payload's key about 60 bytes: ten crashes and
    /// `seenLimit` keys fit inside.
    static let defaultSizeCap = 1024 * 1024
    /// Taken payloads remembered, at most, within the 30 days. Only more distinct payloads than this in
    /// 30 days could let one be taken again; its crashes would still never be stored twice (128k).
    static let seenLimit = 4096

    static let shared = CrashEvidenceStore()

    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("crash-and-exit-reports.v1.json")
    }

    let fileURL: URL
    let sizeCap: Int
    private let now: @Sendable () -> Date
    private let lock = NSLock()

    init(fileURL: URL = CrashEvidenceStore.defaultURL, sizeCap: Int = CrashEvidenceStore.defaultSizeCap,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.fileURL = fileURL
        self.sizeCap = sizeCap
        self.now = now
    }

    private enum Read {
        case missing
        case corrupt
        /// The file exists but can't be read (before the first unlock): nothing may overwrite it.
        case unreadable
        case evidence(CrashEvidence)
    }

    private func read() -> Read {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .missing }
        guard let data = try? Data(contentsOf: fileURL) else { return .unreadable }
        guard data.count <= sizeCap * 4,
              let evidence = try? Self.decoder.decode(CrashEvidence.self, from: data) else { return .corrupt }
        return .evidence(evidence)
    }

    /// What the file holds. A missing, corrupt or unreadable file reads as empty; this never throws.
    func load() -> CrashEvidence {
        lock.lock()
        defer { lock.unlock() }
        if case .evidence(let evidence) = read() { return evidence }
        return CrashEvidence()
    }

    /// One diagnostic payload's crashes (the convenience for a single payload).
    func ingest(crashes: [CrashReportValues], exits: [ExitReportValues]) {
        ingest(crashPayloads: crashes.isEmpty ? [] : [crashes], exits: exits)
    }

    /// Take what iOS delivered: each inner array is one diagnostic payload's crashes, each exit row one
    /// metric payload. A payload already taken is skipped whole, a crash or row already stored is never
    /// stored again, then the caps and the 30-day expiry are applied, and the file is written only when
    /// something changed. An identical re-delivery therefore leaves the file byte-identical (128k).
    func ingest(crashPayloads: [[CrashReportValues]], exits: [ExitReportValues]) {
        lock.lock()
        defer { lock.unlock() }
        var evidence: CrashEvidence
        switch read() {
        case .unreadable: return
        case .missing, .corrupt: evidence = CrashEvidence()
        case .evidence(let stored): evidence = stored
        }
        let before = evidence
        let now = now()
        let horizon = now.addingTimeInterval(-Self.retention)
        var taken = Set(evidence.seen.map(\.key))
        var stored = Set(evidence.crashes.map(\.key) + evidence.exits.map(\.key))

        for payload in crashPayloads {
            let crashes = payload.filter { $0.windowEnd >= horizon }.map { Self.stored($0, receivedAt: now) }
            guard let windowEnd = crashes.map(\.windowEnd).max() else { continue }
            let key = Self.digest(["payload"] + crashes.map(\.key))
            guard taken.insert(key).inserted else { continue }
            evidence.seen.append(SeenPayload(key: key, windowEnd: windowEnd))
            for crash in crashes where stored.insert(crash.key).inserted {
                evidence.crashes.append(crash)
            }
        }
        for values in exits where values.windowEnd >= horizon {
            let row = Self.stored(values, receivedAt: now)
            guard taken.insert(row.key).inserted else { continue }
            evidence.seen.append(SeenPayload(key: row.key, windowEnd: row.windowEnd))
            if stored.insert(row.key).inserted { evidence.exits.append(row) }
        }

        trim(&evidence, horizon: horizon)
        guard evidence != before, let data = encodedWithinCap(&evidence) else { return }
        write(data)
    }

    /// Newest window first; within one window, iOS's order. Never the receipt time, so an entry taken
    /// again can't jump ahead of the ones already kept.
    private func trim(_ evidence: inout CrashEvidence, horizon: Date) {
        evidence.crashes = Array(evidence.crashes.filter { $0.windowEnd >= horizon }
            .sorted { a, b in
                if a.windowEnd != b.windowEnd { return a.windowEnd > b.windowEnd }
                if a.windowStart != b.windowStart { return a.windowStart > b.windowStart }
                if a.ordinal != b.ordinal { return a.ordinal < b.ordinal }
                return a.key < b.key
            }
            .prefix(Self.crashLimit))
        evidence.exits = Array(evidence.exits.filter { $0.windowEnd >= horizon }
            .sorted { a, b in
                if a.windowEnd != b.windowEnd { return a.windowEnd > b.windowEnd }
                if a.windowStart != b.windowStart { return a.windowStart > b.windowStart }
                return a.key < b.key
            }
            .prefix(Self.exitRowLimit))
        evidence.seen = Array(evidence.seen.filter { $0.windowEnd >= horizon }
            .sorted { a, b in a.windowEnd != b.windowEnd ? a.windowEnd > b.windowEnd : a.key < b.key }
            .prefix(Self.seenLimit))
    }

    /// Drops the oldest crash (they are the large entries), then the oldest exit row, until the file fits.
    private func encodedWithinCap(_ evidence: inout CrashEvidence) -> Data? {
        while true {
            guard let data = try? Self.encoder.encode(evidence) else { return nil }
            if data.count <= sizeCap { return data }
            if !evidence.crashes.isEmpty {
                evidence.crashes.removeLast()
            } else if !evidence.exits.isEmpty {
                evidence.exits.removeLast()
            } else if !evidence.seen.isEmpty {
                evidence.seen.removeLast()
            } else {
                return nil
            }
        }
    }

    private func write(_ data: Data) {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    // MARK: Values → stored entries

    static func stored(_ values: CrashReportValues, receivedAt: Date) -> StoredCrash {
        let parsed = values.callStackJSON.map(CallStackTreeParser.parse) ?? .init(threads: [], threadsNotKept: 0, complete: false)
        var crash = StoredCrash(
            key: "",
            ordinal: values.ordinal,
            receivedAt: receivedAt,
            windowStart: values.windowStart,
            windowEnd: values.windowEnd,
            appVersion: CrashText.short(values.appVersion, limit: 64),
            appBuild: CrashText.short(values.appBuild, limit: 64),
            osVersion: CrashText.short(values.osVersion, limit: 64),
            exceptionType: values.exceptionType,
            exceptionCode: values.exceptionCode.map { "0x" + String($0, radix: 16) },
            signal: values.signal,
            terminationReason: CrashText.terminationReason(values.terminationReason),
            objcExceptionName: CrashText.short(values.objcExceptionName, limit: 128),
            objcExceptionClass: CrashText.short(values.objcExceptionClass, limit: 128),
            threads: parsed.threads,
            threadsNotKept: parsed.threadsNotKept,
            stackComplete: parsed.complete)
        let frames = crash.threads.map { thread in
            thread.frames.map {
                "\($0.binary ?? "")/\($0.uuid ?? "")/\($0.offset.map(String.init) ?? "")/\($0.address.map(String.init) ?? "")"
            }.joined(separator: ",")
        }.joined(separator: ";")
        crash.key = digest(["crash", seconds(values.windowStart), seconds(values.windowEnd), String(values.ordinal),
                            crash.appVersion ?? "", crash.appBuild ?? "", crash.osVersion ?? "",
                            values.exceptionType.map(String.init) ?? "", crash.exceptionCode ?? "",
                            values.signal.map(String.init) ?? "", crash.terminationReason ?? "",
                            crash.objcExceptionName ?? "", crash.objcExceptionClass ?? "", frames])
        return crash
    }

    static func stored(_ values: ExitReportValues, receivedAt: Date) -> StoredExitRow {
        func nonZero(_ counts: [ExitReason: Int]) -> [ExitCount] {
            ExitReason.allCases.compactMap { reason in
                guard let count = counts[reason], count > 0 else { return nil }
                return ExitCount(reason: reason, count: count)
            }
        }
        var row = StoredExitRow(
            key: "",
            receivedAt: receivedAt,
            windowStart: values.windowStart,
            windowEnd: values.windowEnd,
            appVersion: CrashText.short(values.appVersion, limit: 64),
            appBuild: CrashText.short(values.appBuild, limit: 64),
            includesMultipleVersions: values.includesMultipleVersions,
            background: nonZero(values.background),
            foreground: nonZero(values.foreground))
        func line(_ counts: [ExitCount]) -> String { counts.map { "\($0.reason.rawValue)=\($0.count)" }.joined(separator: ",") }
        row.key = digest(["exit", seconds(values.windowStart), seconds(values.windowEnd), row.appVersion ?? "",
                          row.appBuild ?? "", line(row.background), line(row.foreground)])
        return row
    }

    private static func seconds(_ date: Date) -> String { String(date.timeIntervalSince1970) }

    static func digest(_ parts: [String]) -> String {
        SHA256.hash(data: Data(parts.joined(separator: "|").utf8)).prefix(16)
            .map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Text kept from a diagnostic

enum CrashText {
    /// A system string, trimmed of control characters and capped.
    static func short(_ text: String?, limit: Int) -> String? {
        guard let text else { return nil }
        let cleaned = String(String.UnicodeScalarView(text.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        })).trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return nil }
        return cleaned.count > limit ? String(cleaned.prefix(limit)) + "…" : cleaned
    }

    /// The termination reason, cut at its first file path (decision 128j): everything from the first word
    /// that holds a `/` to the end of the text becomes one `<path>`. Words split on any whitespace (a
    /// no-break space and a line break too), because a path can hold spaces and a folder name a person
    /// chose. Losing the tail is accepted: the code and its explanation come first.
    static func terminationReason(_ text: String?) -> String? {
        guard let text else { return nil }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let firstPath = words.firstIndex(where: { $0.contains("/") }) else {
            return short(words.joined(separator: " "), limit: 400)
        }
        return short((words[..<firstPath] + ["<path>"]).joined(separator: " "), limit: 400)
    }

    /// A binary's name, never a path.
    static func binaryName(_ text: String?) -> String? {
        guard let text else { return nil }
        let last = text.split(separator: "/").last.map(String.init) ?? text
        return short(last, limit: 128)
    }

    /// A binary UUID: hex digits and dashes only.
    static func uuid(_ text: String?) -> String? {
        guard let text else { return nil }
        let kept = String(text.unicodeScalars.filter { CharacterSet(charactersIn: "0123456789abcdefABCDEF-").contains($0) }
            .map(Character.init))
        return kept.isEmpty ? nil : String(kept.prefix(40)).uppercased()
    }
}

// MARK: - The call stack tree

/// Reads `MXCallStackTree.JSONRepresentation()` without recursion and without `JSONSerialization`, whose
/// nesting limit (about 250 frames deep, measured on macOS 2026-12-27) a crash in a deep recursion
/// exceeds: each frame nests its caller under `subFrames`.
///
/// Lenient by design (decision 128g): unknown keys are skipped, a frame keeps whichever of its name,
/// UUID and offset are present, and input that breaks off keeps every frame read before the break.
/// Frames are kept in the order iOS writes them, a frame before its `subFrames`; the thread iOS
/// attributes the crash to (`threadAttributed`) comes first.
enum CallStackTreeParser {
    static let framesPerThread = 64
    static let threadLimit = 6

    struct Result: Equatable {
        var threads: [StoredThread]
        var threadsNotKept: Int
        var complete: Bool
    }

    private enum Role {
        case other
        case root
        case callStacks
        case thread(Int)
        case frames(thread: Int)
        case frame(thread: Int, index: Int?)
    }

    private struct Container {
        var isObject: Bool
        var role: Role
        var key: String?
    }

    private enum Scalar {
        case string(String)
        case number(String)
        case bool(Bool)
        case null
    }

    static func parse(_ data: Data) -> Result {
        let bytes = [UInt8](data)
        var index = 0
        var stack: [Container] = []
        var threads: [(attributed: Bool, frames: [StoredFrame], seen: Int)] = []
        var sawRoot = false
        var broken = false

        func skipWhitespace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        }

        func readString() -> String? {
            guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { return nil }
            index += 1
            var out: [UInt8] = []
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                if byte == UInt8(ascii: "\"") { return String(decoding: out, as: UTF8.self) }
                guard byte == UInt8(ascii: "\\") else { out.append(byte); continue }
                guard index < bytes.count else { return nil }
                let escaped = bytes[index]
                index += 1
                switch escaped {
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "b"), UInt8(ascii: "f"): out.append(0x20)
                case UInt8(ascii: "u"):
                    guard index + 4 <= bytes.count,
                          let code = UInt32(String(decoding: bytes[index..<index + 4], as: UTF8.self), radix: 16) else { return nil }
                    index += 4
                    let scalar = Unicode.Scalar(code) ?? "?"
                    out.append(contentsOf: Array(String(Character(scalar)).utf8))
                default: out.append(escaped)
                }
            }
            return nil
        }

        func readBare() -> Scalar? {
            let start = index
            while index < bytes.count, !(",]}: \t\r\n".utf8.contains(bytes[index])) { index += 1 }
            let word = String(decoding: bytes[start..<index], as: UTF8.self)
            switch word {
            case "true": return .bool(true)
            case "false": return .bool(false)
            case "null": return .null
            case "": return nil
            default: return word.allSatisfy({ "+-0123456789.eE".contains($0) }) ? .number(word) : nil
            }
        }

        func unsigned(_ text: String) -> UInt64? {
            if let value = UInt64(text) { return value }
            guard let value = Double(text), value >= 0, value < 1.8e19, value.rounded() == value else { return nil }
            return UInt64(value)
        }

        func assign(_ scalar: Scalar, key: String?, role: Role) {
            guard let key else { return }
            switch role {
            case .thread(let thread):
                if key == "threadAttributed", case .bool(true) = scalar { threads[thread].attributed = true }
            case .frame(let thread, let frameIndex?):
                switch (key, scalar) {
                case ("binaryName", .string(let name)): threads[thread].frames[frameIndex].binary = CrashText.binaryName(name)
                case ("binaryUUID", .string(let uuid)): threads[thread].frames[frameIndex].uuid = CrashText.uuid(uuid)
                case ("offsetIntoBinaryTextSegment", .number(let number)): threads[thread].frames[frameIndex].offset = unsigned(number)
                case ("address", .number(let number)): threads[thread].frames[frameIndex].address = unsigned(number)
                default: break
                }
            default: break
            }
        }

        func openRole(isObject: Bool) -> Role {
            guard let parent = stack.last else { return isObject ? .root : .other }
            if isObject {
                switch parent.role {
                case .callStacks where !parent.isObject:
                    threads.append((false, [], 0))
                    return .thread(threads.count - 1)
                case .frames(let thread) where !parent.isObject:
                    let position = threads[thread].seen
                    threads[thread].seen += 1
                    guard position < framesPerThread else { return .frame(thread: thread, index: nil) }
                    threads[thread].frames.append(StoredFrame())
                    return .frame(thread: thread, index: threads[thread].frames.count - 1)
                default: return .other
                }
            }
            switch (parent.role, parent.key) {
            case (.root, "callStacks"): return .callStacks
            case (.thread(let thread), "callStackRootFrames"): return .frames(thread: thread)
            case (.frame(let thread, _), "subFrames"): return .frames(thread: thread)
            default: return .other
            }
        }

        scan: while true {
            skipWhitespace()
            guard index < bytes.count else { break }
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                let isObject = byte == UInt8(ascii: "{")
                if stack.isEmpty {
                    guard isObject, !sawRoot else { broken = true; break scan }
                    sawRoot = true
                }
                index += 1
                stack.append(Container(isObject: isObject, role: openRole(isObject: isObject), key: nil))
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                guard let top = stack.popLast(), top.isObject == (byte == UInt8(ascii: "}")) else { broken = true; break scan }
                index += 1
                if !stack.isEmpty { stack[stack.count - 1].key = nil }
            case UInt8(ascii: ","), UInt8(ascii: ":"):
                index += 1
            case UInt8(ascii: "\""):
                guard let text = readString(), !stack.isEmpty else { broken = true; break scan }
                let top = stack[stack.count - 1]
                if top.isObject && top.key == nil {
                    stack[stack.count - 1].key = text
                } else {
                    assign(.string(text), key: top.key, role: top.role)
                    stack[stack.count - 1].key = nil
                }
            default:
                guard let scalar = readBare(), !stack.isEmpty else { broken = true; break scan }
                let top = stack[stack.count - 1]
                assign(scalar, key: top.key, role: top.role)
                stack[stack.count - 1].key = nil
            }
        }

        let ordered = threads.filter(\.attributed) + threads.filter { !$0.attributed }
        let kept = ordered.prefix(threadLimit).map {
            StoredThread(crashed: $0.attributed, frames: $0.frames, framesNotKept: $0.seen - $0.frames.count)
        }
        return Result(threads: Array(kept), threadsNotKept: ordered.count - kept.count,
                      complete: sawRoot && !broken && stack.isEmpty)
    }
}

// MARK: - The export section

/// `# Crashes and background exits` (decision 128e), in the ring's and the strap's diagnostics report.
/// English only, like the rest of the report. It never says the app hasn't crashed: iOS doesn't always
/// deliver these reports.
enum CrashEvidenceSection {
    static let title = "# Crashes and background exits"

    static func lines(_ evidence: CrashEvidence, format: (Date?) -> String) -> [String] {
        var s = [title]
        s.append("  As iOS delivered them to the app (MetricKit), often a day or more later. iOS doesn't always deliver them.")
        guard !evidence.crashes.isEmpty || !evidence.exits.isEmpty else {
            s.append("  None delivered. An empty section is not evidence either way.")
            return s
        }
        s.append("  Crash reports and exit counts are listed side by side and never merged: an exit can come with no crash report.")
        s.append("")
        if evidence.crashes.isEmpty {
            s.append("  Crash reports: none delivered.")
        } else {
            s.append("  Crash reports (\(evidence.crashes.count), newest first; binary UUID, text-segment offset and address per frame, for symbolication):")
            for (number, crash) in evidence.crashes.enumerated() {
                s.append(contentsOf: crashLines(crash, number: number + 1, format: format))
            }
        }
        s.append("")
        if evidence.exits.isEmpty {
            s.append("  Exit counts: none delivered.")
        } else {
            s.append("  Exit counts by reason, one row per iOS metric payload, newest first (iOS's own counts; rows are not added up):")
            for row in evidence.exits {
                s.append("  window \(format(row.windowStart)) → \(format(row.windowEnd)) · app \(row.appVersion ?? "?") (build \(row.appBuild ?? "?"))\(row.includesMultipleVersions ? " · spans more than one app version" : "")")
                s.append("    background: \(counts(row.background))")
                s.append("    foreground: \(counts(row.foreground))")
            }
        }
        return s
    }

    private static func counts(_ counts: [ExitCount]) -> String {
        counts.isEmpty ? "none counted" : counts.map { "\($0.reason.rawValue)=\($0.count)" }.joined(separator: " ")
    }

    private static func crashLines(_ crash: StoredCrash, number: Int, format: (Date?) -> String) -> [String] {
        var s: [String] = []
        s.append("  crash \(number): window \(format(crash.windowStart)) → \(format(crash.windowEnd)) · received \(format(crash.receivedAt))")
        s.append("    crashed app: \(crash.appVersion ?? "?") (build \(crash.appBuild ?? "?")) · OS \(crash.osVersion ?? "?")")
        let type = crash.exceptionType.map { "\($0)\(exceptionNames[$0].map { " (\($0))" } ?? "")" } ?? "?"
        let signal = crash.signal.map { "\($0)\(signalNames[$0].map { " (\($0))" } ?? "")" } ?? "?"
        s.append("    exception type \(type) · exception code \(crash.exceptionCode ?? "?") · signal \(signal)")
        s.append("    termination reason: \(crash.terminationReason ?? "(none given)")")
        if crash.objcExceptionName != nil || crash.objcExceptionClass != nil {
            s.append("    Objective-C exception: name \(crash.objcExceptionName ?? "?") · class \(crash.objcExceptionClass ?? "?")")
        }
        if crash.threads.isEmpty {
            s.append("    call stack: \(crash.stackComplete ? "no threads given" : "not given or unreadable")")
        }
        for (position, thread) in crash.threads.enumerated() {
            s.append("    thread \(position + 1)\(thread.crashed ? " (crashed)" : ""), \(thread.frames.count) frames:")
            for (depth, frame) in thread.frames.enumerated() {
                let offset = frame.offset.map { "0x" + String($0, radix: 16) } ?? "?"
                let address = frame.address.map { "0x" + String($0, radix: 16) } ?? "?"
                s.append("      #\(depth) \(frame.binary ?? "?") \(frame.uuid ?? "?") +\(offset) addr=\(address)")
            }
            if thread.framesNotKept > 0 { s.append("      (\(thread.framesNotKept) more frames not kept)") }
        }
        if crash.threadsNotKept > 0 { s.append("    (\(crash.threadsNotKept) more threads not kept)") }
        if !crash.stackComplete && !crash.threads.isEmpty { s.append("    (the call stack broke off; the frames above were read before the break)") }
        return s
    }

    /// `<mach/exception_types.h>`, iOS SDK.
    private static let exceptionNames: [Int: String] = [
        1: "EXC_BAD_ACCESS", 2: "EXC_BAD_INSTRUCTION", 3: "EXC_ARITHMETIC", 4: "EXC_EMULATION", 5: "EXC_SOFTWARE",
        6: "EXC_BREAKPOINT", 7: "EXC_SYSCALL", 8: "EXC_MACH_SYSCALL", 9: "EXC_RPC_ALERT", 10: "EXC_CRASH",
        11: "EXC_RESOURCE", 12: "EXC_GUARD", 13: "EXC_CORPSE_NOTIFY",
    ]

    /// `<sys/signal.h>`, iOS SDK.
    private static let signalNames: [Int: String] = [
        1: "SIGHUP", 2: "SIGINT", 3: "SIGQUIT", 4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT", 8: "SIGFPE", 9: "SIGKILL",
        10: "SIGBUS", 11: "SIGSEGV", 12: "SIGSYS", 13: "SIGPIPE", 15: "SIGTERM",
    ]
}
