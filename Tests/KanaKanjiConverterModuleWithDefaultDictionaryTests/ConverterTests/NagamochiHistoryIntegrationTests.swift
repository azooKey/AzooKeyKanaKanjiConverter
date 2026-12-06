import Foundation
import XCTest
import KanaKanjiConverterModuleWithDefaultDictionary

final class NagamochiHistoryIntegrationTests: XCTestCase {
    private func modelAndLibrary() throws -> (model: URL, library: URL) {
        let environment = ProcessInfo.processInfo.environment
        guard let model = environment["AZK_TEST_NAGAMOCHI_MODEL"],
              let library = environment["AZK_TEST_NAGAMOCHI_LIBRARY"] else {
            throw XCTSkip("Supply a Nagamochi GGUF and dylib to run this test")
        }
        return (URL(fileURLWithPath: model), URL(fileURLWithPath: library))
    }

    private func options(
        _ learning: LearningType, mode: ConvertRequestOptions.ZenzaiMode, directory: URL
    ) -> ConvertRequestOptions {
        .init(requireJapanesePrediction: .disabled, requireEnglishPrediction: .disabled,
              keyboardLanguage: .ja_JP, learningType: learning, memoryDirectoryURL: directory,
              sharedContainerURL: directory, textReplacer: .empty, specialCandidateProviders: [],
              zenzaiMode: mode, metadata: nil)
    }

    private func top(_ reading: String, converter: KanaKanjiConverter, options: ConvertRequestOptions) -> String? {
        var composing = ComposingText()
        composing.insertAtCursorPosition(reading, inputStyle: .direct)
        converter.stopComposition()
        return converter.requestCandidates(composing, options: options).mainResults.first?.text
    }

    func testExplicitCorrectionIsRetrievedAfterReload() throws {
        let paths = try self.modelAndLibrary()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let mode = ConvertRequestOptions.ZenzaiMode.nagamochi(
            weight: paths.model, backendLibrary: paths.library, correctionHistoryDirectory: root
        )
        let teaching = self.options(.inputAndOutput, mode: mode, directory: root)
        let reading = self.options(.onlyOutput, mode: mode, directory: root)
        let disabled = self.options(.nothing, mode: mode, directory: root)
        let candidate = Candidate(text: "型学", value: -8, composingCount: .surfaceCount(4), lastMid: MIDData.一般.mid,
                                  data: [.init(word: "型学", ruby: "カタガク", cid: CIDData.一般名詞.cid,
                                               mid: MIDData.一般.mid, value: -8)])
        let teacher = KanaKanjiConverter.withDefaultDictionary()
        defer { teacher.releaseZenzaiResources() }
        XCTAssertFalse(try teacher.recordNagamochiCorrection(candidate, options: reading))
        XCTAssertFalse(try teacher.recordNagamochiCorrection(candidate, replacing: candidate, options: teaching))
        for _ in 0..<4 {
            XCTAssertTrue(try teacher.recordNagamochiCorrection(candidate, options: teaching))
        }
        let corrected = try XCTUnwrap(teacher.snapshotZenzaiCorrectionHistory(modelURL: paths.model))
        XCTAssertTrue(try teacher.recordNagamochiHistory([.confirmation(surface: "京都に行きました。")], options: teaching))
        let last = try XCTUnwrap(teacher.snapshotZenzaiCorrectionHistory(modelURL: paths.model))
        XCTAssertNotEqual(last, corrected)
        teacher.releaseZenzaiResources()

        let files = try FileManager.default.subpathsOfDirectory(atPath: root.path)
        let checkpoint = try XCTUnwrap(files.first { $0.hasPrefix("checkpoints/") && $0.hasSuffix(".bin") })
        let packed = try Data(contentsOf: root.appendingPathComponent(checkpoint))
        XCTAssertEqual(Data(packed.prefix(4)), Data("AZK4".utf8))
        XCTAssertEqual(packed.count, 342_468)

        let fresh = KanaKanjiConverter.withDefaultDictionary()
        defer { fresh.releaseZenzaiResources() }
        XCTAssertNotEqual(self.top("かたがく", converter: fresh, options: disabled), "型学")
        XCTAssertEqual(self.top("かたがく", converter: fresh, options: reading), "型学")
        XCTAssertEqual(fresh.lastZenzaiCheckpointLookup?.restored, true)
        XCTAssertEqual(self.top("かたがくをまなぶ", converter: fresh, options: reading), "型学を学ぶ")
        XCTAssertEqual(fresh.lastZenzaiCheckpointLookup?.matched, true)

        let unmatched = self.top("きょうと", converter: fresh, options: reading)
        XCTAssertEqual(fresh.lastZenzaiCheckpointLookup?.matched, false)
        XCTAssertEqual(fresh.snapshotZenzaiCorrectionHistory(modelURL: paths.model), last)
        let lastOnly = ConvertRequestOptions.ZenzaiMode.nagamochi(
            weight: paths.model, backendLibrary: paths.library, correctionHistoryDirectory: root,
            searchCorrectionCheckpoints: false
        )
        XCTAssertEqual(unmatched, self.top("きょうと", converter: fresh,
            options: self.options(.onlyOutput, mode: lastOnly, directory: root)))
        fresh.releaseZenzaiResources()

        // Simulate a checkpoint eviction while retaining the learned dictionary.
        try FileManager.default.removeItem(at: root.appendingPathComponent("checkpoints"))
        _ = self.top("かたがく", converter: fresh, options: reading)
        XCTAssertEqual(fresh.lastZenzaiCheckpointLookup?.matched, false)
        XCTAssertTrue(fresh.unlearnedZenzaiUserDictionaryTerms(in: candidate).contains(.init(reading: "カタガク", surface: "型学")))
        try fresh.resetNagamochiCorrectionHistory(mode)
        XCTAssertNotEqual(self.top("かたがく", converter: fresh, options: reading), "型学")
    }

