import EfficientNGram
package import Foundation
import SwiftUtils

/// 同一モデルのnative contextをConverter間で共有する。
///
/// CPU推論を直列化することで、複数Converterが同時に18 MiBのKV cacheを保持する
/// ことを避ける。context内のKV再利用は毎回完全なtoken prefixを照合するため、
/// セッションを跨いでも推論結果には影響しない。
private final class SharedZenzCache: @unchecked Sendable {
    static let shared = SharedZenzCache()

    private init() {
        self.cache.countLimit = 1
    }

    func zenz(resourceURL: URL, backend: ZenzaiBackend) throws -> Zenz {
        try withNeuralCacheAutoreleasePool {
            try self.lock.withLock {
                let key = "\(backend.cacheIdentity):\(resourceURL.absoluteString)" as NSString
                if let cached = self.cache.object(forKey: key) {
                    return cached
                }
                let zenz = try Zenz(resourceURL: resourceURL, backend: backend)
                self.cache.setObject(zenz, forKey: key)
                return zenz
            }
        }
    }

    func removeAll() {
        withNeuralCacheAutoreleasePool {
            self.lock.withLock {
                self.cache.removeAllObjects()
            }
        }
    }

    private let cache = NSCache<NSString, Zenz>()
    private let lock = NSLock()
}

