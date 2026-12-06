#if os(macOS)
import Foundation
import XCTest
@testable import KanaKanjiConverterModule

final class NagamochiCorrectionHistoryTests: XCTestCase {
    func testReopenSelectUpdateAndClear() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = root.appendingPathComponent("model")
        let backend = root.appendingPathComponent("backend")
        try Data([1]).write(to: model)
        try Data([2]).write(to: backend)
        func reopen() throws -> NagamochiCorrectionHistory {
            try NagamochiCorrectionHistory(root: root, model: model, library: backend)
        }

        let a = try XCTUnwrap(NagamochiCorrectionTerm(reading: "かたがく", surface: "型学"))
        let b = try XCTUnwrap(NagamochiCorrectionTerm(reading: "カタガク", surface: "方学"))
        let unrelated = try XCTUnwrap(NagamochiCorrectionTerm(reading: "テスト", surface: "試験"))
        let contextA = NagamochiCorrectionHistory.Context(.v3(.init(leftSideContext: "模型の製図")))
        let contextB = NagamochiCorrectionHistory.Context(.v3(.init(leftSideContext: "授業の調査")))
        let original = try reopen()
        try original.store(term: a, aliases: [], context: contextA, state: Data([3]), position: 5)
        try original.store(term: b, aliases: [], context: contextB, state: Data([4]), position: 7)
        let restored = try reopen()

        let first = try XCTUnwrap(restored.select(matching: [b], context: contextA))
        XCTAssertEqual(first.term, a)
        XCTAssertEqual(restored.load(first), Data([3]))
        let second = try XCTUnwrap(restored.select(matching: [a], context: contextB))
        XCTAssertEqual(second.term, b)
        XCTAssertNil(restored.select(matching: [unrelated], context: contextA))

        try original.store(term: a, aliases: [], context: contextA, state: Data([5]), position: 10)
        restored.refresh()
        let updated = try XCTUnwrap(restored.select(matching: [a], context: contextA))
        XCTAssertEqual(updated.position, 10)
        XCTAssertNil(restored.load(first))
        XCTAssertEqual(restored.load(updated), Data([5]))

        try Data([6]).write(to: model)
        XCTAssertTrue(try reopen().terms.isEmpty)
        try restored.clear()
        let states = try FileManager.default.subpathsOfDirectory(atPath: root.path)
        XCTAssertFalse(states.contains { $0.hasSuffix(".bin") })
    }
}
#endif
