import HealthKit
import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

/// Decision 118g (round b): 118b's core rule (a device-reported value never carries
/// `HKMetadataKeyAlgorithmVersion`) driven through the production paths that decide it, with no Health
/// grant needed:
/// - a workout the strap detected keeps the strap's own kcal untagged (`StrapDetectedWorkouts.save`);
/// - the resting-HR flush saves a strap-reported day untagged and a derived day tagged
///   (`runRestingHRFlush` through `restingHRSave`, the flush's own save);
/// - the indoor estimate cleanup's predicate matches nothing on the version key.
@MainActor
final class HealthAlgorithmVersionProductionPathTests: XCTestCase {

    // MARK: A workout the strap detected (91d): the strap's kcal stays untagged

    @MainActor
    private final class CapturingHealth: StrapWorkoutHealthWriting {
        private(set) var writes: [StrapWorkoutWrite] = []
        func save(_ write: StrapWorkoutWrite) async -> Bool { writes.append(write); return true }
    }

    @MainActor
    private final class RecordingBuilder: StrapWorkoutBuilding {
        private(set) var samples: [HKSample] = []
        private var start = Date()
        private var end = Date()
        func beginCollection(at date: Date) async throws { start = date }
        func addWorkoutEvents(_ events: [HKWorkoutEvent]) async throws {}
        func addSamples(_ samples: [HKSample]) async throws { self.samples += samples }
        func addMetadata(_ metadata: [String: Any]) async throws {}
        func endCollection(at date: Date) async throws { end = date }
        func finishWorkout() async throws -> HKWorkout? { HKWorkout(activityType: .other, start: start, end: end) }
    }

    /// A synthetic workout summary in the layout of docs/ZEPP_PROTOCOL.md §22.2 (our own bytes).
    private enum Summary {
        static func varint(_ value: UInt64) -> [UInt8] {
            var v = value
            var out: [UInt8] = []
            repeat {
                var byte = UInt8(v & 0x7F)
                v >>= 7
                if v != 0 { byte |= 0x80 }
                out.append(byte)
            } while v != 0
            return out
        }
        static func field(_ n: UInt64, _ v: UInt64) -> [UInt8] { varint(n << 3) + varint(v) }
        static func message(_ n: UInt64, _ body: [UInt8]) -> [UInt8] { varint(n << 3 | 2) + varint(UInt64(body.count)) + body }
        static func bytes(start: UInt64, duration: UInt64, kcal: UInt64) -> [UInt8] {
            [0x00, 0x80] + message(1, Array("2.1".utf8))
                + message(2, field(1, start) + field(3, 39) + field(13, 257))
                + message(3, field(1, 0xdf)) + message(7, field(1, duration) + field(2, duration))
                + message(16, field(1, kcal)) + message(19, field(1, 118) + field(2, 151) + field(3, 92))
        }
    }

    private let end = Calendar.current.startOfDay(for: Date()).addingTimeInterval(-3 * 86_400 + 12 * 3600)
    private let timeline = SyncDeviceID.timeline(for: .zeppOS(model: "Strap"), identityID: "STRAP-ALGO")

    private func detectedItem(kcal: UInt64) throws -> StrapDetectedWorkout {
        let start = UInt64(end.addingTimeInterval(-1500).timeIntervalSince1970)
        let summary = try ZeppWorkoutSummary.parse(Summary.bytes(start: start, duration: 1500, kcal: kcal))
        return StrapDetectedWorkout(ZeppWorkoutRecord(summary: summary, heartRate: []), timeline: timeline)
    }

    private func inbox(_ writer: any StrapWorkoutHealthWriting) -> StrapDetectedWorkouts {
        StrapDetectedWorkouts(defaults: UserDefaults(suiteName: "algo-version-\(UUID().uuidString)")!, writer: writer,
                              historyWindows: { _ in StrapWorkoutHistoryRead() }, notify: { _ in true },
                              zones: { HeartRateZones(percentOfMax: 185) }, isStrapChosen: { true },
                              clock: { [end] in end })
    }

