import XCTest
@testable import OpenCircuitKit

/// Decision 133l: equipment counts only when the message names it, and a message the model refuses is
/// read by Swift alone, strictly where something hurts.
final class WorkoutRequestPlainReadingTests: XCTestCase {
    private func gear(_ m: String) -> Set<Gear>? { WorkoutRequestReadingGlue.namedGear(in: m) }

    func testEquipmentNobodyNamedIsNil() {
        for m in ["chest day", "full body, 45 minutes", "surprise me", "give me an upper body workout focusing on pull exercises",
                  "upper body with rows and pull ups", "bench press and overhead press", "leg workout focused on hamstrings",
                  "30 minutes", "Brusttag", "Bankdrücken", "haut du corps, surtout du tirage", "home gym, 20 min", "without dumbbells",
                  "husband and wife workout", "abandon", "barely awake"] {
            XCTAssertNil(gear(m), m)
        }
    }

    func testNamedEquipmentInSixLanguages() {
        let cases: [(String, Set<Gear>)] = [
            ("40 min, just dumbbells, my shoulder's been bugging me", [.dumbbells]), ("dumbells only", [.dumbbells]),
            ("chest and triceps, barbell and bench, 50 min", [.barbell, .bench]), ("with a pull-up bar", [.pullUpBar]),
            ("full body with a kettlebell and a pull up bar", [.kettlebell, .pullUpBar]), ("light, with bands", [.bands]),
            ("cables and machines", [.cables, .machines]), ("legs day at the gym, go hard", Set(Gear.allCases)),
            ("30 Minuten mit Kurzhanteln, mein Knie tut weh", [.dumbbells]), ("Langhantel und Bank", [.barbell, .bench]),
            ("Oberkörper im Fitnessstudio", Set(Gear.allCases)), ("Klimmzugstange", [.pullUpBar]),
            ("piernas con barra, media hora", [.barbell]), ("espalda con barra fija", [.pullUpBar]), ("mancuernas y banco", [.dumbbells, .bench]),
            ("20 minutes avec des élastiques", [.bands]), ("haltères et banc", [.dumbbells, .bench]),
            ("40 minuti con kettlebell", [.kettlebell]), ("manubri e panca", [.dumbbells, .bench]),
            ("costas e bíceps com halteres", [.dumbbells]), ("treino na academia", Set(Gear.allCases)),
            ("no machines, just dumbbells", [.dumbbells]),
        ]
        for (m, want) in cases { XCTAssertEqual(gear(m), want, m) }
        for m in ["no equipment", "bodyweight only", "ohne Geräte", "sin equipo", "sans matériel", "addominali, niente attrezzi", "sem equipamento"] {
            XCTAssertEqual(gear(m), [], m)
        }
    }

    func testABenchAloneIsAddedToWhatThePersonHas() {
        let current = WorkoutRequest(gear: [.dumbbells], focus: .push)
        XCTAssertEqual(WorkoutRequestReading(gear: [.bench]).applied(to: current).gear, [.dumbbells, .bench])
        XCTAssertEqual(WorkoutRequestReading(gear: [.barbell]).applied(to: current).gear, [.barbell])
    }

    func testARefusedMessageIsReadBySwift() async {
        struct Refusing: WorkoutRequestReader {
            struct Refused: Error {}
            func read(prompt: String) async throws -> WorkoutRequestReading { throw Refused() }
        }
        func read(_ m: String) async -> WorkoutRequestReading? {
            guard case .success(let r) = await WorkoutRequestReadingGlue.read(m, with: Refusing()) else { return nil }
            return r
        }
        var r = await read("30 min, dumbbells, skip shoulder")
        XCTAssertEqual(r, WorkoutRequestReading(minutes: 30, gear: [.dumbbells], skipped: [.shoulder]))
        r = await read("give me an upper body workout focusing on pull exercises")
        XCTAssertEqual(r, WorkoutRequestReading(focus: .pull))
        r = await read("chest, my elbow is sore")
        XCTAssertEqual(r, WorkoutRequestReading(focus: .push, emphasis: .chest, skipped: [.elbow]))
        r = await read("back and biceps, my knees hurt")
        XCTAssertEqual(r, WorkoutRequestReading(focus: .pull, skipped: [.knee]))
        r = await read("legs but my lower back is tight")
        XCTAssertEqual(r, WorkoutRequestReading(focus: .lowerBody, skipped: [.lowerBack]))
        r = await read("pecho y hombros con barra, 45 min")
        XCTAssertEqual(r, WorkoutRequestReading(minutes: 45, gear: [.barbell], focus: .push))
        r = await read("Beintag, mein Knie tut weh")
        XCTAssertEqual(r, WorkoutRequestReading(focus: .lowerBody, skipped: [.knee]))
        r = await read("upper body, no pulling")
        XCTAssertEqual(r?.focus, .push)
        XCTAssertNil(r?.skipped)
        // Something hurts and Swift can't tell what: nothing is read, rather than half of it.
        r = await read("legs, my Achilles hurts")
        XCTAssertNil(r)
        r = await read("whatever you think")
        XCTAssertNil(r)
    }

