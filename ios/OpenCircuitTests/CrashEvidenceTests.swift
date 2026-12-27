import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// Decision 128: the app keeps what iOS tells it about its own crashes and background exits. `MX…`
// objects can't be built in a test, so everything after the thin adapter is tested with synthetic
// plain values. Every fixture is synthetic and wholly in the past.

final class CrashEvidenceTests: XCTestCase {
    private var folder: URL!
    /// 2026-11-20 12:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_795_176_000)
    private let utc = TimeZone(identifier: "UTC")!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("CrashEvidenceTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path)
        try? FileManager.default.removeItem(at: folder)
    }

    private var fileURL: URL { folder.appendingPathComponent("crash-and-exit-reports.v1.json") }

    private func store(at date: Date? = nil, sizeCap: Int = CrashEvidenceStore.defaultSizeCap) -> CrashEvidenceStore {
        let at = date ?? now
        return CrashEvidenceStore(fileURL: fileURL, sizeCap: sizeCap, now: { at })
    }

    private func day(_ offset: Double) -> Date { now.addingTimeInterval(offset * 86_400) }

    private func frameJSON(_ name: String, _ uuid: String, _ offset: Int, sub: String? = nil) -> String {
        let subFrames = sub.map { ",\"subFrames\":[\($0)]" } ?? ""
        return "{\"binaryName\":\"\(name)\",\"binaryUUID\":\"\(uuid)\",\"offsetIntoBinaryTextSegment\":\(offset),\"sampleCount\":1,\"address\":\(4_294_967_296 + offset)\(subFrames)}"
    }

    private let appUUID = "11111111-2222-3333-4444-555555555555"
    private let libUUID = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"

    /// A two-thread tree: the second thread is the crashed one.
    private var twoThreadTree: Data {
        let other = frameJSON("libsystem_kernel.dylib", libUUID, 100)
        let crashed = frameJSON("OpenCircuit", appUUID, 0x1a2b, sub: frameJSON("libswiftCore.dylib", libUUID, 0x10))
        return Data("""
        {"callStackPerThread":true,"callStacks":[
          {"threadAttributed":false,"callStackRootFrames":[\(other)]},
          {"threadAttributed":true,"callStackRootFrames":[\(crashed)]}
        ]}
        """.utf8)
    }

    private func crash(_ ordinal: Int = 0, windowEnd: Date? = nil, build: String? = "113",
                       stack: Data? = nil, reason: String? = "Namespace RUNNINGBOARD, Code 0xdead10cc") -> CrashReportValues {
        let end = windowEnd ?? day(-1)
        return CrashReportValues(ordinal: ordinal, windowStart: end.addingTimeInterval(-86_400), windowEnd: end,
                                 appVersion: "1.0.6", appBuild: build, osVersion: "iPhone OS 27.3 (24D00)",
                                 exceptionType: 10, exceptionCode: 0, signal: 9, terminationReason: reason,
                                 objcExceptionName: nil, objcExceptionClass: nil, callStackJSON: stack ?? twoThreadTree)
    }

    private func exits(windowEnd: Date? = nil, build: String? = "113",
                       background: [ExitReason: Int] = [.memoryPressure: 2, .suspendedWithLockedFile: 1, .normal: 0],
                       foreground: [ExitReason: Int] = [.normal: 3]) -> ExitReportValues {
        let end = windowEnd ?? day(-1)
        return ExitReportValues(windowStart: end.addingTimeInterval(-86_400), windowEnd: end, appVersion: "1.0.6",
                                appBuild: build, includesMultipleVersions: false, background: background, foreground: foreground)
    }

    private func section(_ evidence: CrashEvidence) -> String {
        let fmt = MachineFormat.dateFormatter("yyyy-MM-dd HH:mm", timeZone: utc)
        return CrashEvidenceSection.lines(evidence, format: { $0.map { fmt.string(from: $0) } ?? "—" }).joined(separator: "\n")
    }

    // MARK: Dedupe (128a)

    func testTheSamePayloadIsStoredOnceAcrossRelaunches() {
        store().ingest(crashes: [crash()], exits: [exits()])
        // A relaunch: a new store over the same file, handed the same past payloads again.
        store(at: now.addingTimeInterval(3_600)).ingest(crashes: [crash()], exits: [exits()])
        store(at: now.addingTimeInterval(7_200)).ingest(crashes: [crash()], exits: [])
        let evidence = store().load()
        XCTAssertEqual(evidence.crashes.count, 1)
        XCTAssertEqual(evidence.exits.count, 1)
        XCTAssertEqual(evidence.crashes.first?.receivedAt, now, "the first delivery is the one kept")
    }

