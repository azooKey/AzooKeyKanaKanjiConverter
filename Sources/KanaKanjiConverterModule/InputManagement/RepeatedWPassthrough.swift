/// ローマ字入力で「w」を3回以上連打したとき、促音化せずにそのまま入力するための規則（#344）
///
/// `ww → っw`のルールは維持し、3打目で直前の「っw」を「www」に戻す。4打目以降は「w」をそのまま追加する。
/// 連打の判定は変換後の文字列ではなく生入力の連続数で行うため、`xtu`などで明示的に入力した「っ」は巻き戻らない。
///
/// `ComposingText`と`ZenzaiTypoCandidateGenerator`の両方がこの規則を使い、表示文字列を一致させる。
enum RepeatedWPassthrough {
    /// 対象の入力方式かどうか（既定のローマ字かな変換のみ）
    static func isEnabled(for inputStyle: InputStyle) -> Bool {
        switch inputStyle {
        case .roman2kana, .mapped(id: .defaultRomanToKana): true
        case .direct, .mapped: false
        }
    }

    static func isW(_ piece: InputPiece) -> Bool {
        switch piece {
        case .character(let c): c == "w"
        case .key(let intention, let input, _): (intention ?? input) == "w"
        case .compositionSeparator: false
        }
    }

    /// 生入力の「w」の連続数`runCount`を更新し、必要なら`buffer`を書き換える。
    /// - Returns: 処理した場合はdeletedCount、通常の`InputTable`の適用に任せる場合は`nil`
    static func apply(to buffer: inout [Character], runCount: inout Int, added piece: InputPiece) -> Int? {
        guard isW(piece) else {
            runCount = 0
            return nil
        }
        runCount += 1
        switch runCount {
        case 3 where buffer.suffix(2) == ["っ", "w"]:
            buffer.removeLast(2)
            buffer.append(contentsOf: ["w", "w", "w"])
            return 2
        case 4...:
            // 連打全体を1つの独立セグメントとして扱い、途中を削除しても残りが再び促音化しないようにする
            buffer.append("w")
            return 1
        default:
            return nil
        }
    }
}