    func testCorrectionCanBeRetrievedByItsWordAfterRestart() throws {
        let paths = try self.modelAndLibrary()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let mode = ConvertRequestOptions.ZenzaiMode.nagamochi(
            weight: paths.model, backendLibrary: paths.library, correctionHistoryDirectory: root
        )
        let teacher = KanaKanjiConverter.withDefaultDictionary()
        defer { teacher.releaseZenzaiResources() }
        let term = ZenzaiCheckpointTerm(reading: "カタガク", surface: "型学")
        XCTAssertTrue(try teacher.recordNagamochiHistory([
            .confirmation(surface: "専攻について。"),
            .correction(reading: "カタガクヲマナブ", surface: "型学を学ぶ"),
            .confirmation(surface: "明日の予定を確認しました。")
        ], options: self.options(.inputAndOutput, mode: mode, directory: root), correctionTerms: [1: [term]]))
        teacher.releaseZenzaiResources()

        let fresh = KanaKanjiConverter.withDefaultDictionary()
        defer { fresh.releaseZenzaiResources() }
        let reading = self.options(.onlyOutput, mode: mode, directory: root)
        _ = self.top("かたがく", converter: fresh, options: reading)
        XCTAssertEqual(fresh.lastZenzaiCheckpointLookup?.restored, true)
    }

    func testReadsAnExistingDesktopTrialHistory() throws {
        let paths = try self.modelAndLibrary()
        let environment = ProcessInfo.processInfo.environment
        guard let history = environment["AZK_TEST_NAGAMOCHI_TRIAL_HISTORY"],
              let model = environment["AZK_TEST_NAGAMOCHI_TRIAL_MODEL"] else {
            throw XCTSkip("Supply a Desktop trial history directory and its exact GGUF")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: history), to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let weight = URL(fileURLWithPath: model)
        let mode = ConvertRequestOptions.ZenzaiMode.nagamochi(
            weight: weight, backendLibrary: paths.library,
            context: .init(leftSideContext: "第", rightSideContext: "の流行"),
            correctionHistoryDirectory: root
        )
        let existingLast = try Data(contentsOf: root.appendingPathComponent("state.bin"))
        let converter = KanaKanjiConverter.withDefaultDictionary()
        defer { converter.releaseZenzaiResources() }
        let readOptions = self.options(.onlyOutput, mode: mode, directory: root)
        _ = self.top("には", converter: converter, options: readOptions)
        XCTAssertEqual(converter.snapshotZenzaiCorrectionHistory(modelURL: weight), Data(existingLast.dropFirst(87)))

        let writeOptions = self.options(.inputAndOutput, mode: mode, directory: root)
        XCTAssertTrue(try converter.recordNagamochiHistory([.confirmation(surface: "次の話題です。")], options: writeOptions))
        _ = self.top("には", converter: converter, options: readOptions)
        XCTAssertEqual(converter.lastZenzaiCheckpointLookup?.matched, true)
        XCTAssertEqual(converter.lastZenzaiCheckpointLookup?.restored, true)
    }
}
