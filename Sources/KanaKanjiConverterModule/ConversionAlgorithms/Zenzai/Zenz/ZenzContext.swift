#if canImport(Darwin)
import Darwin
#endif

import Algorithms
import Foundation
import SwiftUtils

enum ZenzError: LocalizedError {
    case couldNotLoadBackend(path: String)
    case couldNotLoadModel(path: String)
    case couldNotLoadContext

    var errorDescription: String? {
        switch self {
        case .couldNotLoadBackend(let path): return "could not load Nagamochi backend at \(path)"
        case .couldNotLoadContext: return "failed to load context"
        case .couldNotLoadModel(path: let path): return "could not load model weight at \(path)"
        }
    }
}

private final class ZenzTokenArrayBox {
    init(_ tokens: [NeuralToken]) {
        self.tokens = tokens
    }

    let tokens: [NeuralToken]
}

struct ZenzResolvedConversionCacheKey: Equatable, Hashable {
    var input: [ComposingText.InputElement]
    var convertTarget: String
    var convertTargetCursorPosition: Int?
    var keyboardLanguage: KeyboardLanguage
    var versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode
    var prefixConstraint: Kana2Kanji.PrefixConstraint
    var inferenceLimit: Int
}

struct ZenzDraftConversionCacheKey: Equatable, Hashable {
    var input: [ComposingText.InputElement]
    var convertTarget: String
    var convertTargetCursorPosition: Int?
    var keyboardLanguage: KeyboardLanguage
    var versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode
    var prefixConstraint: Kana2Kanji.PrefixConstraint
}

struct ZenzDraftConversion {
    var resultPrevs: [RegisteredNode]
    var resultLatticeHead: ZenzResolvedLatticeHead
}

struct ZenzResolvedConversion {
    var resultPrevs: [RegisteredNode]
    var resultLatticeHead: ZenzResolvedLatticeHead
    var prefixConstraint: Kana2Kanji.PrefixConstraint
    var satisfyingCandidate: Candidate
}

struct ZenzResolvedLatticeNode: Hashable {
    var data: DicdataElement
    var range: Lattice.LatticeRange
}

final class ZenzResolvedLatticeHead: @unchecked Sendable {
    init(nodes: [ZenzResolvedLatticeNode]) {
        self.nodes = nodes
        self.fingerprint = nodes.hashValue
    }

    let nodes: [ZenzResolvedLatticeNode]
    let fingerprint: Int
}

private final class ZenzResolvedConversionCache: @unchecked Sendable {
    private struct Entry {
        var value: ZenzResolvedConversion
        var accessIndex: UInt64
    }

    init(capacity: Int) {
        self.capacity = capacity
    }

    func value(for key: ZenzResolvedConversionCacheKey) -> ZenzResolvedConversion? {
        self.lock.withLock {
            guard var entry = self.entries[key] else {
                return nil
            }
            self.accessIndex &+= 1
            entry.accessIndex = self.accessIndex
            self.entries[key] = entry
            return entry.value
        }
    }

    func insert(_ value: ZenzResolvedConversion, for key: ZenzResolvedConversionCacheKey) {
        var value = value
        self.lock.withLock {
            // 逐次入力では最大辞書長を超えた後の先頭候補が同一になる。
            // 不変配列を既存entryと共有し、prefixごとの重複保持を避ける。
            if let sharedHead = self.entries.values.lazy.map({
                $0.value.resultLatticeHead
            }).first(where: {
                $0.fingerprint == value.resultLatticeHead.fingerprint
                    && $0.nodes == value.resultLatticeHead.nodes
            }) {
                value.resultLatticeHead = sharedHead
            }
            self.accessIndex &+= 1
            self.entries[key] = Entry(value: value, accessIndex: self.accessIndex)
            if self.entries.count > self.capacity,
               let oldestKey = self.entries.min(by: {
                   $0.value.accessIndex < $1.value.accessIndex
               })?.key {
                self.entries.removeValue(forKey: oldestKey)
            }
        }
    }

    private let capacity: Int
    private var entries: [ZenzResolvedConversionCacheKey: Entry] = [:]
    private var accessIndex: UInt64 = 0
    private let lock = NSLock()
}

/// 同じ辞書状態・入力・制約から得た不変のdraft経路を共有するLRU cache。
/// 可変な探索状態を含むlattice本体は保持しない。
final class ZenzDraftConversionCache: @unchecked Sendable {
    private struct Entry {
        var value: ZenzDraftConversion
        var accessIndex: UInt64
    }