    /// 133n: a sore area the message names is skipped whatever the model made of it.
    func testNamedSoreAreasAreAlwaysSkipped() {
        func skips(_ m: String, _ model: [(area: BodyArea, quote: String)] = []) -> Set<BodyArea> {
            WorkoutRequestReadingGlue.skips(model: model, in: m)
        }
        XCTAssertEqual(skips("40 minuti con kettlebell, ho male al gomito", [(.wrist, "ho male al gomito")]), [.elbow])
        XCTAssertEqual(skips("treino de 50 minutos na academia, poupar o tornozelo e o quadril", [(.ankle, "poupar o tornozelo")]), [.ankle, .hip])
        XCTAssertEqual(skips("Ganzkörper ohne Geräte, Handgelenk schonen"), [.wrist])
        XCTAssertEqual(skips("legs, my Achilles hurts", [(.ankle, "my Achilles hurts")]), [.ankle], "the model places what the lists can't")
        XCTAssertEqual(skips("chest day", [(.shoulder, "my shoulder hurts")]), [], "a quote that isn't there")
        // Training a muscle is never a reason to skip it.
        for m in ["leg workout focused on hamstrings", "back and biceps", "chest and shoulders, no equipment", "glutes and back",
                  "my knees hurt, train back and shoulders", "my knee hurts, shoulders and triceps", "my knees hurt so back and biceps", "my knee hurts and I want to train shoulders", "shoulders and triceps", "Rücken und Schultern", "back day but keep it short"] {
            XCTAssertTrue(skips(m).isSubset(of: [.knee]), "\(m): \(skips(m))")
        }
    }

    /// "My shoulder is acting up" says sore without any word that was in the lists; a message the
    /// model refuses must still skip the shoulder (steer 2026-12-30).
    func testAShoulderActingUpIsASoreShoulder() throws {
        XCTAssertEqual(WorkoutRequestReadingGlue.skips(model: [], in: "my shoulder is acting up"), [.shoulder])
        let reading = try XCTUnwrap(WorkoutRequestReadingGlue.plainReading(
            of: "40 min, just dumbbells, my shoulder is acting up"))
        XCTAssertEqual(reading.skipped, [.shoulder])
        XCTAssertEqual(reading.gear, [.dumbbells])
        XCTAssertEqual(reading.minutes, 40)
    }

    func testNamedAbsAreInThePlan() throws {
        let url = try XCTUnwrap(Self.bankURL)
        let bank = try ExerciseBank.decode(Data(contentsOf: url)).exercises
        let byId = Dictionary(uniqueKeysWithValues: bank.map { ($0.id, $0) })
        for (message, focus) in [("arms and abs", WorkoutFocus.upperBody), ("legs and abs", .lowerBody), ("chest and core", .push)] {
            let reading = try XCTUnwrap(WorkoutRequestReadingGlue.plainReading(of: message))
            XCTAssertEqual(reading.focus, focus, message)
            XCTAssertEqual(reading.wantsCore, true, message)
            for minutes in [20, 30, 40, 60] {
                for seed in UInt64(1)...20 {
                    let r = reading.applied(to: WorkoutRequest(minutes: minutes, gear: [.dumbbells]))
                    guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: seed) else {
                        return XCTFail("expected a workout")
                    }
                    XCTAssertEqual(items.filter { byId[$0.exerciseId]?.slot == .core }.count, 1, "\(message) \(minutes)")
                    XCTAssertEqual(byId[items.last!.exerciseId]?.slot, .core, "last")
                }
            }
        }
        // A core day and a message without abs don't carry it, and it stays out of saved requests.
        XCTAssertNil(WorkoutRequestReadingGlue.plainReading(of: "abs")?.wantsCore)
        XCTAssertNil(WorkoutRequestReadingGlue.plainReading(of: "arms, no abs")?.wantsCore)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(WorkoutRequest()), as: UTF8.self).contains("wantsCore"))
    }

    private static var bankURL: URL? {
        var dir = URL(fileURLWithPath: #filePath)
        while dir.path != "/" {
            dir.deleteLastPathComponent()
            let file = dir.appendingPathComponent("ExerciseLibrary/bank.json")
            if FileManager.default.fileExists(atPath: file.path) { return file }
        }
        return nil
    }

    /// The reading never trains what it skips.
    func testKneeRaisesAreNotASoreKnee() {
        XCTAssertNil(WorkoutRequestReadingGlue.plainReading(of: "core with hanging knee raises")?.skipped)
        XCTAssertNil(WorkoutRequestReadingGlue.plainReading(of: "shoulder press and rows")?.skipped)
    }
}
