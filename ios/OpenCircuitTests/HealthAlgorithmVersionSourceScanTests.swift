import XCTest

/// Decision 118c: every site that builds a Health sample (or a workout builder's metadata) is
/// classified here, in source order per file, exactly as in docs/HEALTHKIT_MAPPING.md ("Algorithm
/// version"). A derived site must pass a value from the `HealthAlgorithmVersion` registry; a
/// device-reported, user-entered, copied or workout site must not. A new site anywhere in the app or
/// the Kit fails `testEveryHealthWriteSiteIsClassified` until it is added to this table and to the doc.
///
/// The check reads each constructor's own argument list (comment lines stripped), so the registry
/// call must sit in it. Sites whose version depends on the data (`.conditional`) are pinned here for
/// the registry call and in `HealthAlgorithmVersionTests` for each branch.
final class HealthAlgorithmVersionSourceScanTests: XCTestCase {

    enum Kind: String {
        /// OpenCircuit derived or estimated the value: always carries a version.
        case derived
        /// Derived or not depending on the data (the night's owner, a strap-reported day, a typed
        /// distance): the registry call is in the arguments; the branches are tested behaviourally.
        case conditional
        /// The wearable reported the value (decoded or unit-converted only): never a version.
        case device
        /// The person entered it: never a version.
        case userEntered
        /// A re-save of an existing sample with its own metadata, verbatim: never adds one.
        case copy
        /// The workout object or its builder metadata: no sample value of OpenCircuit's, no version.
        case workout
    }

    struct Site {
        let kind: Kind
        /// A fragment of the constructor's arguments that identifies the site.
        let anchor: String
        let what: String
    }

    /// Every write site, per file, in source order (118c).
    static let inventory: [String: [Site]] = [
        "OpenCircuit/Health/HealthKitWriter.swift": [
            Site(kind: .userEntered, anchor: "flowValue.rawValue", what: "menstrual flow (the cycle log)"),
            Site(kind: .userEntered, anchor: "HKCategoryType(.headache)", what: "headache"),
            Site(kind: .conditional, anchor: "algorithm(for: s.kind)", what: "scalar flush: distance estimate tagged, device kinds not"),
            Site(kind: .derived, anchor: "basalEnergyEstimateMetadataKey", what: "basal energy"),
            Site(kind: .derived, anchor: "HKQuantityType(.activeEnergyBurned)", what: "daily active energy"),
            Site(kind: .conditional, anchor: "HKQuantityType(.restingHeartRate)", what: "resting HR: derived, or the strap's day"),
            Site(kind: .conditional, anchor: "sleepValue(seg.stage)", what: "sleep: ring staging, strap staging, user-entered spans"),
            Site(kind: .derived, anchor: "Self.systolicType", what: "blood pressure estimate, systolic"),
            Site(kind: .derived, anchor: "Self.diastolicType", what: "blood pressure estimate, diastolic"),
            Site(kind: .derived, anchor: "Self.bloodPressureType", what: "blood pressure estimate, correlation"),
        ],
        "OpenCircuit/Health/HealthKitWriter+RecoveryHRV.swift": [
            Site(kind: .device, anchor: "metadata: nil", what: "Recovery HRV (the device's RMSSD)"),
        ],
        "OpenCircuit/Health/VO2MaxHealthWriter.swift": [
            Site(kind: .derived, anchor: "Self.vo2MaxType", what: "VO2 max estimate"),
        ],
        "OpenCircuit/Health/WorkoutRouteDetail.swift": [
            Site(kind: .derived, anchor: "$0.meters", what: "GPS distance, fine samples"),
            Site(kind: .derived, anchor: "doubleValue: meters", what: "GPS distance, whole workout"),
        ],
        "OpenCircuit/WorkoutHistory/WorkoutDeletion.swift": [
            Site(kind: .copy, anchor: "metadata: $0.metadata", what: "kept samples re-saved after a workout delete"),
        ],
        "OpenCircuit/IndoorRun/IndoorRunHealthWriter.swift": [
            Site(kind: .derived, anchor: "Self.runningSpeedType", what: "indoor running speed"),
            Site(kind: .derived, anchor: "Self.runningStrideLengthType", what: "indoor stride length"),
            Site(kind: .userEntered, anchor: "typedMeters", what: "typed treadmill distance"),
        ],
        "OpenCircuit/WorkoutSessionManager.swift": [
            Site(kind: .workout, anchor: "healthStore: hkStore", what: "ring workout builder"),
            Site(kind: .device, anchor: "type: hrType", what: "ring workout heart rate"),
            Site(kind: .device, anchor: "type: stepType", what: "ring workout steps"),
            Site(kind: .derived, anchor: "type: energyType", what: "ring workout active energy"),
            Site(kind: .conditional, anchor: "indoorDistanceMetadata(typed:", what: "ring indoor distance: typed or estimated"),
        ],
        "OpenCircuit/Helio/StrapWorkoutSupport.swift": [
            Site(kind: .workout, anchor: "metadata", what: "builder forwarding (test seam)"),
            Site(kind: .conditional, anchor: "HKQuantityType(.activeEnergyBurned)", what: "strap workout energy: estimate, or the strap's kcal"),
            Site(kind: .workout, anchor: "healthStore: hkStore", what: "strap workout builder"),
            Site(kind: .device, anchor: "type: hrType", what: "strap workout heart rate"),
            Site(kind: .conditional, anchor: "indoorDistanceMetadata(typed:", what: "strap indoor distance: typed or estimated"),
            Site(kind: .workout, anchor: "energyAndMetadata(write).metadata", what: "strap workout-mode extras (the strap's)"),
            Site(kind: .derived, anchor: "Self.cardioRecoveryType", what: "Cardio Recovery"),
        ],
    ]