    init(capacity: Int) {
        self.capacity = capacity
    }

    func value(for key: ZenzDraftConversionCacheKey) -> ZenzDraftConversion? {
        self.lock.withLock {
            guard var entry = self.entries[key] else { return nil }
            self.accessIndex &+= 1
            entry.accessIndex = self.accessIndex
            self.entries[key] = entry
            return entry.value
        }
    }

    func insert(_ value: ZenzDraftConversion, for key: ZenzDraftConversionCacheKey) {
        var value = value
        self.lock.withLock {
            if let sharedHead = self.entries.values.lazy.map({
                $0.value.resultLatticeHead
            }).first(where: {
                $0.fingerprint == value.resultLatticeHead.fingerprint
                    && $0.nodes == value.resultLatticeHead.nodes
            }) {
                value.resultLatticeHead = sharedHead
            }
            self.accessIndex &+= 1
            self.entries[key] = Entry(value: value, accessIndex: self.accessIndex)
            if self.entries.count > self.capacity,
               let oldestKey = self.entries.min(by: {
                   $0.value.accessIndex < $1.value.accessIndex
               })?.key {
                self.entries.removeValue(forKey: oldestKey)
            }
        }
    }

    private let capacity: Int
    private var entries: [ZenzDraftConversionCacheKey: Entry] = [:]
    private var accessIndex: UInt64 = 0
    private let lock = NSLock()
}

/// 1つの`KanaKanjiConverter`内で再利用するZenzaiのメモ化キャッシュ。
///
/// モデルやnative contextとは所有者を分け、別Converter間では共有しない。一方、
/// `stopComposition()`は入力中の状態だけを終了するAPIなので、このキャッシュは
/// compositionを跨いで保持する。
final class ZenzaiMemoizationCache: @unchecked Sendable {
    init(
        evaluationCapacity: Int = 256,
        resolvedConversionCapacity: Int = 64,
        draftConversionCapacity: Int = 128,
        promptTokenCapacity: Int = 128
    ) {
        self.evaluationCache = ZenzEvaluationCache(capacity: evaluationCapacity)
        self.resolvedConversionCache = ZenzResolvedConversionCache(
            capacity: resolvedConversionCapacity
        )
        self.draftConversionCache = ZenzDraftConversionCache(
            capacity: draftConversionCapacity
        )
        self.evaluationPromptTokenCache.countLimit = promptTokenCapacity
    }

    func cachedEvaluation(for key: ZenzEvaluationCacheKey) -> CandidateEvaluationResult? {
        self.evaluationCache.value(for: key)
    }

    func cacheEvaluation(_ result: CandidateEvaluationResult, for key: ZenzEvaluationCacheKey) {
        self.evaluationCache.insert(result, for: key)
    }

    func cachedResolvedConversion(
        for key: ZenzResolvedConversionCacheKey
    ) -> ZenzResolvedConversion? {
        self.resolvedConversionCache.value(for: key)
    }

    func cacheResolvedConversion(
        _ value: ZenzResolvedConversion,
        for key: ZenzResolvedConversionCacheKey
    ) {
        self.resolvedConversionCache.insert(value, for: key)
    }

    func cachedDraftConversion(for key: ZenzDraftConversionCacheKey) -> ZenzDraftConversion? {
        self.draftConversionCache.value(for: key)
    }

    func cacheDraftConversion(
        _ value: ZenzDraftConversion,
        for key: ZenzDraftConversionCacheKey
    ) {
        self.draftConversionCache.insert(value, for: key)
    }

    func cachedEvaluationPromptTokens(for prompt: String) -> [NeuralToken]? {
        self.evaluationPromptTokenCache.object(forKey: prompt as NSString)?.tokens
    }

    func cacheEvaluationPromptTokens(_ tokens: [NeuralToken], for prompt: String) {
        self.evaluationPromptTokenCache.setObject(
            ZenzTokenArrayBox(tokens),
            forKey: prompt as NSString
        )
    }

    private let evaluationCache: ZenzEvaluationCache
    private let resolvedConversionCache: ZenzResolvedConversionCache
    private let draftConversionCache: ZenzDraftConversionCache
    private let evaluationPromptTokenCache = NSCache<NSString, ZenzTokenArrayBox>()
}

/// 同時に強参照するモデルを1個に制限する、プロセス共通のモデルキャッシュ。
///
/// `NSCache`にすることでメモリプレッシャー時にはモデルを解放できる。呼び出し側の
/// `ZenzContext`もモデルを強参照するため、使用中のモデルが解放されることはない。
private final class SharedZenzModelCache: @unchecked Sendable {
    static let shared = SharedZenzModelCache()

