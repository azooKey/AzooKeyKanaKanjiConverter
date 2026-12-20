@testable import KanaKanjiConverterModule
import SwiftUtils
import XCTest

/// https://github.com/azooKey/AzooKeyKanaKanjiConverter/issues/344
/// typo探索の変換チャネルが、`ComposingText`と同じw連打の規則で表示文字列を作ることを確認する。
final class ZenzaiTypoRepeatedWTests: XCTestCase {
    /// 全tokenに同じ確率を返す決定的な言語モデル
    private struct UniformCharacterContext: ZenzCompatibleInputLanguageModelContext {
        let characters: [Character] = Array("?abcdefghijklmnopqrstuvwxyzアイウエオカキクケコサシスセソタチツテトナニヌネノハヒフヘホマミムメモヤユヨラリルレロワヲンッャュョァィゥェォー")

        var vocabSize: Int { self.characters.count }

        func encodeRaw(_ text: String) -> [Int] {
            text.map { self.characters.firstIndex(of: $0) ?? 0 }
        }

        func tokenToSingleCharacter(tokenID: Int) -> Character? {
            self.characters.indices.contains(tokenID) ? self.characters[tokenID] : nil
        }

        func nextLogProbs(promptTokenIDs: [Int], emittedTokenIDs: [Int]) -> [Float]? {
            Array(repeating: -1, count: self.characters.count)
        }
    }

    /// 訂正なし（入力そのまま）の候補の表示文字列
    private func originalConvertedText(_ composingText: ComposingText, inputStyle: InputStyle, file: StaticString = #filePath, line: UInt = #line) -> String? {
        var config = ExperimentalTypoCorrectionConfig(languageModel: .zenz, beamSize: 4, topK: 4, nBest: 200)
        config.usesIncrementalCheckpoint = false
        let raw = String(composingText.input.compactMap { element -> Character? in
            if case let .character(c) = element.piece { c } else { nil }
        })
        let candidates = ZenzaiTypoCandidateGenerator.generate(
            context: UniformCharacterContext(),
            leftSideContext: "",
            composingText: composingText,
            inputStyle: inputStyle,
            experimentalConfig: config,
            cache: ZenzaiTypoGenerationCache()
        )
        let original = candidates.first { $0.correctedInput == raw }
        XCTAssertNotNil(original, "original candidate is missing: \(raw)", file: file, line: line)
        return original?.convertedText
    }

    private func assertMatchesComposingText(_ sequence: String, inputStyle: InputStyle = .roman2kana, file: StaticString = #filePath, line: UInt = #line) {
        var composingText = ComposingText()
        for char in sequence {
            composingText.insertAtCursorPosition(String(char), inputStyle: inputStyle)
            XCTAssertEqual(
                self.originalConvertedText(composingText, inputStyle: inputStyle, file: file, line: line),
                composingText.convertTarget.toKatakana(),
                "style=\(inputStyle), input=\(String(sequence.prefix(composingText.input.count)))",
                file: file,
                line: line
            )
        }
    }

    func testRepeatedWMatchesComposingText() {
        for sequence in ["wwwww", "awwwww", "wwwa", "wwwka", "wwwawww", "xtuwww", "ltuwwww", "uwwa", "kawwa", "wwi", "nwww", "konnnichiha", "kkk"] {
            self.assertMatchesComposingText(sequence)
        }
        self.assertMatchesComposingText("wwwww", inputStyle: .mapped(id: .defaultRomanToKana))
        self.assertMatchesComposingText("uwwa", inputStyle: .mapped(id: .defaultRomanToKana))
    }

    func testOtherTablesAreUnchanged() {
        // AZIKなど既定以外のテーブルではw連打の規則を適用しない
        self.assertMatchesComposingText("wwww", inputStyle: .mapped(id: .defaultAZIK))
    }
}