    func testAStrapDetectedWorkoutsKcalIsSavedWithoutAVersion() async throws {
        let health = CapturingHealth()
        let saved = await inbox(health).save(try detectedItem(kcal: 180), as: .other)
        XCTAssertTrue(saved)
        let write = try XCTUnwrap(health.writes.first)
        XCTAssertTrue(write.energyIsStrapReported, "the import marks its energy as the strap's own kcal")
        XCTAssertEqual(write.summary.summary.estimatedActiveKcal, 180)
        let energy = StrapWorkoutHealthWriter.energySamples(write, device: nil)
        XCTAssertEqual(energy.count, 1)
        XCTAssertNil(energy.first?.metadata?[HKMetadataKeyAlgorithmVersion],
                     "a value the strap reported never carries an algorithm version (118b)")
    }

    /// The same import through the strap's real Health writer, down to the builder's samples.
    func testAStrapDetectedWorkoutReachesTheBuilderUntagged() async throws {
        let builder = RecordingBuilder()
        let writer = StrapWorkoutHealthWriter(isHealthDataAvailable: { true }, makeBuilder: { _, _ in builder })
        let saved = await inbox(writer).save(try detectedItem(kcal: 210), as: .other)
        XCTAssertTrue(saved)
        let energy = builder.samples.compactMap { $0 as? HKQuantitySample }
            .filter { $0.quantityType == HKQuantityType(.activeEnergyBurned) }
        XCTAssertEqual(energy.map { $0.quantity.doubleValue(for: .kilocalorie()) }, [210])
        XCTAssertNil(energy.first?.metadata?[HKMetadataKeyAlgorithmVersion])
    }

    // MARK: The resting-HR flush (decision 92): reported day untagged, derived day tagged

    private var utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    func testTheRestingHRFlushSavesTheReportedDayUntaggedAndTheDerivedDayTagged() async throws {
        let cal = utc
        let today = Date(timeIntervalSince1970: 1_790_726_400)   // 00:00 UTC
        let derivedDay = cal.date(byAdding: .day, value: -2, to: today)!
        let reportedDay = cal.date(byAdding: .day, value: -1, to: today)!
        // Asleep readings every 5 min from midnight to 07:00 on both days, and that night's sleep.
        func night(_ day: Date) -> [HRSample] {
            stride(from: 0.0, to: 7 * 3600, by: 300).map { HRSample(bpm: 52, start: day.addingTimeInterval($0)) }
        }
        func sleep(_ day: Date) -> SleepSegment {
            SleepSegment(start: day.addingTimeInterval(-3600), end: day.addingTimeInterval(7 * 3600), stage: .asleepCore)
        }
        // The strap's own resting-HR record for the second day only.
        let reported = [HRSample(bpm: 57, start: reportedDay.addingTimeInterval(5 * 3600))]

        var saved: [HKQuantitySample] = []
        let save = HealthKitWriter.restingHRSave(reported: reported, calendar: cal, device: { _ in nil },
                                                 store: { saved.append($0) })
        let outcome = await HealthKitWriter.runRestingHRFlush(
            hr: night(derivedDay) + night(reportedDay), reported: reported,
            sleepSegments: [sleep(derivedDay), sleep(reportedDay)],
            state: .init(watermark: cal.date(byAdding: .day, value: -3, to: today)!),
            now: today.addingTimeInterval(12 * 3600), calendar: cal, mirroredNights: [],
            save: save, delete: { _ in }, persist: { _ in })
        XCTAssertFalse(outcome.failed)

        let byDay = Dictionary(uniqueKeysWithValues: saved.map { ($0.startDate, $0) })
        let derived = try XCTUnwrap(byDay[derivedDay], "the derived day is written")
        let strap = try XCTUnwrap(byDay[reportedDay], "the reported day is written")
        XCTAssertEqual(strap.quantity.doubleValue(for: HealthKitWriter.unit(for: .restingHeartRate)), 57,
                       "the reported day's value is the strap's")
        XCTAssertNil(strap.metadata?[HKMetadataKeyAlgorithmVersion], "the strap's value carries no version")
        XCTAssertEqual((derived.metadata?[HKMetadataKeyAlgorithmVersion] as? NSNumber)?.intValue,
                       HealthAlgorithmVersion.restingHeartRate.version, "the derived value carries its version")
    }