    func testTwoIdenticalCrashesInOnePayloadAreTwoCrashes() {
        store().ingest(crashes: [crash(0), crash(1)], exits: [])
        XCTAssertEqual(store().load().crashes.count, 2)
    }

    /// Eleven crashes in one payload: ten are kept. The eleventh, delivered again at the next launch with a
    /// later receipt time, must not displace one of the ten.
    func testAPayloadThatLeftThroughTheCapIsNotTakenAgain() throws {
        let eleven = (0...CrashEvidenceStore.crashLimit).map { crash($0) }
        store().ingest(crashes: eleven, exits: [])
        let first = try Data(contentsOf: fileURL)
        XCTAssertEqual(store().load().crashes.count, CrashEvidenceStore.crashLimit)
        store(at: now.addingTimeInterval(3_600)).ingest(crashes: eleven, exits: [])
        XCTAssertEqual(try Data(contentsOf: fileURL), first, "pastDiagnosticPayloads re-delivers it: nothing changes")
    }

    /// 128k: an identical re-delivery changes nothing, for any number of crashes in the payload: the file
    /// stays byte-identical, no key is stored twice and no entry gets a new receipt time.
    func testAnIdenticalReDeliveryChangesNothingForAnyPayloadSize() throws {
        for count in [10, 260, 3_000] {
            try? FileManager.default.removeItem(at: fileURL)
            let payload = (0..<count).map { crash($0) }
            store().ingest(crashes: payload, exits: [exits()])
            let first = try Data(contentsOf: fileURL)
            for launch in 1...2 {
                store(at: now.addingTimeInterval(Double(launch) * 3_600)).ingest(crashes: payload, exits: [exits()])
                XCTAssertEqual(try Data(contentsOf: fileURL), first, "\(count) crashes, relaunch \(launch): nothing changes")
            }
            let kept = store().load().crashes
            XCTAssertEqual(kept.count, min(count, CrashEvidenceStore.crashLimit))
            XCTAssertEqual(Set(kept.map(\.key)).count, kept.count, "\(count) crashes: no key stored twice")
            XCTAssertTrue(kept.allSatisfy { $0.receivedAt == now }, "\(count) crashes: no new receipt time")
        }
    }

    /// 128k: the same payload by `didReceive` and again inside `pastDiagnosticPayloads` (with another
    /// payload, in another order) is taken once.
    func testAPayloadByCallbackAndByPastPayloadsIsTakenOnce() throws {
        let yesterday = [crash(0, windowEnd: day(-1)), crash(1, windowEnd: day(-1))]
        let before = [crash(0, windowEnd: day(-2))]
        store().ingest(crashPayloads: [yesterday], exits: [])
        store(at: now.addingTimeInterval(60)).ingest(crashPayloads: [before, yesterday], exits: [])
        let kept = store().load().crashes
        XCTAssertEqual(kept.count, 3)
        XCTAssertEqual(kept.filter { $0.windowEnd == day(-1) }.map(\.receivedAt), [now, now], "not taken again")
        XCTAssertEqual(kept.map(\.ordinal), [0, 1, 0], "newest window first, iOS's order inside it")
        let settled = try Data(contentsOf: fileURL)
        store(at: now.addingTimeInterval(120)).ingest(crashPayloads: [yesterday, before], exits: [])
        XCTAssertEqual(try Data(contentsOf: fileURL), settled)
    }

    /// 128k: a payload is remembered as ONE key, however many crashes it holds, and a re-delivery after a
    /// relaunch adds none.
    func testAPayloadIsRememberedAsOneKey() {
        store().ingest(crashPayloads: [(0..<260).map { crash($0) }], exits: [exits()])
        XCTAssertEqual(store().load().seen.count, 2, "one diagnostic payload, one metric payload")
        store(at: now.addingTimeInterval(3_600)).ingest(crashPayloads: [(0..<260).map { crash($0) }], exits: [exits()])
        XCTAssertEqual(store().load().seen.count, 2)
    }

    /// 128k: a crash already stored is never stored again, even inside a payload not seen before.
    func testACrashAlreadyStoredIsNeverStoredAgain() {
        store().ingest(crashPayloads: [[crash(0)]], exits: [])
        store(at: now.addingTimeInterval(60)).ingest(crashPayloads: [[crash(0), crash(1)]], exits: [])
        let kept = store().load().crashes
        XCTAssertEqual(kept.map(\.ordinal), [0, 1])
        XCTAssertEqual(Set(kept.map(\.key)).count, 2)
        XCTAssertEqual(kept.first?.receivedAt, now)
    }

