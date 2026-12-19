@testable import KanaKanjiConverterModule
import XCTest

/// https://github.com/azooKey/AzooKeyKanaKanjiConverter/issues/344
/// 「w」を3回以上連打したときは促音化せず、そのまま入力されることを確認する。
final class RepeatedWInputTests: XCTestCase {
    private func composing(_ sequence: String, inputStyle: InputStyle = .roman2kana) -> ComposingText {
        var c = ComposingText()
        for char in sequence {
            c.insertAtCursorPosition(String(char), inputStyle: inputStyle)
        }
        return c
    }

    private func assertConvertTarget(_ sequence: String, _ expected: String, inputStyle: InputStyle = .roman2kana, file: StaticString = #filePath, line: UInt = #line) {
        // 1打鍵ずつ入力した場合と、まとめて入力した場合の両方を確認する
        XCTAssertEqual(composing(sequence, inputStyle: inputStyle).convertTarget, expected, "sequential: \(sequence)", file: file, line: line)
        var bulk = ComposingText()
        bulk.insertAtCursorPosition(sequence, inputStyle: inputStyle)
        XCTAssertEqual(bulk.convertTarget, expected, "bulk: \(sequence)", file: file, line: line)
    }

    func testRepeatedWPassesThrough() throws {
        assertConvertTarget("w", "w")
        assertConvertTarget("ww", "っw")
        assertConvertTarget("www", "www")
        assertConvertTarget("wwww", "wwww")
        assertConvertTarget("wwwww", "wwwww")
        assertConvertTarget("awwwww", "あwwwww")
    }

    func testMappedDefaultRomanToKanaBehavesTheSame() throws {
        assertConvertTarget("wwwww", "wwwww", inputStyle: .mapped(id: .defaultRomanToKana))
        assertConvertTarget("uwwa", "うっわ", inputStyle: .mapped(id: .defaultRomanToKana))
    }

    func testDoubleWSokuonIsKept() throws {
        assertConvertTarget("uwwa", "うっわ")
        assertConvertTarget("wwa", "っわ")
        assertConvertTarget("wwi", "っうぃ")
        assertConvertTarget("wwu", "っう")
        assertConvertTarget("wwe", "っうぇ")
        assertConvertTarget("wwo", "っを")
        assertConvertTarget("kawwa", "かっわ")
    }

    func testExplicitSokuonIsNotRewound() throws {
        // xtu で明示的に入力した「っ」は w の連打で巻き戻らない
        assertConvertTarget("xtuw", "っw")
        assertConvertTarget("xtuww", "っっw")
        assertConvertTarget("xtuwww", "っwww")
        assertConvertTarget("ltuwwww", "っwwww")
    }

    func testRunIsResetByOtherInput() throws {
        // 3連打以降に別の文字が来たら、通常のローマ字変換に戻る
        assertConvertTarget("wwwa", "wwわ")
        assertConvertTarget("wwwka", "wwwか")
        assertConvertTarget("wwwaww", "wwわっw")
        assertConvertTarget("wwwawww", "wwわwww")
        // 他の子音の連打は従来通り
        assertConvertTarget("kkk", "っっk")
        assertConvertTarget("sss", "っっs")
    }

    func testOtherTablesAreUnchanged() throws {
        // 対象は既定のローマ字かなテーブルのみ
        assertConvertTarget("www", "www", inputStyle: .direct)
        let table = InputStyleManager.shared.table(for: .defaultRomanToKana)
        // InputTable 単体の挙動（テーブルデータ）は変更しない
        XCTAssertEqual(table.applied(currentText: Array("っw"), added: .character("w")), Array("っっw"))
    }

    func testDeleteBackward() throws {
        do {
            var c = composing("www")
            c.deleteBackwardFromCursorPosition(count: 1)
            XCTAssertEqual(c.convertTarget, "ww")
            c.deleteBackwardFromCursorPosition(count: 1)
            XCTAssertEqual(c.convertTarget, "w")
            c.deleteBackwardFromCursorPosition(count: 1)
            XCTAssertEqual(c.convertTarget, "")
            XCTAssertTrue(c.input.isEmpty)
        }
        do {
            var c = composing("wwwww")
            c.deleteBackwardFromCursorPosition(count: 1)
            XCTAssertEqual(c.convertTarget, "wwww")
            c.deleteBackwardFromCursorPosition(count: 2)
            XCTAssertEqual(c.convertTarget, "ww")
            // 削除後に w を入力しても、残った「ww」は「っ」に戻らない
            c.insertAtCursorPosition("w", inputStyle: .roman2kana)
            XCTAssertEqual(c.convertTarget, "www")
        }
        do {
            // 全消去してから打ち直すと通常どおり
            var c = composing("wwww")
            c.deleteBackwardFromCursorPosition(count: 4)
            XCTAssertEqual(c.convertTarget, "")
            c.insertAtCursorPosition("ww", inputStyle: .roman2kana)
            XCTAssertEqual(c.convertTarget, "っw")
            c.insertAtCursorPosition("w", inputStyle: .roman2kana)
            XCTAssertEqual(c.convertTarget, "www")
        }
        do {
            var c = composing("xtuwww")
            c.deleteBackwardFromCursorPosition(count: 1)
            XCTAssertEqual(c.convertTarget, "っww")
        }
        do {
            // 末尾以外での削除
            var c = composing("wwwww")
            _ = c.moveCursorFromCursorPosition(count: -2)
            c.deleteBackwardFromCursorPosition(count: 1)
            XCTAssertEqual(c.convertTarget, "wwww")
            XCTAssertEqual(c.convertTargetCursorPosition, 2)
        }
    }
}
