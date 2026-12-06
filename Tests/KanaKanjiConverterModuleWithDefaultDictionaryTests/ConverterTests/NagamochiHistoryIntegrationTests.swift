import Foundation
import XCTest
import KanaKanjiConverterModuleWithDefaultDictionary

final class NagamochiHistoryIntegrationTests: XCTestCase {
    func testExplicitCorrectionIsRetrievedAfterReload() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let model = environment["AZK_TEST_NAGAMOCHI_MODEL"],
              let library = environment["AZK_TEST_NAGAMOCHI_LIBRARY"] else {
            throw XCTSkip("Supply a Nagamochi GGUF and dylib to run this test")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let mode = ConvertRequestOptions.ZenzaiMode.nagamochi(
            weight: URL(fileURLWithPath: model), backendLibrary: URL(fileURLWithPath: library),
            correctionHistoryDirectory: root
        )
        func options(_ learning: LearningType) -> ConvertRequestOptions {
            .init(requireJapanesePrediction: .disabled, requireEnglishPrediction: .disabled,
                  keyboardLanguage: .ja_JP, learningType: learning, memoryDirectoryURL: root,
                  sharedContainerURL: root, textReplacer: .empty, specialCandidateProviders: [],
                  zenzaiMode: mode, metadata: nil)
        }
        func top(_ reading: String, converter: KanaKanjiConverter, learning: LearningType) -> String? {
            var composing = ComposingText()
            composing.insertAtCursorPosition(reading, inputStyle: .direct)
            converter.stopComposition()
            return converter.requestCandidates(composing, options: options(learning)).mainResults.first?.text
        }
        let candidate = Candidate(text: "型学", value: -8, composingCount: .surfaceCount(4), lastMid: MIDData.一般.mid,
                                  data: [.init(word: "型学", ruby: "カタガク", cid: CIDData.一般名詞.cid,
                                               mid: MIDData.一般.mid, value: -8)])
        let teacher = KanaKanjiConverter.withDefaultDictionary()
        XCTAssertFalse(try teacher.recordNagamochiCorrection(candidate, options: options(.onlyOutput)))
        XCTAssertFalse(try teacher.recordNagamochiCorrection(candidate, replacing: candidate, options: options(.inputAndOutput)))
        for _ in 0..<4 {
            XCTAssertTrue(try teacher.recordNagamochiCorrection(candidate, options: options(.inputAndOutput)))
        }
        teacher.releaseZenzaiResources()

        let fresh = KanaKanjiConverter.withDefaultDictionary()
        defer { fresh.releaseZenzaiResources() }
        XCTAssertNotEqual(top("かたがく", converter: fresh, learning: .nothing), "型学")
        XCTAssertEqual(top("かたがく", converter: fresh, learning: .onlyOutput), "型学")
        XCTAssertEqual(top("かたがくをまなぶ", converter: fresh, learning: .onlyOutput), "型学を学ぶ")
        XCTAssertEqual(top("きょうと", converter: fresh, learning: .onlyOutput),
                       top("きょうと", converter: fresh, learning: .nothing))
        try fresh.resetNagamochiCorrectionHistory(mode)
        XCTAssertNotEqual(top("かたがく", converter: fresh, learning: .onlyOutput), "型学")
    }
}