    // MARK: Caps and expiry (128d)

    func testAtMostTenCrashesTheNewestKept() {
        let crashes = (0..<14).map { crash(0, windowEnd: day(-Double($0) - 1)) }
        store().ingest(crashes: crashes, exits: [])
        let kept = store().load().crashes
        XCTAssertEqual(kept.count, 10)
        XCTAssertEqual(kept.map(\.windowEnd), (0..<10).map { day(-Double($0) - 1) }, "newest first, the four oldest gone")
    }

    func testAtMostFourteenExitRowsTheNewestKept() {
        let rows = (0..<20).map { exits(windowEnd: day(-Double($0) - 1)) }
        store().ingest(crashes: [], exits: rows)
        let kept = store().load().exits
        XCTAssertEqual(kept.count, 14)
        XCTAssertEqual(kept.last?.windowEnd, day(-14))
    }

    func testNothingOlderThanThirtyDays() {
        store().ingest(crashes: [crash(windowEnd: day(-31)), crash(1, windowEnd: day(-29))],
                       exits: [exits(windowEnd: day(-31)), exits(windowEnd: day(-29))])
        var evidence = store().load()
        XCTAssertEqual(evidence.crashes.map(\.windowEnd), [day(-29)])
        XCTAssertEqual(evidence.exits.map(\.windowEnd), [day(-29)])
        // Two days later the stored entries are 31 days old: any ingest drops them.
        store(at: day(2)).ingest(crashes: [], exits: [exits(windowEnd: day(1))])
        evidence = store().load()
        XCTAssertTrue(evidence.crashes.isEmpty)
        XCTAssertEqual(evidence.exits.map(\.windowEnd), [day(1)])
    }

    func testTheTotalSizeCapDropsTheOldestCrashFirst() throws {
        let deep = deepStack(frames: 64)
        let crashes = (0..<5).map { crash($0, windowEnd: day(-Double($0) - 1), stack: deep) }
        let one = try JSONEncoder().encode(CrashEvidenceStore.stored(crashes[0], receivedAt: now)).count
        store(sizeCap: one * 3).ingest(crashes: crashes, exits: [exits()])
        let data = try Data(contentsOf: fileURL)
        XCTAssertLessThanOrEqual(data.count, one * 3)
        let kept = store().load()
        XCTAssertGreaterThan(kept.crashes.count, 0)
        XCTAssertLessThan(kept.crashes.count, 5, "the cap is applied")
        XCTAssertEqual(kept.crashes.first?.windowEnd, day(-1), "the newest crash survives")
        XCTAssertEqual(kept.exits.count, 1, "exit rows go only after every crash")
    }

    // MARK: A file that can't be trusted (128d)

    func testACorruptFileReadsAsEmptyAndTheNextDeliveryReplacesIt() throws {
        try Data("{\"version\":1,\"crashes\":[{\"key\":".utf8).write(to: fileURL)
        XCTAssertEqual(store().load(), CrashEvidence(), "unreadable reads as empty, no throw")
        XCTAssertTrue(section(store().load()).contains("None delivered."))
        store().ingest(crashes: [crash()], exits: [])
        XCTAssertEqual(store().load().crashes.count, 1)
    }

    func testAFileCutByAKilledWriteReadsAsEmptyAndRecovers() throws {
        store().ingest(crashes: [crash()], exits: [])
        let whole = try Data(contentsOf: fileURL)
        // A non-atomic write killed halfway would leave this; the atomic write never does.
        try whole.prefix(whole.count / 2).write(to: fileURL)
        XCTAssertEqual(store().load(), CrashEvidence())
        // A temporary file left by a killed atomic write is not the store.
        try Data("partial".utf8).write(to: folder.appendingPathComponent(".dat.nosync1234.tmp"))
        store().ingest(crashes: [crash()], exits: [exits()])
        let evidence = store().load()
        XCTAssertEqual(evidence.crashes.count, 1)
        XCTAssertEqual(evidence.exits.count, 1)
    }