    private init() {
        self.cache.countLimit = 1
    }

    func model(path: String) throws -> NeuralRuntimeModel {
        try self.lock.withLock {
            let key = path as NSString
            if let cached = self.cache.object(forKey: key) {
                return cached
            }
            let model = try NeuralRuntimeModel(path: path, backend: .zenz)
            self.cache.setObject(model, forKey: key)
            return model
        }
    }

    private let cache = NSCache<NSString, NeuralRuntimeModel>()
    private let lock = NSLock()
}

final class ZenzContext {
    private let sharedModel: NeuralRuntimeModel
    private var context: NeuralRuntimeContext
    private var prevInputBySeq: [Int32: [NeuralToken]] = [:]

    private let evalSeqId: Int32 = 0
    private let inputPredictionSeqId: Int32 = 1
    private let historySeqId: Int32 = 2
    private let correctionStagingSeqId: Int32 = 3
    private var history: (id: UUID, position: Int)?

    private init(sharedModel: NeuralRuntimeModel, context: NeuralRuntimeContext) {
        self.sharedModel = sharedModel
        self.context = context
    }

    /// 対話的な推論に使うCPUスレッド数を実行環境のトポロジーから決定する。
    ///
    /// Apple Siliconでは性能の異なるクラスタを跨ぐと短いdecodeのbarrier待ちが
    /// 増えるため、最高性能クラスタの物理コア数を利用する。それ以外の環境では
    /// OSへ応答性の余地を残しつつ、llama.cppの小規模モデルで過剰並列にならない
    /// よう8スレッドを上限とする。
    private static var inferenceThreadCount: Int {
        let activeProcessorCount = max(1, ProcessInfo.processInfo.activeProcessorCount)
        #if canImport(Darwin)
        let performanceCoreCount = self.sysctlInt32("hw.perflevel0.physicalcpu")
        #else
        let performanceCoreCount: Int? = nil
        #endif
        return self.selectInferenceThreadCount(
            activeProcessorCount: activeProcessorCount,
            performanceCoreCount: performanceCoreCount
        )
    }

    /// DarwinではmacOS/iOSともに最高性能クラスタを優先し、sysctl値を取得できない
    /// 端末やDarwin以外では論理CPU数から安全なフォールバックを選ぶ。
    static func selectInferenceThreadCount(
        activeProcessorCount: Int,
        performanceCoreCount: Int?
    ) -> Int {
        let activeProcessorCount = max(1, activeProcessorCount)
        if let performanceCoreCount,
           performanceCoreCount > 0,
           performanceCoreCount <= activeProcessorCount {
            return performanceCoreCount
        }
        let reservedProcessorCount = if activeProcessorCount >= 8 {
            2
        } else if activeProcessorCount >= 4 {
            1
        } else {
            0
        }
        return max(1, min(8, activeProcessorCount - reservedProcessorCount))
    }

    #if canImport(Darwin)
    private static func sysctlInt32(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0, size == MemoryLayout<Int32>.size else {
            return nil
        }
        return Int(value)
    }
    #endif

    static func createContext(path: String, backend: ZenzaiBackend = .zenz) throws -> ZenzContext {
        let sharedModel = if backend.isRecurrent {
            try NeuralRuntimeModel(path: path, backend: backend)
        } else {
            try SharedZenzModelCache.shared.model(path: path)
        }
        let context = try sharedModel.makeContext(threads: Int32(Self.inferenceThreadCount))
        return ZenzContext(sharedModel: sharedModel, context: context)
    }

    func resetContext() throws {
        self.context = try self.sharedModel.makeContext(threads: Int32(Self.inferenceThreadCount))
        self.prevInputBySeq = [:]
        self.history = nil
    }

    func makeCorrectionCheckpoint(
        term: NagamochiCorrectionTerm,
        previous: NagamochiCorrectionHistory.Entry?,
        store: NagamochiCorrectionHistory
    ) -> (state: Data, position: Int)? {
        let sequence = self.correctionStagingSeqId
        guard self.sharedModel.backend.isRecurrent, self.context.removeSequence(sequence, from: 0) else { return nil }
        defer { self.context.removeSequence(sequence, from: 0) }
        var start = 0
        if let previous, let state = store.load(previous),
           self.context.restore(state, into: sequence),
           self.context.sequencePosition(sequence) == Int32(previous.position - 1) {
            start = previous.position
        } else {
            guard self.context.removeSequence(sequence, from: 0) else { return nil }
        }
        let record = ZenzPromptBuilder.correctionHistoryRecord(reading: term.reading, surface: term.surface)
        let tokens = self.encode(record, addBOS: start == 0, addEOS: true)
        guard !tokens.isEmpty, tokens.count <= 512, start <= Int(Int32.max) - tokens.count - 512,
              self.context.decode(tokens[...], position: start, sequence: sequence, logitsStart: tokens.count),
              let state = self.context.snapshot(sequence) else { return nil }
        return (state, start + tokens.count)
    }