    /// Constructors and builder calls that put a value or metadata into Health.
    static let patterns = ["HKQuantitySample(", "HKCategorySample(", "HKCorrelation(", "HKCumulativeQuantitySample(",
                           "HKDiscreteQuantitySample(", "HKWorkout(", "HKWorkoutBuilder(", ".addMetadata("]

    static let registry = "HealthAlgorithmVersion."
    static let registryFile = "OpenCircuit/Health/HealthAlgorithmVersion.swift"

    private var iosRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    /// The source with every `//` comment line removed (doc comments included).
    static func stripComments(_ text: String) -> String {
        text.components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// Each site in `text`, in source order: its pattern and its balanced argument list.
    static func sites(in text: String) -> [(pattern: String, args: String)] {
        var found: [(offset: Int, pattern: String, args: String)] = []
        let chars = Array(text)
        for pattern in patterns {
            var search = text.startIndex
            while let range = text.range(of: pattern, range: search..<text.endIndex) {
                search = range.upperBound
                // `HKWorkout(` must not match `HKWorkoutBuilder(` etc.: the pattern ends with "(" already.
                var depth = 0
                var i = text.distance(from: text.startIndex, to: range.upperBound) - 1
                let open = i
                var args = ""
                while i < chars.count {
                    if chars[i] == "(" { depth += 1 }
                    if chars[i] == ")" { depth -= 1; if depth == 0 { break } }
                    i += 1
                }
                args = String(chars[(open + 1)..<min(i, chars.count)])
                found.append((text.distance(from: text.startIndex, to: range.lowerBound), pattern, args))
            }
        }
        return found.sorted { $0.offset < $1.offset }.map { ($0.pattern, $0.args) }
    }

    private func swiftFiles() throws -> [String: String] {
        var files: [String: String] = [:]
        for dir in ["OpenCircuit", "OpenCircuitKit/Sources", "ScoresShared", "ScoresWidget", "WorkoutWidget", "Shared"] {
            let root = iosRoot.appendingPathComponent(dir)
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let rel = String(url.path.dropFirst(iosRoot.path.count + 1))
                files[rel] = Self.stripComments(try String(contentsOf: url, encoding: .utf8))
            }
        }
        XCTAssertGreaterThan(files.count, 100, "the scan must see the app's sources")
        return files
    }