    func testAFileThatCantBeReadIsNeverOverwritten() throws {
        store().ingest(crashes: [crash()], exits: [])
        let before = try Data(contentsOf: fileURL)
        // Before the first unlock the file exists but can't be read.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL.path)
        try XCTSkipIf((try? Data(contentsOf: fileURL)) != nil, "this runner can read a 000 file")
        XCTAssertEqual(store().load(), CrashEvidence())
        store().ingest(crashes: [crash(1, windowEnd: day(-2))], exits: [exits()])
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path)
        XCTAssertEqual(try Data(contentsOf: fileURL), before)
    }

    // MARK: What a crash keeps (128b)

    func testACrashKeepsTheDecidedFieldsCrashedThreadFirst() throws {
        var values = crash()
        values.exceptionCode = 0xdead10cc
        values.objcExceptionName = "NSInvalidArgumentException"
        values.objcExceptionClass = "NSException"
        store().ingest(crashes: [values], exits: [])
        let stored = try XCTUnwrap(store().load().crashes.first)
        XCTAssertEqual(stored.windowEnd, day(-1))
        XCTAssertEqual(stored.receivedAt, now)
        XCTAssertEqual(stored.appVersion, "1.0.6")
        XCTAssertEqual(stored.appBuild, "113")
        XCTAssertEqual(stored.osVersion, "iPhone OS 27.3 (24D00)")
        XCTAssertEqual(stored.exceptionType, 10)
        XCTAssertEqual(stored.exceptionCode, "0xdead10cc")
        XCTAssertEqual(stored.signal, 9)
        XCTAssertEqual(stored.terminationReason, "Namespace RUNNINGBOARD, Code 0xdead10cc")
        XCTAssertEqual(stored.objcExceptionName, "NSInvalidArgumentException")
        XCTAssertEqual(stored.objcExceptionClass, "NSException")
        XCTAssertEqual(stored.threads.count, 2)
        XCTAssertTrue(stored.threads[0].crashed, "the attributed thread comes first")
        XCTAssertEqual(stored.threads[0].frames, [
            StoredFrame(binary: "OpenCircuit", uuid: appUUID, offset: 0x1a2b, address: 0x1_0000_1a2b),
            StoredFrame(binary: "libswiftCore.dylib", uuid: libUUID, offset: 0x10, address: 0x1_0000_0010),
        ])
        XCTAssertFalse(stored.threads[1].crashed)
        XCTAssertTrue(stored.stackComplete)
    }

    /// Exactly these keys reach the file: a new field (an exception message, a VM region, a device
    /// type) fails here.
    func testOnlyTheDecidedFieldsReachTheFile() throws {
        var values = crash()
        values.objcExceptionName = "NSRangeException"
        values.objcExceptionClass = "NSException"
        store().ingest(crashes: [values], exits: [exits()])
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["version", "crashes", "exits", "seen"])
        let crashJSON = try XCTUnwrap((json["crashes"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(crashJSON.keys), ["key", "ordinal", "receivedAt", "windowStart", "windowEnd", "appVersion", "appBuild",
                                             "osVersion", "exceptionType", "exceptionCode", "signal", "terminationReason",
                                             "objcExceptionName", "objcExceptionClass", "threads", "threadsNotKept",
                                             "stackComplete"])
        let thread = try XCTUnwrap((crashJSON["threads"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(thread.keys), ["crashed", "frames", "framesNotKept"])
        let frame = try XCTUnwrap((thread["frames"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(frame.keys), ["binary", "uuid", "offset", "address"], "128m: the address too; no sample count")
        let exit = try XCTUnwrap((json["exits"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(exit.keys), ["key", "receivedAt", "windowStart", "windowEnd", "appVersion", "appBuild",
                                        "includesMultipleVersions", "background", "foreground"])
    }

    /// The adapter is the only code that touches an `MXCrashDiagnosticObjectiveCExceptionReason`: it reads
    /// the name and the class, never the composed message, its format string or its arguments, and never
    /// the virtual memory region text.
    func testTheExceptionMessageIsNeverRead() throws {
        let code = try codeLines("OpenCircuit/Observability/CrashEvidenceCapture.swift")
        XCTAssertTrue(code.contains("exceptionReason?.exceptionName"))
        XCTAssertTrue(code.contains("exceptionReason?.className"))
        for forbidden in ["composedMessage", "formatString", "arguments", "virtualMemoryRegionInfo",
                          "dictionaryRepresentation", "deviceType", "regionFormat", "bundleIdentifier"] {
            XCTAssertFalse(code.contains(forbidden), "the adapter must not read \(forbidden)")
        }
    }

    /// The crashed build is the diagnostic's own: nothing in this code reads the running app's version.
    func testTheCrashedBuildIsTheDiagnosticsNeverTheRunningBuild() throws {
        for file in ["OpenCircuit/Observability/CrashEvidenceCapture.swift", "OpenCircuit/Observability/CrashEvidenceStore.swift"] {
            let code = try codeLines(file)
            for forbidden in ["Bundle.main", "CFBundleVersion", "CFBundleShortVersionString", "infoDictionary"] {
                XCTAssertFalse(code.contains(forbidden), "\(file) must not read \(forbidden)")
            }
        }
        XCTAssertTrue(try codeLines("OpenCircuit/Observability/CrashEvidenceCapture.swift")
            .contains("appBuild: crash.metaData.applicationBuildVersion"))
        store().ingest(crashes: [crash(build: "113"), crash(1, build: nil)], exits: [exits(build: nil)])
        let text = section(store().load())
        XCTAssertTrue(text.contains("crashed app: 1.0.6 (build 113)"), text)
        XCTAssertTrue(text.contains("crashed app: 1.0.6 (build ?)"), "an unknown build stays unknown: \(text)")
        XCTAssertTrue(text.contains("app 1.0.6 (build ?)"), text)
    }

    func testAPayloadWithEveryOptionalMissingIsKeptAndShown() throws {
        let bare = CrashReportValues(ordinal: 0, windowStart: day(-2), windowEnd: day(-1), appVersion: nil, appBuild: nil,
                                     osVersion: nil, exceptionType: nil, exceptionCode: nil, signal: nil,
                                     terminationReason: nil, objcExceptionName: nil, objcExceptionClass: nil, callStackJSON: nil)
        let bareExit = ExitReportValues(windowStart: day(-2), windowEnd: day(-1), appVersion: nil, appBuild: nil,
                                        includesMultipleVersions: false, background: [:], foreground: [:])
        store().ingest(crashes: [bare], exits: [bareExit])
        let evidence = store().load()
        let stored = try XCTUnwrap(evidence.crashes.first)
        XCTAssertNil(stored.appBuild)
        XCTAssertTrue(stored.threads.isEmpty)
        XCTAssertFalse(stored.stackComplete)
        XCTAssertEqual(evidence.exits.count, 1)
        let text = section(evidence)
        XCTAssertTrue(text.contains("crashed app: ? (build ?) · OS ?"), text)
        XCTAssertTrue(text.contains("exception type ? · exception code ? · signal ?"), text)
        XCTAssertTrue(text.contains("termination reason: (none given)"), text)
        XCTAssertTrue(text.contains("call stack: not given or unreadable"), text)
        XCTAssertTrue(text.contains("background: none counted"), text)
        XCTAssertFalse(text.contains("Objective-C exception"), text)
    }

    // MARK: The call stack tree (128b, 128g)

    /// `frames + 1` frames, each nesting its caller under `subFrames`; offsets count up from the crash.
    private func deepStack(frames: Int) -> Data {
        var parts = (0..<frames).map {
            "{\"binaryName\":\"OpenCircuit\",\"binaryUUID\":\"\(appUUID)\",\"offsetIntoBinaryTextSegment\":\($0),\"subFrames\":["
        }
        parts.append(frameJSON("OpenCircuit", appUUID, frames))
        parts.append(String(repeating: "]}", count: frames))
        return Data(("{\"callStacks\":[{\"threadAttributed\":true,\"callStackRootFrames\":[" + parts.joined() + "]}]}").utf8)
    }

    func testADeepStackIsReadAndCapped() {
        // 5 001 nested frames: far past JSONSerialization's nesting limit.
        let result = CallStackTreeParser.parse(deepStack(frames: 5_000))
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.threads.count, 1)
        XCTAssertEqual(result.threads[0].frames.count, CallStackTreeParser.framesPerThread)
        XCTAssertEqual(result.threads[0].frames.map(\.offset), (0..<64).map { UInt64($0) }, "the frames nearest the crash")
        XCTAssertEqual(result.threads[0].framesNotKept, 5_001 - 64)
        store().ingest(crashes: [crash(stack: deepStack(frames: 5_000))], exits: [])
        XCTAssertTrue(section(store().load()).contains("(4937 more frames not kept)"))
    }

    func testAFrameKeepsItsKnownFieldsWhenOthersAreMissing() {
        let json = Data("""
        {"callStacks":[{"callStackRootFrames":[
          {"subFrames":[{"binaryName":"libdispatch.dylib","futureKey":{"a":[1,2]}}],"offsetIntoBinaryTextSegment":4096},
          {"binaryUUID":"\(appUUID)","offsetIntoBinaryTextSegment":"not a number"}
        ]}]}
        """.utf8)
        let result = CallStackTreeParser.parse(json)
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.threads.first?.frames, [StoredFrame(binary: nil, uuid: nil, offset: 4096),
                                                      StoredFrame(binary: "libdispatch.dylib", uuid: nil, offset: nil),
                                                      StoredFrame(binary: nil, uuid: appUUID, offset: nil)])
        XCTAssertEqual(result.threads.first?.crashed, false)
    }

    func testAStackThatBreaksOffKeepsTheFramesReadBeforeTheBreak() {
        let whole = String(decoding: twoThreadTree, as: UTF8.self)
        let cut = String(whole.prefix(whole.range(of: "libswiftCore")!.lowerBound.utf16Offset(in: whole)))
        let result = CallStackTreeParser.parse(Data(cut.utf8))
        XCTAssertFalse(result.complete)
        XCTAssertEqual(result.threads.first?.frames.first,
                       StoredFrame(binary: "OpenCircuit", uuid: appUUID, offset: 0x1a2b, address: 0x1_0000_1a2b))
        for junk in ["", "[]", "null", "{{", "\"text\"", "{\"callStacks\":7}", "}"] {
            _ = CallStackTreeParser.parse(Data(junk.utf8))
        }
        XCTAssertFalse(CallStackTreeParser.parse(Data("[]".utf8)).complete)
        XCTAssertTrue(CallStackTreeParser.parse(Data("{}".utf8)).threads.isEmpty)
    }

    func testAtMostSixThreadsTheCrashedOneFirst() {
        let threads = (0..<9).map { "{\"threadAttributed\":\($0 == 7),\"callStackRootFrames\":[\(frameJSON("T\($0)", libUUID, $0))]}" }
        let result = CallStackTreeParser.parse(Data("{\"callStacks\":[\(threads.joined(separator: ","))]}".utf8))
        XCTAssertEqual(result.threads.count, CallStackTreeParser.threadLimit)
        XCTAssertEqual(result.threads.map { $0.frames.first?.binary }, ["T7", "T0", "T1", "T2", "T3", "T4"])
        XCTAssertEqual(result.threadsNotKept, 3)
    }

    func testNoFilePathIsKept() {
        XCTAssertEqual(CrashText.binaryName("/private/var/containers/Bundle/Application/0000/OpenCircuit.app/OpenCircuit"),
                       "OpenCircuit")
        let reason = CrashText.terminationReason(
            "Namespace DYLD, Code 1 Library missing | Library not loaded: @rpath/Lib.framework/Lib | Referenced from: /private/var/containers/Bundle/Application/0000/OpenCircuit.app/OpenCircuit")
        XCTAssertEqual(reason, "Namespace DYLD, Code 1 Library missing | Library not loaded: <path>", "128j: the path runs to the end")
        XCTAssertEqual(CrashText.uuid("1111aaaa-22 /x"), "1111AAAA-22")
        XCTAssertEqual(CrashText.terminationReason(String(repeating: "x ", count: 500))?.count, 401)
    }

    /// 128j: everything from the first word holding a `/` to the end of the text is one `<path>`; words
    /// split on any whitespace, a no-break space and a line break included.
    func testEverythingFromThePathOnIsOnePath() {
        let cases: [(String, String)] = [
            ("Namespace DYLD, Code 1 Library missing | Referenced from: /private/var/mobile/Containers/Data/Application/0000/Documents/Jane Doe heart log.csv",
             "Namespace DYLD, Code 1 Library missing | Referenced from: <path>"),
            ("file at\u{00A0}/var/mobile/Jane Smith", "file at <path>"),
            ("Referenced from: /var/mobile/Documents/a|b Jane Roe.csv | Reason: tried", "Referenced from: <path>"),
            ("Library not loaded:\n/var/mobile/Documents/Jane\nDoe.csv\nmore", "Library not loaded: <path>"),
        ]
        for (input, expected) in cases {
            let reason = CrashText.terminationReason(input)
            XCTAssertEqual(reason, expected)
            for name in ["Jane", "Doe", "Smith", "Roe", "heart"] {
                XCTAssertFalse(reason?.contains(name) ?? false, "\(name) survived in \(reason ?? "nil")")
            }
        }
        let watchdog = "Namespace SPRINGBOARD, Code 0x8badf00d scene-update watchdog transgression: app<com.example.app(1234)>:567 exhausted real (wall clock) time allowance of 10.00 seconds"
        XCTAssertEqual(CrashText.terminationReason(watchdog), watchdog, "a reason without a path is kept whole")
    }

    // MARK: Background exits (128c)

    func testExitRowsKeepNonZeroCountsAndAreNeverAddedUp() {
        store().ingest(crashes: [], exits: [exits(windowEnd: day(-1)),
                                            exits(windowEnd: day(-1.5), background: [.memoryPressure: 5, .watchdog: 1])])
        let evidence = store().load()
        XCTAssertEqual(evidence.exits.count, 2, "overlapping windows stay two rows")
        XCTAssertEqual(evidence.exits[0].background, [ExitCount(reason: .memoryPressure, count: 2),
                                                      ExitCount(reason: .suspendedWithLockedFile, count: 1)])
        XCTAssertEqual(evidence.exits[0].foreground, [ExitCount(reason: .normal, count: 3)])
        let text = section(evidence)
        XCTAssertTrue(text.contains("background: memoryPressure=2 suspendedWithLockedFile=1"), text)
        XCTAssertTrue(text.contains("background: memoryPressure=5 watchdog=1"), text)
        XCTAssertFalse(text.contains("memoryPressure=7"), "never summed across payloads")
        XCTAssertFalse(text.contains("normal=0"))
    }

    func testCrashesAndExitsAreShownSideBySideNotMerged() {
        store().ingest(crashes: [], exits: [exits()])
        var text = section(store().load())
        XCTAssertTrue(text.contains("Crash reports: none delivered."), text)
        XCTAssertTrue(text.contains("Exit counts by reason"), text)
        store().ingest(crashes: [crash()], exits: [])
        text = section(store().load())
        XCTAssertTrue(text.contains("Crash reports (1, newest first"), text)
        XCTAssertTrue(text.contains("Exit counts by reason"), text)
    }

    // MARK: The export (128e)

    func testTheEmptyWordingNeverSaysTheAppHasntCrashed() {
        let text = section(CrashEvidence())
        XCTAssertTrue(text.hasPrefix("# Crashes and background exits\n"), text)
        XCTAssertTrue(text.contains("None delivered."), text)
        XCTAssertTrue(text.contains("iOS doesn't always deliver them."), text)
        for claim in ["hasn't crashed", "has not crashed", "no crashes", "didn't crash", "did not crash", "never crashed", "crash-free"] {
            XCTAssertFalse(text.lowercased().contains(claim), "the section must not claim \(claim)")
        }
    }

    func testTheSectionCarriesWhatSymbolicationNeeds() {
        store().ingest(crashes: [crash()], exits: [])
        let text = section(store().load())
        XCTAssertTrue(text.contains("exception type 10 (EXC_CRASH) · exception code 0x0 · signal 9 (SIGKILL)"), text)
        XCTAssertTrue(text.contains("thread 1 (crashed), 2 frames:"), text)
        XCTAssertTrue(text.contains("#0 OpenCircuit \(appUUID) +0x1a2b addr=0x100001a2b"), text)
        XCTAssertTrue(text.contains("#1 libswiftCore.dylib \(libUUID) +0x10 addr=0x100000010"), text)
        XCTAssertTrue(text.contains("window 2026-11-18 12:00 → 2026-11-19 12:00 · received 2026-11-20 12:00"), text)
    }

    @MainActor func testTheStrapReportCarriesTheSection() {
        store().ingest(crashes: [crash()], exits: [exits()])
        let suite = "CrashEvidenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let report = DiagnosticsReport.buildForStrap(firmware: nil, hardware: nil, observability: ObservabilityStore(defaults),
                                                     focusDefaults: defaults, crashEvidence: store(), timeZone: utc, now: now)
        XCTAssertTrue(report.contains("\n# Crashes and background exits\n"), report)
        XCTAssertTrue(report.contains("#0 OpenCircuit \(appUUID) +0x1a2b"), report)
        XCTAssertTrue(report.contains("background: memoryPressure=2 suspendedWithLockedFile=1"), report)
        XCTAssertTrue(report.contains("It holds no health values and no device identifiers."))

        let empty = DiagnosticsReport.buildForStrap(firmware: nil, hardware: nil, observability: ObservabilityStore(defaults),
                                                    focusDefaults: defaults,
                                                    crashEvidence: CrashEvidenceStore(fileURL: folder.appendingPathComponent("none.json")),
                                                    timeZone: utc, now: now)
        XCTAssertTrue(empty.contains("# Crashes and background exits\n  As iOS delivered them"), empty)
        XCTAssertTrue(empty.contains("None delivered."), empty)
    }

    /// The ring's report needs a live `RingSession` (a `CBPeripheral`), so its section is pinned in the
    /// source: the same call as the strap's, before the raw-frame capture that ends the report.
    func testTheRingReportCarriesTheSection() throws {
        let code = try codeLines("OpenCircuit/Diagnostics/DiagnosticsReport.swift")
        let ring = try XCTUnwrap(code.range(of: "static func build(session:"))
        let strap = try XCTUnwrap(code.range(of: "static func buildForStrap("))
        let ringBody = String(code[ring.upperBound..<strap.lowerBound])
        let call = try XCTUnwrap(ringBody.range(of: "CrashEvidenceSection.lines(crashEvidence.load()"))
        let frames = try XCTUnwrap(ringBody.range(of: "# Raw-frame capture"))
        XCTAssertLessThan(call.lowerBound, frames.lowerBound, "before the raw-frame capture")
        XCTAssertTrue(ringBody.contains("crashEvidence: CrashEvidenceStore = .shared"))
        let strapBody = String(code[strap.upperBound...])
        XCTAssertTrue(strapBody.contains("CrashEvidenceSection.lines(crashEvidence.load()"))
    }

    /// 128l: readable after the first unlock. `.completeFileProtection` would make every delivery to a
    /// locked phone hit the unreadable branch and be dropped.
    func testTheFileIsReadableAfterTheFirstUnlock() throws {
        let code = try codeLines("OpenCircuit/Observability/CrashEvidenceStore.swift")
        XCTAssertTrue(code.contains("try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])"))
        XCTAssertEqual(code.components(separatedBy: ".write(to:").count, 2, "the store writes in one place")
        XCTAssertEqual(code.components(separatedBy: ".completeFileProtection").count,
                       code.components(separatedBy: ".completeFileProtectionUntilFirstUserAuthentication").count,
                       "no other protection class")
    }

    // MARK: Registration (128a) and the reset inventory (128d)

    /// The subscriber is added in `didFinishLaunching` on every launch: before the first `return`, outside
    /// any condition, so background launches add it too.
    func testTheSubscriberIsAddedInDidFinishLaunching() throws {
        let code = try codeLines("OpenCircuit/AppDelegate.swift")
        let start = try XCTUnwrap(code.range(of: "didFinishLaunchingWithOptions"))
        let body = code[start.upperBound...]
        let ret = try XCTUnwrap(body.range(of: "return true"))
        let launch = String(body[..<ret.lowerBound])
        let line = try XCTUnwrap(launch.split(separator: "\n").first { $0.contains("CrashEvidenceCapture.shared.start()") })
        XCTAssertEqual(line.trimmingCharacters(in: .whitespaces), "CrashEvidenceCapture.shared.start()",
                       "a statement of its own, at the body's top level")
        XCTAssertTrue(line.hasPrefix("        C"), "indented at the function body's level, not inside a block")
        XCTAssertEqual(code.components(separatedBy: "CrashEvidenceCapture.shared.start()").count, 2, "added in one place")

        let capture = try codeLines("OpenCircuit/Observability/CrashEvidenceCapture.swift")
        XCTAssertTrue(capture.contains("MXMetricManager.shared.add(self)"))
        let async = try XCTUnwrap(capture.range(of: "queue.async"))
        let past = try XCTUnwrap(capture.range(of: "pastDiagnosticPayloads"))
        XCTAssertLessThan(async.lowerBound, past.lowerBound, "past payloads are read off the main thread")
        XCTAssertTrue(capture.contains("manager.pastPayloads"))
    }

    /// Kept by Reset sync state: it is evidence, and it decides nothing about when a sync runs.
    func testResetSyncStateKeepsTheFile() throws {
        let reset = try String(contentsOf: sourceURL("OpenCircuit/Troubleshooting/SyncStateReset.swift"), encoding: .utf8)
        XCTAssertTrue(reset.contains("crash-and-exit-reports.v1.json"), "named in the inventory")
        let code = try codeLines("OpenCircuit/Troubleshooting/SyncStateReset.swift")
        XCTAssertFalse(code.contains("CrashEvidence"), "the reset never touches it")
        XCTAssertFalse(code.contains("removeItem"), "the reset deletes no file")
    }

    // MARK: Helpers

    private func sourceURL(_ relative: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(relative)
    }

    /// The file with every `//` line removed.
    private func codeLines(_ relative: String) throws -> String {
        try String(contentsOf: sourceURL(relative), encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
}