    func selectCorrectionCheckpoint(_ entry: NagamochiCorrectionHistory.Entry?, store: NagamochiCorrectionHistory?) -> UUID? {
        guard self.sharedModel.backend.isRecurrent else { return nil }
        if entry?.id == self.history?.id { return self.history?.id }
        self.history = nil
        self.prevInputBySeq[self.evalSeqId] = nil
        self.context.removeSequence(self.evalSeqId, from: 0)
        guard self.context.removeSequence(self.historySeqId, from: 0),
              let entry, let state = store?.load(entry),
              self.context.restore(state, into: self.historySeqId),
              self.context.sequencePosition(self.historySeqId) == Int32(entry.position - 1) else { return nil }
        self.history = (entry.id, entry.position)
        return entry.id
    }

    private func getRecurrentLogits(tokens: [NeuralToken], logitsStart: Int, sequence: Int32) -> UnsafeMutablePointer<Float>? {
        let previous = self.prevInputBySeq[sequence] ?? []
        let historyLength = sequence == self.evalSeqId ? self.history?.position ?? 0 : 0
        // Recurrent state can be continued but cannot be truncated like a KV cache.
        let prefixCount: Int
        if !previous.isEmpty, previous.count <= logitsStart, previous.count < tokens.count, tokens.starts(with: previous) {
            prefixCount = previous.count
        } else {
            guard self.context.removeSequence(sequence, from: 0) else { return nil }
            if historyLength > 0 {
                self.context.copySequence(from: self.historySeqId, to: sequence, end: -1)
                guard self.context.sequencePosition(sequence) == Int32(historyLength - 1) else { return nil }
            }
            prefixCount = 0
        }
        guard self.context.decode(tokens.dropFirst(prefixCount), position: historyLength + prefixCount,
                                  sequence: sequence, logitsStart: logitsStart - prefixCount) else {
            self.prevInputBySeq[sequence] = nil
            return nil
        }
        self.prevInputBySeq[sequence] = tokens
        return self.context.logits
    }

    private func getLogits(tokens: [NeuralToken], logits_start_index: Int = 0, seqId: Int32 = 0) -> UnsafeMutablePointer<Float>? {
        if self.sharedModel.backend.isRecurrent {
            return self.getRecurrentLogits(tokens: tokens, logitsStart: logits_start_index, sequence: seqId)
        }
        let currentPrevInput = self.prevInputBySeq[seqId] ?? []
        var effectivePrevInput = currentPrevInput

        // Try to copy KV cache from the other sequence if it gives a longer prefix match.
        let otherSeqId: Int32? = if seqId == evalSeqId {
            inputPredictionSeqId
        } else if seqId == inputPredictionSeqId {
            evalSeqId
        } else {
            nil
        }
        if let otherSeqId, let otherPrevInput = self.prevInputBySeq[otherSeqId] {
            let currentPrefix = currentPrevInput.commonPrefix(with: tokens).count
            let otherPrefix = otherPrevInput.commonPrefix(with: tokens).count
            if otherPrefix > currentPrefix {
                let copiedPrefixCount = min(otherPrefix, logits_start_index)
                if copiedPrefixCount > 0 {
                    self.context.removeSequence(seqId, from: 0)
                    self.context.copySequence(from: otherSeqId, to: seqId, end: Int32(copiedPrefixCount))
                    effectivePrevInput = otherPrevInput
                }
            }
        }

        // Manage KV cache: remove entries that differ from previous input
        let prefixCacheCount: Int
        do {
            let pos_max = self.context.sequencePosition(seqId)
            debug("pos max:", pos_max, "prevInput count:", effectivePrevInput.count, "tokens count:", tokens.count)
            let commonTokens = effectivePrevInput.commonPrefix(with: tokens)
            // Remove KV cache from position commonTokens.count onwards to recompute divergent part
            // removed range: [Int32(commonTokens.count), inf)
            prefixCacheCount = min(commonTokens.count, logits_start_index)
            self.context.removeSequence(seqId, from: Int32(prefixCacheCount))
            debug("new pos max:", self.context.sequencePosition(seqId), "commonTokens:", commonTokens.count)
        }
        if !self.context.decode(tokens.dropFirst(prefixCacheCount), position: prefixCacheCount,
                                sequence: seqId, logitsStart: logits_start_index - prefixCacheCount) {
            debug("Neural backend decode failed")
            return nil
        }
        // update cached input for next call (for KV cache management)
        self.prevInputBySeq[seqId] = tokens
        return self.context.logits
    }