    // MARK: The indoor estimate cleanup (118e): no condition on the version key

    func testTheEstimatePredicateHasItsThreeSubpredicatesAndNoneOnTheVersionKey() throws {
        let span = DateInterval(start: Date(timeIntervalSince1970: 1_800_000_000), duration: 1800)
        let predicate = try XCTUnwrap(HealthKitIndoorRunSamples.estimatePredicate(span) as? NSCompoundPredicate)
        XCTAssertEqual(predicate.compoundPredicateType, .and)
        XCTAssertEqual(predicate.subpredicates.count, 3, "source, the span, and the estimate flag: nothing else")
        let formats = predicate.subpredicates.map { ($0 as? NSPredicate)?.predicateFormat ?? "" }
        XCTAssertFalse(predicate.predicateFormat.contains(HKMetadataKeyAlgorithmVersion),
                       "matching or excluding by the version would treat old and new samples differently")
        XCTAssertEqual(formats.filter { $0.contains(IndoorRunMetadata.estimatedKey) }.count, 1,
                       "the one metadata condition is the estimate flag")
    }
}

/// 118g (5): `HealthAlgorithmVersionSourceScanTests` reads each site's own arguments, so a tagged
/// dictionary built in a local first and passed by name would slip past it. This closes that for the
/// common shape: a bare identifier passed as `metadata:` (or to `.addMetadata(`) at a device,
/// user-entered, copy or workout site must not be assigned from the registry anywhere in the enclosing
/// function before the site.
///
/// Limit: only a local assigned in the same function is followed. A value from a helper function, a
/// property or a parameter (e.g. `Self.energyAndMetadata(write).metadata`, the forwarding seam's
/// `metadata`) is not; those sites are covered by the behavioural tests instead.
final class HealthAlgorithmVersionTaggedLocalScanTests: XCTestCase {
    typealias Scan = HealthAlgorithmVersionSourceScanTests

    /// Each site in `text`, in source order, with the offset where it starts.
    static func sites(in text: String) -> [(offset: Int, pattern: String, args: String)] {
        let chars = Array(text)
        var found: [(offset: Int, pattern: String, args: String)] = []
        for pattern in Scan.patterns {
            var search = text.startIndex
            while let range = text.range(of: pattern, range: search..<text.endIndex) {
                search = range.upperBound
                let open = text.distance(from: text.startIndex, to: range.upperBound) - 1
                var depth = 0
                var i = open
                while i < chars.count {
                    if chars[i] == "(" { depth += 1 }
                    if chars[i] == ")" { depth -= 1; if depth == 0 { break } }
                    i += 1
                }
                found.append((text.distance(from: text.startIndex, to: range.lowerBound), pattern,
                              String(chars[(open + 1)..<min(i, chars.count)])))
            }
        }
        return found.sorted { $0.offset < $1.offset }
    }

    /// The bare identifier a site passes as its metadata, if any (`metadata: x` or `.addMetadata(x)`).
    static func metadataIdentifier(pattern: String, args: String) -> String? {
        let expression: Substring
        if pattern == ".addMetadata(" {
            expression = Substring(args)
        } else if let range = args.range(of: "metadata:", options: .backwards) {
            expression = args[range.upperBound...]
        } else {
            return nil
        }
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, first.isLetter || first == "_", trimmed != "nil",
              trimmed.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { return nil }
        return trimmed
    }

