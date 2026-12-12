import Foundation
import XCTest
@testable import KanaKanjiConverterModule

final class NagamochiBackendTests: XCTestCase {
    func testRecurrentDecodeAfterAppendingAndReplacingInput() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let model = environment["AZK_TEST_NAGAMOCHI_MODEL"],
              let library = environment["AZK_TEST_NAGAMOCHI_LIBRARY"] else {
            throw XCTSkip("Supply a Nagamochi GGUF and dylib to run this test")
        }
        let mode = ConvertRequestOptions.ZenzaiMode.nagamochi(
            weight: URL(fileURLWithPath: model),
            backendLibrary: URL(fileURLWithPath: library)
        )
        let warm = try ZenzContext.createContext(path: model, backend: mode.backend)
        let cold = try ZenzContext.createContext(path: model, backend: mode.backend)
        let prompt = "\u{EE00}キョウトデハタラク\u{EE01}"
        let prefix = warm.encodeRaw(prompt, addBOS: true)
        let suffix = warm.encodeRaw("京都", addBOS: false)
        let replacement = warm.encodeRaw("\u{EE00}トウキョウデハタラク\u{EE01}", addBOS: true)
        XCTAssertFalse(prefix.isEmpty)
        XCTAssertFalse(suffix.isEmpty)
        XCTAssertFalse(replacement.starts(with: prefix))

        func scores(_ context: ZenzContext, _ tokens: [NeuralToken]) throws -> [Float] {
            let logits = try XCTUnwrap(context.evaluationLogits(tokens: tokens, startOffset: tokens.count - 1))
            return Array(UnsafeBufferPointer(start: logits, count: context.vocabSize))
        }
        func compareWarmAndCold(_ tokens: [NeuralToken]) throws {
            try cold.resetContext()
            let expected = try scores(cold, tokens)
            let actual = try scores(warm, tokens)
            XCTAssertEqual(actual.indices.max(by: { actual[$0] < actual[$1] }),
                           expected.indices.max(by: { expected[$0] < expected[$1] }))
            let maxDifference = zip(actual, expected).map { abs($0 - $1) }.max() ?? .infinity
            XCTAssertLessThan(maxDifference, 0.05)
        }

        _ = try scores(warm, prefix)
        try compareWarmAndCold(prefix + suffix)
        try compareWarmAndCold(replacement)
    }
}