    func testEveryHealthWriteSiteIsClassified() throws {
        let files = try swiftFiles()
        var seen: [String: Int] = [:]
        for (path, text) in files {
            let found = Self.sites(in: text).filter { site in
                // A protocol requirement or a forwarding declaration is not a call.
                !(site.pattern == ".addMetadata(" && site.args.hasPrefix("_ metadata: "))
            }
            guard !found.isEmpty else { continue }
            seen[path] = found.count
            guard let expected = Self.inventory[path] else {
                XCTFail("\(path) builds \(found.count) Health sample(s) that are not classified: add them to "
                        + "`inventory` and to docs/HEALTHKIT_MAPPING.md (decision 118c)")
                continue
            }
            XCTAssertEqual(found.count, expected.count,
                           "\(path): \(found.count) write sites, the inventory lists \(expected.count). Classify every new site.")
            for (site, entry) in zip(found, expected) {
                XCTAssertTrue(site.args.contains(entry.anchor),
                              "\(path): the site classified as \"\(entry.what)\" is not where the inventory says (anchor \(entry.anchor))")
                let tagged = site.args.contains(Self.registry)
                switch entry.kind {
                case .derived, .conditional:
                    XCTAssertTrue(tagged, "\(path): \(entry.what) is derived and must pass a `HealthAlgorithmVersion` value")
                case .device, .userEntered, .copy, .workout:
                    XCTAssertFalse(tagged, "\(path): \(entry.what) is \(entry.kind.rawValue) and must carry no algorithm version")
                }
                if entry.kind == .userEntered || entry.kind == .copy || entry.kind == .device {
                    XCTAssertFalse(site.args.contains("HKMetadataKeyAlgorithmVersion"), "\(path): \(entry.what)")
                }
                if entry.kind == .copy {
                    XCTAssertTrue(site.args.contains("metadata: $0.metadata"), "\(path): a copy keeps its metadata verbatim")
                }
            }
        }
        XCTAssertEqual(Set(seen.keys), Set(Self.inventory.keys), "every inventoried file still has its sites")
        XCTAssertEqual(seen.values.reduce(0, +), Self.inventory.values.map(\.count).reduce(0, +))
    }

    /// A user-entered sample never carries a version: no site whose arguments mark it user-entered
    /// passes the registry, unless the site is classified `.conditional` (its branches are tested).
    func testNoUserEnteredSitePassesTheRegistry() throws {
        for (path, text) in try swiftFiles() {
            let conditional = Set((Self.inventory[path] ?? []).filter { $0.kind == .conditional }.map(\.anchor))
            for site in Self.sites(in: text) where site.args.contains("HKMetadataKeyWasUserEntered: true") {
                guard !conditional.contains(where: { site.args.contains($0) }) else { continue }
                XCTAssertFalse(site.args.contains(Self.registry), "\(path): a user-entered sample passes an algorithm version")
            }
        }
    }

    /// The key is written in ONE place, the registry: a site can't hand-roll it past the inventory.
    func testOnlyTheRegistryWritesTheKey() throws {
        for (path, text) in try swiftFiles() where path != Self.registryFile {
            XCTAssertFalse(text.contains("HKMetadataKeyAlgorithmVersion"),
                           "\(path) names HKMetadataKeyAlgorithmVersion; use `HealthAlgorithmVersion` instead")
        }
        let registry = try XCTUnwrap(try swiftFiles()[Self.registryFile])
        XCTAssertTrue(registry.contains("HKMetadataKeyAlgorithmVersion"))
    }

    /// The scan itself: comment lines are ignored, and nested parentheses stay inside one site.
    func testTheScanReadsBalancedArgumentsAndSkipsComments() {
        let text = Self.stripComments("""
        // HKQuantitySample(type: x, metadata: HealthAlgorithmVersion.vo2Max.tagging())
        let a = HKQuantitySample(type: t, quantity: HKQuantity(unit: .meter(), doubleValue: 1), metadata: nil)
        let b = HKCategorySample(type: c, value: 1, metadata: HealthAlgorithmVersion.sleepStaging.tagging())
        """)
        let sites = Self.sites(in: text)
        XCTAssertEqual(sites.map(\.pattern), ["HKQuantitySample(", "HKCategorySample("])
        XCTAssertTrue(sites[0].args.hasSuffix("metadata: nil"))
        XCTAssertTrue(sites[1].args.contains(Self.registry))
    }
}
