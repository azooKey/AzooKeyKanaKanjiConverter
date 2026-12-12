public import Foundation

/// かな漢字変換から独立した入力訂正用のZenzモデルと探索状態を保持します。
///
/// 逐次入力では同じセッションを使い、入力が確定したときに `reset()` を呼びます。
/// このセッションへの呼び出しは、同じ実行コンテキストで直列に行ってください。
public final class ZenzTypoCorrectionSession {
    private let model: Zenz
    private let config: ExperimentalTypoCorrectionConfig
    private let cache = ZenzaiTypoGenerationCache()

    public init(
        weightURL: URL,
        cpuThreadCount: Int = 2,
        beamSize: Int = 4,
        topK: Int = 32,
        nBest: Int = 3
    ) throws {
        self.model = try Zenz(
            resourceURL: weightURL,
            cpuThreadCount: Int32(clamping: max(1, cpuThreadCount))
        )
        self.config = .init(beamSize: beamSize, topK: topK, nBest: nBest)
    }

    public func requestCandidates(
        composingText: ComposingText,
        inputStyle: InputStyle,
        leftSideContext: String
    ) -> [ZenzaiTypoCandidate] {
        self.model.generateTypoCandidates(
            leftSideContext: leftSideContext,
            composingText: composingText,
            inputStyle: inputStyle,
            experimentalConfig: self.config,
            cache: self.cache
        )
    }

    public func reset() {
        self.cache.invalidateAll()
    }
}