    func normalizeForModel(_ text: String) -> String {
        self.preprocessText(text: text)
    }

    func encodeEvaluationPrompt(
        _ prompt: String,
        memoizationCache: ZenzaiMemoizationCache
    ) -> [NeuralToken] {
        if let cached = memoizationCache.cachedEvaluationPromptTokens(for: prompt) {
            return cached
        }
        let tokens = self.encode(prompt, addBOS: true, addEOS: false)
        memoizationCache.cacheEvaluationPromptTokens(tokens, for: prompt)
        return tokens
    }

    func encode(_ text: String, addBOS: Bool, addEOS: Bool = false) -> [NeuralToken] {
        self.tokenize(text: self.preprocessText(text: text), add_bos: addBOS, add_eos: addEOS)
    }

    func encodeRaw(_ text: String, addBOS: Bool, addEOS: Bool = false) -> [NeuralToken] {
        self.tokenize(text: text, add_bos: addBOS, add_eos: addEOS)
    }

    func evaluationLogits(tokens: [NeuralToken], startOffset: Int) -> UnsafeMutablePointer<Float>? {
        self.getLogits(tokens: tokens, logits_start_index: startOffset, seqId: evalSeqId)
    }

    func inputPredictionLogits(tokens: [NeuralToken], startOffset: Int) -> UnsafeMutablePointer<Float>? {
        self.getLogits(tokens: tokens, logits_start_index: startOffset, seqId: inputPredictionSeqId)
    }

    var vocabSize: Int {
        self.sharedModel.vocabularySize
    }

    var eosToken: NeuralToken {
        self.sharedModel.eos
    }

    func decodeTokens(_ tokens: [NeuralToken]) -> String {
        let cchars: [CChar] = tokens.flatMap(self.tokenToPiece)
        let data = Data(cchars.map { UInt8(bitPattern: $0) })
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func preprocessText(text: String) -> String {
        // replace space into ideographic space (\u3000) for zenz tokenizer
        // replace newline into null for zenz tokenizer
        text.replacingOccurrences(of: " ", with: "\u{3000}").replacingOccurrences(of: "\n", with: "")
    }
    private func tokenize(text: String, add_bos: Bool, add_eos: Bool = false) -> [NeuralToken] {
        let utf8Count = text.utf8.count
        let n_tokens = utf8Count + (add_bos ? 1 : 0)
        let tokens = UnsafeMutablePointer<NeuralToken>.allocate(capacity: n_tokens)
        let tokenCount = self.sharedModel.tokenize(text, byteCount: Int32(utf8Count), into: tokens, capacity: Int32(n_tokens), addBOS: add_bos)
        var swiftTokens: [NeuralToken] = if tokenCount < 0 {
            [self.sharedModel.bos]
        } else {
            (0..<tokenCount).map {tokens[Int($0)]}
        }
        tokens.deallocate()
        if add_eos {
            swiftTokens.append(self.sharedModel.eos)
        }
        return swiftTokens
    }

    /// - note: The result does not contain null-terminator
    func tokenToPiece(token: NeuralToken) -> [CChar] {
        let result = UnsafeMutablePointer<Int8>.allocate(capacity: 8)
        result.initialize(repeating: Int8(0), count: 8)
        defer {
            result.deallocate()
        }
        let nTokens = self.sharedModel.tokenPiece(token, into: result, capacity: 8)

        if nTokens < 0 {
            let newResult = UnsafeMutablePointer<Int8>.allocate(capacity: Int(-nTokens))
            newResult.initialize(repeating: Int8(0), count: Int(-nTokens))
            defer {
                newResult.deallocate()
            }
            let nNewTokens = self.sharedModel.tokenPiece(token, into: newResult, capacity: -nTokens)
            let bufferPointer: UnsafeBufferPointer<Int8> = UnsafeBufferPointer(start: newResult, count: Int(nNewTokens))
            return Array(bufferPointer)
        } else {
            let bufferPointer: UnsafeBufferPointer<Int8> = UnsafeBufferPointer(start: result, count: Int(nTokens))
            return Array(bufferPointer)
        }
    }
}