package final class Zenz {
    package var resourceURL: URL
    let backend: ZenzaiBackend
    private var zenzContext: ZenzContext?
    private let inferenceLock = NSLock()

    package static func shared(resourceURL: URL, backend: ZenzaiBackend = .zenz) throws -> Zenz {
        if backend.isRecurrent {
            return try Zenz(resourceURL: resourceURL, backend: backend)
        }
        return try SharedZenzCache.shared.zenz(resourceURL: resourceURL, backend: backend)
    }

    static func removeCachedModels() {
        SharedZenzCache.shared.removeAll()
        ZenzContext.removeCachedModels()
    }

    init(resourceURL: URL, useRecurrentHistory: Bool = false, backend: ZenzaiBackend = .zenz) throws {
        self.resourceURL = resourceURL
        self.backend = backend
        let resourceURL = resourceURL.absoluteURL
        do {
            #if canImport(Darwin)
            if #available(iOS 16, macOS 13, *) {
                self.zenzContext = try ZenzContext.createContext(path: resourceURL.path(percentEncoded: false), useRecurrentHistory: useRecurrentHistory, backend: backend)
            } else {
                // this is not percent-encoded
                self.zenzContext = try ZenzContext.createContext(path: resourceURL.path, useRecurrentHistory: useRecurrentHistory, backend: backend)
            }
            #else
            // this is not percent-encoded
            self.zenzContext = try ZenzContext.createContext(path: resourceURL.path, useRecurrentHistory: useRecurrentHistory, backend: backend)
            #endif
            debug("Loaded model \(resourceURL.lastPathComponent)")
        } catch {
            throw error
        }
    }

    package func endSession() {
        // contextはモデル単位で共有される。各呼び出し時にtoken prefixを照合して
        // 不一致範囲を除去するため、Converter単位のnative context再生成は不要。
    }

    func recordHistory(_ records: [KanaKanjiConverter.ZenzaiHistoryRecord], checkpointContext: KanaKanjiConverter.ZenzaiCheckpointContext?) -> Bool {
        self.inferenceLock.withLock {
            self.zenzContext?.appendHistory(records, checkpointContext: checkpointContext) ?? false
        }
    }

    func configureCorrectionCheckpoints(directoryURL: URL) throws -> Bool {
        try self.inferenceLock.withLock {
            try self.zenzContext?.configureCorrectionCheckpoints(directoryURL: directoryURL) ?? false
        }
    }

    func flushCorrectionCheckpoints(includeNewScopes: Bool) throws {
        try self.inferenceLock.withLock {
            try self.zenzContext?.flushCorrectionCheckpoints(includeNewScopes: includeNewScopes)
        }
    }

    func checkpointTerms() -> Set<ZenzaiCheckpointTerm> {
        self.inferenceLock.withLock { self.zenzContext?.checkpointTerms ?? [] }
    }

    func selectHistoryCheckpoint(reading: String, context: KanaKanjiConverter.ZenzaiCheckpointContext?,
                                 learnedTerms: Set<ZenzaiCheckpointTerm>,
                                 userDictionaryTerms: [ZenzaiCheckpointTerm],
                                 learnedCorrectionTerms: [ZenzaiCheckpointTerm]) -> ZenzHistorySelection {
        self.inferenceLock.withLock {
            self.zenzContext?.selectHistoryCheckpoint(reading: reading, context: context, learnedTerms: learnedTerms,
                                                      userDictionaryTerms: userDictionaryTerms,
                                                      learnedCorrectionTerms: learnedCorrectionTerms) ?? .init()
        }
    }

    func snapshotCorrectionHistory() -> Data? {
        self.inferenceLock.withLock {
            self.zenzContext?.snapshotCorrectionHistory()
        }
    }

    func restoreCorrectionHistory(_ data: Data) -> Bool {
        self.inferenceLock.withLock {
            self.zenzContext?.restoreCorrectionHistory(data) ?? false
        }
    }

    func resetCorrectionHistory() -> Bool {
        self.inferenceLock.withLock {
            self.zenzContext?.resetCorrectionHistory() ?? false
        }
    }

    func candidateEvaluate(
        convertTarget: String,
        convertTargetCursorPosition: Int? = nil,
        candidates: [Candidate],
        requestRichCandidates: Bool,
        prefixConstraint: Kana2Kanji.PrefixConstraint,
        personalizationMode: (mode: ConvertRequestOptions.ZenzaiMode.PersonalizationMode, base: EfficientNGram, personal: EfficientNGram)?,
        versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode,
        memoizationCache: ZenzaiMemoizationCache,
        prepareRecurrentPrompt: Bool,
        previousEvaluationPrompt: inout String?
    ) -> CandidateEvaluationResult {
        self.inferenceLock.withLock {
            guard let zenzContext else {
                return .error
            }
            for var candidate in candidates {
                if self.backend.isRecurrent {
                    // Use ordinary model scores while keeping the original metadata for lookup and confirmation.
                    let priorityMetadata: DicdataElementMetadata = [.isLearned, .isFromUserDictionary]
                    for index in candidate.data.indices
                    where !candidate.data[index].metadata.isDisjoint(with: priorityMetadata) {
                        candidate.data[index].metadata.subtract(priorityMetadata)
                    }
                }
                return ZenzCandidateEvaluator.evaluate(
                    context: zenzContext,
                    input: convertTarget.toKatakana(),
                    inputCursorPosition: convertTargetCursorPosition,
                    candidate: candidate,
                    requestRichCandidates: requestRichCandidates,
                    prefixConstraint: prefixConstraint,
                    personalizationMode: personalizationMode,
                    versionDependentConfig: versionDependentConfig,
                    memoizationCache: memoizationCache,
                    prepareRecurrentPrompt: prepareRecurrentPrompt,
                    previousEvaluationPrompt: &previousEvaluationPrompt
                )
            }
            return .error
        }
    }

    func predictNextInputText(
        leftSideContext: String,
        composingText: String,
        count: Int,
        minLength: Int = 1,
        maxEntropy: Float?,
        versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode,
        possibleNexts: [String] = []
    ) -> String {
        self.inferenceLock.withLock {
            guard let zenzContext else {
                return ""
            }
            return ZenzInputTextGenerator.generate(
                context: zenzContext,
                leftSideContext: leftSideContext,
                composingText: composingText,
                count: count,
                minLength: minLength,
                maxEntropy: maxEntropy,
                versionDependentConfig: versionDependentConfig,
                possibleNexts: possibleNexts
            )
        }
    }

    package func pureGreedyDecoding(pureInput: String, maxCount: Int = .max) -> String {
        self.inferenceLock.withLock {
            guard let zenzContext else {
                return ""
            }
            return ZenzPureGreedyDecoder.decode(
                context: zenzContext,
                leftSideContext: pureInput,
                maxCount: maxCount
            )
        }
    }

    func generateTypoCandidates(
        leftSideContext: String,
        composingText: ComposingText,
        inputStyle: InputStyle,
        experimentalConfig: ExperimentalTypoCorrectionConfig,
        cache: ZenzaiTypoGenerationCache
    ) -> [ZenzaiTypoCandidate] {
        self.inferenceLock.withLock {
            guard let zenzContext else {
                return []
            }
            return ZenzaiTypoCandidateGenerator.generate(
                context: zenzContext,
                leftSideContext: leftSideContext,
                composingText: composingText,
                inputStyle: inputStyle,
                experimentalConfig: experimentalConfig,
                cache: cache
            )
        }
    }
}