    /// Whether `identifier` is assigned from the registry in `prefix` (the enclosing function up to the
    /// site): any statement that assigns it, read to its balanced end, naming `HealthAlgorithmVersion.`.
    static func assignedFromRegistry(_ identifier: String, in prefix: String) -> Bool {
        let lines = prefix.components(separatedBy: "\n")
        let pattern = try! NSRegularExpression(pattern: "(^|[^A-Za-z0-9_.])\(identifier)\\s*(:[^=]*)?=[^=]")
        for (n, line) in lines.enumerated()
        where pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
            var statement = line
            var depth = line.filter { "([{".contains($0) }.count - line.filter { ")]}".contains($0) }.count
            var next = n + 1
            while depth > 0, next < lines.count {
                statement += "\n" + lines[next]
                depth += lines[next].filter { "([{".contains($0) }.count - lines[next].filter { ")]}".contains($0) }.count
                next += 1
            }
            if statement.contains(Scan.registry) { return true }
        }
        return false
    }

    /// Violations in one file's (comment-stripped) text against its inventory.
    static func violations(in text: String, inventory: [Scan.Site]) -> [String] {
        let found = sites(in: text).filter { !($0.pattern == ".addMetadata(" && $0.args.hasPrefix("_ metadata: ")) }
        var out: [String] = []
        for (site, entry) in zip(found, inventory) where [.device, .userEntered, .copy, .workout].contains(entry.kind) {
            guard let identifier = metadataIdentifier(pattern: site.pattern, args: site.args) else { continue }
            let before = String(text.prefix(site.offset))
            let function = before.range(of: "func ", options: .backwards).map { String(before[$0.lowerBound...]) } ?? before
            if assignedFromRegistry(identifier, in: function) {
                out.append("\(entry.what) passes `\(identifier)`, assigned from the registry")
            }
        }
        return out
    }

    private var iosRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    func testNoUntaggedSiteIsPassedATaggedLocal() throws {
        for (path, inventory) in Scan.inventory {
            let text = Scan.stripComments(try String(contentsOf: iosRoot.appendingPathComponent(path), encoding: .utf8))
            for violation in Self.violations(in: text, inventory: inventory) {
                XCTFail("\(path): \(violation) (decision 118b)")
            }
        }
    }

    /// The check itself, on synthetic sources: a tagged local at a device site fails, an untagged one
    /// (and the same local at a derived site) does not.
    func testTheCheckCatchesATaggedLocalAndNothingElse() {
        let device = [Scan.Site(kind: .device, anchor: "", what: "heart rate")]
        let tagged = Scan.stripComments("""
        func write() {
            let hrMeta = HealthAlgorithmVersion.activeEnergy.tagging([
                HKMetadataKeyWasUserEntered: false])
            let s = HKQuantitySample(type: t, quantity: q, start: a, end: b, metadata: hrMeta)
        }
        """)
        XCTAssertEqual(Self.violations(in: tagged, inventory: device).count, 1)

        let retagged = Scan.stripComments("""
        func write() {
            var meta: [String: Any] = [HKMetadataKeyWasUserEntered: false]
            meta = HealthAlgorithmVersion.vo2Max.tagging(meta)
            let s = HKQuantitySample(type: t, quantity: q, start: a, end: b, metadata: meta)
        }
        """)
        XCTAssertEqual(Self.violations(in: retagged, inventory: device).count, 1, "a later re-assignment counts")

        let plain = Scan.stripComments("""
        func write() {
            let metadata: [String: Any] = [HKMetadataKeyWasUserEntered: false]
            let s = HKQuantitySample(type: t, quantity: q, start: a, end: b, metadata: metadata)
        }
        func other() {
            let metadata = HealthAlgorithmVersion.vo2Max.tagging()
        }
        """)
        XCTAssertTrue(Self.violations(in: plain, inventory: device).isEmpty, "an untagged local, and another function's")

        let derived = [Scan.Site(kind: .derived, anchor: "", what: "estimate")]
        XCTAssertTrue(Self.violations(in: tagged, inventory: derived).isEmpty, "a derived site may pass one")
    }
}
