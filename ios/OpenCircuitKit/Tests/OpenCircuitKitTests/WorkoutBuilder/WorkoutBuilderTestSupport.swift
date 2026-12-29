import Foundation
@testable import OpenCircuitKit

enum WorkoutBuilderFixture {
    /// The repo's ios/ExerciseLibrary folder: the files the app ships.
    static var libraryURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // -> WorkoutBuilder
            .deletingLastPathComponent() // -> OpenCircuitKitTests
            .deletingLastPathComponent() // -> Tests
            .deletingLastPathComponent() // -> OpenCircuitKit
            .deletingLastPathComponent() // -> ios
            .appendingPathComponent("ExerciseLibrary", isDirectory: true)
    }

    static let bankData: Data = try! Data(contentsOf: libraryURL.appendingPathComponent("bank.json"))
    static let bank: ExerciseBank = try! ExerciseBank.decode(bankData)
    static var exercises: [Exercise] { bank.exercises }
    static var byId: [String: Exercise] { bank.byId }

    /// Every subset of the eight gear values: 256.
    static let allGearSets: [Set<Gear>] = (0..<(1 << Gear.allCases.count)).map { mask in
        Set(Gear.allCases.enumerated().compactMap { mask & (1 << $0.offset) != 0 ? $0.element : nil })
    }

    /// Nothing, each area, and every pair: 37.
    static let skipSets: [Set<BodyArea>] = {
        var out: [Set<BodyArea>] = [[]]
        let all = BodyArea.allCases
        for a in all { out.append([a]) }
        for i in 0..<all.count { for j in (i + 1)..<all.count { out.append([all[i], all[j]]) } }
        return out
    }()
}
