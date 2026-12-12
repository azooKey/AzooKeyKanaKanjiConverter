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
    case couldNotLoadVocab

    var errorDescription: String? {
        switch self {
        case .couldNotLoadBackend(let path): return "could not load Nagamochi backend at \(path)"
        case .couldNotLoadContext: return "failed to load context"
        case .couldNotLoadModel(path: let path): return "could not load model weight at \(path)"
        case .couldNotLoadVocab: return "failed to load vocab"
        }
    }
}

private final class ZenzTokenArrayBox {
    init(_ tokens: [NeuralToken]) {
        self.tokens = tokens
    }

    let tokens: [NeuralToken]
}

enum ZenzEvaluationHistoryKey: Hashable {
    case checkpoint(UInt64)
    case userDictionary(UInt64)
}

struct ZenzHistorySelection {
    var matched = false
    var restored = false
    var checkpointID: ZenzEvaluationHistoryKey?
    var userDictionaryTerms: [ZenzaiCheckpointTerm] = []
    var preferredLearnedTerms: Set<ZenzaiCheckpointTerm> = []
}

struct ZenzResolvedConversionCacheKey: Equatable, Hashable {
    var input: [ComposingText.InputElement]
    var convertTarget: String
    var convertTargetCursorPosition: Int?
    var keyboardLanguage: KeyboardLanguage
    var versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode
    var prefixConstraint: Kana2Kanji.PrefixConstraint
    var inferenceLimit: Int
    var checkpointID: ZenzEvaluationHistoryKey? = nil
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

    func model(path: String, backend: ZenzaiBackend) throws -> NeuralRuntimeModel {
        try withNeuralCacheAutoreleasePool {
            try self.lock.withLock {
                let key = "\(backend.cacheIdentity):\(path)" as NSString
                if let cached = self.cache.object(forKey: key) {
                    return cached
                }
                let model = try NeuralRuntimeModel(path: path, backend: backend)
                self.cache.setObject(model, forKey: key)
                return model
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

    private let cache = NSCache<NSString, NeuralRuntimeModel>()
    private let lock = NSLock()
}

final class ZenzContext {
    static func removeCachedModels() {
        SharedZenzModelCache.shared.removeAll()
    }

    private let sharedModel: NeuralRuntimeModel
    private var context: NeuralRuntimeContext
    private var prevInputBySeq: [Int32: [NeuralToken]] = [:]

    private let n_len: Int32 = 512
    private let evalSeqId: Int32 = 0
    private let inputPredictionSeqId: Int32 = 1
    private var correctionHistorySeqId: Int32 = 3
    private var nextCorrectionHistorySeqId: Int32 = 4
    private let useRecurrentHistory: Bool
    private var correctionHistoryLength = 0
    private let checkpointHistorySeqId: Int32 = 5
    private var correctionCheckpoints: ZenzCorrectionCheckpoints?
    private let documentScopes = GooseDocumentScopes()
    private enum EvaluationHistory: Equatable {
        case live
        case checkpoint(id: UInt64, length: Int)
        case userDictionary(id: UInt64, length: Int, base: UInt64?, terms: [ZenzaiCheckpointTerm])

        var cacheKey: ZenzEvaluationHistoryKey? {
            switch self {
            case .live: nil
            case .checkpoint(let id, _): .checkpoint(id)
            case .userDictionary(let id, _, _, _): .userDictionary(id)
            }
        }
    }

    private var evaluationHistory: EvaluationHistory = .live
    private var nextUserDictionaryHistoryID: UInt64 = 0
    var evaluationCheckpointID: ZenzEvaluationHistoryKey? { self.evaluationHistory.cacheKey }
    private var evaluationHistoryLength: Int {
        switch self.evaluationHistory {
        case .live: self.correctionHistoryLength
        case .checkpoint(_, let length), .userDictionary(_, let length, _, _): length
        }
    }
    #if (Zenzai || ZenzaiCPU) && os(macOS)
    private let evaluationPromptSeqId: Int32 = 2
    private var evaluationPromptPrefix: [NeuralToken] = []
    #endif
    #if Zenzai && !ZenzaiCPU && os(macOS)
    private lazy var inputTagTokens = self.encodeRaw(ZenzPromptBuilder.inputTag, addBOS: false)
    #endif

    private init(sharedModel: NeuralRuntimeModel, context: NeuralRuntimeContext, useRecurrentHistory: Bool) {
        self.sharedModel = sharedModel
        self.context = context
        self.useRecurrentHistory = useRecurrentHistory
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

    static func createContext(path: String, useRecurrentHistory: Bool = false, backend: ZenzaiBackend = .zenz) throws -> ZenzContext {
        let sharedModel = if backend.isRecurrent {
            try NeuralRuntimeModel(path: path, backend: backend)
        } else {
            try SharedZenzModelCache.shared.model(path: path, backend: backend)
        }
        #if (Zenzai || ZenzaiCPU) && os(macOS)
        let history = useRecurrentHistory && sharedModel.isRecurrent
        #else
        let history = false
        #endif
        let context = try sharedModel.makeContext(threads: Int32(self.inferenceThreadCount), useRecurrentHistory: history)
        return ZenzContext(sharedModel: sharedModel, context: context, useRecurrentHistory: history)
    }

    func resetContext() throws {
        self.context = try self.sharedModel.makeContext(
            threads: Int32(Self.inferenceThreadCount), useRecurrentHistory: self.useRecurrentHistory
        )
        self.prevInputBySeq = [:]
        self.correctionHistoryLength = 0
        self.evaluationHistory = .live
        self.correctionCheckpoints?.removeAll()
        self.documentScopes.removeAll()
        #if (Zenzai || ZenzaiCPU) && os(macOS)
        self.evaluationPromptPrefix = []
        #endif
    }

    func appendHistory(_ records: [KanaKanjiConverter.ZenzaiHistoryRecord], checkpointContext: KanaKanjiConverter.ZenzaiCheckpointContext?) -> Bool {
        #if (Zenzai || ZenzaiCPU) && os(macOS)
        guard self.useRecurrentHistory, !records.isEmpty else {
            return false
        }
        var tokens: [NeuralToken] = []
        var correctionEnds: [Int: (index: Int, reading: String, surface: String)] = [:]
        for (index, record) in records.enumerated() {
            let text: String
            switch record {
            case .confirmation(let surface):
                guard Self.isValidHistoryText(surface) else { return false }
                text = surface
            case .correction(let reading, let surface):
                guard Self.isValidHistoryText(reading), Self.isValidHistoryText(surface) else { return false }
                text = ZenzPromptBuilder.correctionHistoryRecord(reading: reading, surface: surface)
            }
            let recordTokens = self.encode(text, addBOS: false, addEOS: true)
            guard recordTokens.count > 1 else { return false }
            tokens.append(contentsOf: recordTokens)
            if checkpointContext != nil, self.correctionCheckpoints != nil,
               case .correction(let reading, let surface) = record {
                correctionEnds[tokens.count] = (index, reading, surface)
            }
        }
        let staging = self.nextCorrectionHistorySeqId
        guard self.correctionHistoryLength + tokens.count < Int(Int32.max) - Int(self.n_len),
              self.removeSequence(staging, from: 0) else {
            return false
        }
        // A failed decode discards the staged history. A successful one discards the previous history.
        defer { _ = self.removeSequence(self.nextCorrectionHistorySeqId, from: 0) }
        guard self.copyCorrectionHistory(to: staging) else {
            return false
        }
        var snapshots: [(index: Int, reading: String, surface: String, position: Int, state: Data)] = []
        var lowerBound = 0
        for boundary in Set(correctionEnds.keys).union([tokens.count]).sorted() {
            for start in stride(from: lowerBound, to: boundary, by: Int(self.n_len)) {
                let end = min(start + Int(self.n_len), boundary)
                guard self.context.decode(tokens[start..<end], position: self.correctionHistoryLength + start,
                                          sequence: staging, logitsStart: end - start),
                      self.context.sequencePosition(staging) == Int32(self.correctionHistoryLength + end - 1) else {
                    return false
                }
            }
            if let record = correctionEnds[boundary], let state = self.context.snapshot(staging) {
                snapshots.append((record.index, record.reading, record.surface, self.correctionHistoryLength + boundary, state))
            }
            lowerBound = boundary
        }
        guard self.clearEvaluationSequence() else {
            return false
        }
        self.nextCorrectionHistorySeqId = self.correctionHistorySeqId
        self.correctionHistorySeqId = staging
        self.correctionHistoryLength += tokens.count
        if case .userDictionary = self.evaluationHistory {
            self.evaluationHistory = .live
            _ = self.removeSequence(self.checkpointHistorySeqId, from: 0)
        }
        if let checkpointContext, let correctionCheckpoints = self.correctionCheckpoints {
            let scopes = checkpointContext.inferDocumentScope ? self.indexConfirmedScopes(records, left: checkpointContext.left) : [:]
            for checkpoint in snapshots {
                correctionCheckpoints.store(
                    reading: checkpoint.reading, surface: checkpoint.surface, state: checkpoint.state,
                    position: checkpoint.position, context: checkpointContext, scope: scopes[checkpoint.index],
                    aliases: checkpointContext.correctionTerms[checkpoint.index] ?? []
                )
            }
        }
        return true
        #else
        return false
        #endif
    }

    private func indexConfirmedScopes(
        _ records: [KanaKanjiConverter.ZenzaiHistoryRecord], left: String
    ) -> [Int: UInt64] {
        var scopes: [Int: UInt64] = [:]
        var context = left
        var pending = ""
        for (index, record) in records.enumerated() {
            switch record {
            case .confirmation(let surface):
                pending += surface
            case .correction(_, let surface):
                if !pending.isEmpty {
                    self.documentScopes.append(left: context, surface: pending)
                    context = String((context + pending).suffix(40))
                    pending = ""
                }
                scopes[index] = self.documentScopes.append(left: context, surface: surface)
                context = String((context + surface).suffix(40))
            }
        }
        if !pending.isEmpty { self.documentScopes.append(left: context, surface: pending) }
        return scopes
    }

    private static func isValidHistoryText(_ text: String) -> Bool {
        !text.isEmpty && !text.unicodeScalars.contains(where: { (0xEE00...0xEE08).contains($0.value) })
    }

    func snapshotCorrectionHistory() -> Data? {
        #if (Zenzai || ZenzaiCPU) && os(macOS)
        guard self.useRecurrentHistory, self.correctionHistoryLength > 0 else {
            return nil
        }
        return self.context.snapshot(self.correctionHistorySeqId)
        #else
        return nil
        #endif
    }

    func configureCorrectionCheckpoints(directoryURL: URL) throws -> Bool {
        guard self.useRecurrentHistory else { return false }
        if let existing = self.correctionCheckpoints {
            return existing.directoryURL == directoryURL
        }
        self.correctionCheckpoints = try ZenzCorrectionCheckpoints(
            directoryURL: directoryURL, livePosition: self.correctionHistoryLength, scopes: self.documentScopes
        )
        return true
    }

    func flushCorrectionCheckpoints(includeNewScopes: Bool) throws {
        try self.correctionCheckpoints?.flush(scopes: self.documentScopes, includeNewScopes: includeNewScopes)
    }

    var checkpointTerms: Set<ZenzaiCheckpointTerm> { self.correctionCheckpoints?.terms ?? [] }

    func selectHistoryCheckpoint(
        reading: String, context: KanaKanjiConverter.ZenzaiCheckpointContext?,
        learnedTerms: Set<ZenzaiCheckpointTerm>, userDictionaryTerms: [ZenzaiCheckpointTerm],
        learnedCorrectionTerms: [ZenzaiCheckpointTerm]
    ) -> ZenzHistorySelection {
        #if (Zenzai || ZenzaiCPU) && os(macOS)
        guard self.useRecurrentHistory else { return .init() }
        let match = context.flatMap { context in
            if context.useLearnedCandidates {
                return self.correctionCheckpoints?.select(terms: learnedTerms, context: context, scopes: self.documentScopes,
                    competingReadings: Set(userDictionaryTerms.map(\.reading)))
            }
            return self.correctionCheckpoints?.select(reading: reading, context: context, scopes: self.documentScopes)
        }
        let checkpoint = match.flatMap { $0.position == self.correctionHistoryLength ? nil : $0 }
        let base: EvaluationHistory = checkpoint.map { .checkpoint(id: $0.id, length: $0.position) } ?? .live
        // A learned spelling supersedes a dictionary hint for the same reading.
        var learnedReadings = Set(learnedTerms.map(\.reading))
        if let match {
            learnedReadings.insert(match.key.reading)
            learnedReadings.formUnion((match.aliases ?? []).map(\.reading))
        }
        let competingReadings = Set(userDictionaryTerms.map(\.reading))
        let preferredLearnedTerms = Set((match.map { [$0.key.term] + ($0.aliases ?? []) } ?? []).filter {
            competingReadings.contains($0.reading) && learnedTerms.contains($0)
        })
        let recovered = match == nil
            ? learnedCorrectionTerms.filter { !self.checkpointTerms.contains($0) && !learnedReadings.contains($0.reading) }
            : []
        let recoveredReadings = Set(recovered.map(\.reading))
        let hints = recovered + userDictionaryTerms.filter {
            !learnedReadings.contains($0.reading) && !recoveredReadings.contains($0.reading)
        }
        if case .userDictionary(_, _, let baseID, let activeTerms) = self.evaluationHistory,
           baseID == checkpoint?.id, activeTerms == hints {
            return .init(matched: match != nil, checkpointID: self.evaluationCheckpointID,
                         userDictionaryTerms: activeTerms, preferredLearnedTerms: preferredLearnedTerms)
        }
        if hints.isEmpty, self.evaluationHistory == base {
            return .init(matched: match != nil, checkpointID: self.evaluationCheckpointID,
                         preferredLearnedTerms: preferredLearnedTerms)
        }
        self.evaluationHistory = .live
        guard self.clearEvaluationSequence(), self.removeSequence(self.checkpointHistorySeqId, from: 0) else {
            return .init()
        }
        if let checkpoint, !self.restoreEvaluationCheckpoint(checkpoint) {
            return .init()
        }
        self.evaluationHistory = base
        if !hints.isEmpty {
            let baseLength = self.evaluationHistoryLength
            if (checkpoint != nil || self.copyCorrectionHistory(to: self.checkpointHistorySeqId)),
               let length = self.replayDictionaryTerms(hints, position: baseLength) {
                self.nextUserDictionaryHistoryID &+= 1
                self.evaluationHistory = .userDictionary(id: self.nextUserDictionaryHistoryID, length: length,
                                                         base: checkpoint?.id, terms: hints)
                return .init(matched: match != nil, restored: checkpoint != nil,
                             checkpointID: self.evaluationCheckpointID, userDictionaryTerms: hints,
                             preferredLearnedTerms: preferredLearnedTerms)
            }
            // A failed tentative replay can leave a partially advanced sequence.
            _ = self.removeSequence(self.checkpointHistorySeqId, from: 0)
            if let checkpoint, !self.restoreEvaluationCheckpoint(checkpoint) {
                self.evaluationHistory = .live
                return .init()
            }
        }
        return .init(matched: match != nil, restored: checkpoint != nil, checkpointID: self.evaluationCheckpointID,
                     preferredLearnedTerms: preferredLearnedTerms)
        #else
        return .init()
        #endif
    }

    #if (Zenzai || ZenzaiCPU) && os(macOS)
    private func restoreEvaluationCheckpoint(_ entry: ZenzCorrectionCheckpoints.Entry) -> Bool {
        guard let store = self.correctionCheckpoints, let state = store.load(entry),
              self.context.restore(state, into: self.checkpointHistorySeqId),
              self.context.sequencePosition(self.checkpointHistorySeqId) == Int32(entry.position - 1) else {
            self.correctionCheckpoints?.remove(entry.key)
            _ = self.removeSequence(self.checkpointHistorySeqId, from: 0)
            return false
        }
        return true
    }

    private func replayDictionaryTerms(_ terms: [ZenzaiCheckpointTerm], position: Int) -> Int? {
        let tokens = terms.flatMap {
            self.encode(ZenzPromptBuilder.correctionHistoryRecord(reading: $0.reading, surface: $0.surface),
                        addBOS: false, addEOS: true)
        }
        let end = position + tokens.count
        guard !tokens.isEmpty, tokens.count <= Int(self.n_len), end < Int(Int32.max) - Int(self.n_len),
              self.context.decode(tokens[...], position: position, sequence: self.checkpointHistorySeqId,
                                  logitsStart: tokens.count),
              self.context.sequencePosition(self.checkpointHistorySeqId) == Int32(end - 1) else {
            return nil
        }
        return end
    }
    #endif

    func restoreCorrectionHistory(_ data: Data) -> Bool {
        #if (Zenzai || ZenzaiCPU) && os(macOS)
        let staging = self.nextCorrectionHistorySeqId
        guard self.useRecurrentHistory, self.correctionHistoryLength == 0, !data.isEmpty,
              self.removeSequence(staging, from: 0) else {
            return false
        }
        defer { _ = self.removeSequence(self.nextCorrectionHistorySeqId, from: 0) }
        guard self.context.restore(data, into: staging) else { return false }
        let last = self.context.sequencePosition(staging)
        guard last >= 0, last < Int32.max - self.n_len - 1,
              self.clearEvaluationSequence() else {
            return false
        }
        self.nextCorrectionHistorySeqId = self.correctionHistorySeqId
        self.correctionHistorySeqId = staging
        self.correctionHistoryLength = Int(last) + 1
        return true
        #else
        return false
        #endif
    }

    func resetCorrectionHistory() -> Bool {
        guard self.correctionHistoryLength > 0,
              self.removeSequence(self.correctionHistorySeqId, from: 0) else {
            return false
        }
        self.correctionHistoryLength = 0
        self.evaluationHistory = .live
        self.correctionCheckpoints?.removeAll()
        self.documentScopes.removeAll()
        _ = self.removeSequence(self.checkpointHistorySeqId, from: 0)
        _ = self.clearEvaluationSequence()
        return true
    }

    private func clearEvaluationSequence() -> Bool {
        self.prevInputBySeq.removeValue(forKey: self.evalSeqId)
        #if (Zenzai || ZenzaiCPU) && os(macOS)
        if !self.evaluationPromptPrefix.isEmpty {
            self.evaluationPromptPrefix = []
            _ = self.removeSequence(self.evaluationPromptSeqId, from: 0)
        }
        #endif
        return self.removeSequence(self.evalSeqId, from: 0)
    }

    private func copyCorrectionHistory(to sequence: Int32) -> Bool {
        if self.correctionHistoryLength == 0 {
            return true
        }
        #if (Zenzai || ZenzaiCPU) && os(macOS)
        self.context.copySequence(from: self.correctionHistorySeqId, to: sequence, start: -1, end: -1)
        return self.context.sequencePosition(sequence) == Int32(self.correctionHistoryLength - 1)
        #else
        return false
        #endif
    }

    private func copyEvaluationHistory(to sequence: Int32) -> Bool {
        switch self.evaluationHistory {
        case .live: return self.copyCorrectionHistory(to: sequence)
        case .checkpoint(_, let length), .userDictionary(_, let length, _, _):
        #if (Zenzai || ZenzaiCPU) && os(macOS)
        self.context.copySequence(from: self.checkpointHistorySeqId, to: sequence, start: -1, end: -1)
        return self.context.sequencePosition(sequence) == Int32(length - 1)
        #else
        return false
        #endif
        }
    }

    private func removeSequence(_ seqId: Int32, from position: Int) -> Bool {
        self.context.removeSequence(seqId, from: Int32(position))
    }

    private func copySequencePrefix(from source: Int32, to destination: Int32, count: Int) {
        self.context.copySequence(from: source, to: destination, start: 0, end: Int32(count))
    }

    private func reusePrefix(
        tokens: [NeuralToken],
        logitsStart: Int,
        seqId: Int32,
        prepareRecurrentPrompt: Bool?,
        promptTokenCount: Int
    ) -> Int? {
        let currentPrevInput = self.prevInputBySeq[seqId] ?? []
        if self.sharedModel.isRecurrent {
            let canAppend = currentPrevInput.count <= logitsStart && tokens.starts(with: currentPrevInput)
            if canAppend, !currentPrevInput.isEmpty {
                return currentPrevInput.count
            }
            guard canAppend || self.removeSequence(seqId, from: 0) else { return nil }
            #if Zenzai && !ZenzaiCPU && os(macOS)
            if seqId == self.evalSeqId, self.useRecurrentHistory,
               let count = self.prepareSurroundingContext(tokens: tokens, logitsStart: logitsStart, promptTokenCount: promptTokenCount) {
                self.context.copySequence(from: self.evaluationPromptSeqId, to: seqId, start: -1, end: -1)
                if self.context.sequencePosition(seqId) == Int32(self.evaluationHistoryLength + count - 1) {
                    return count
                }
                guard self.removeSequence(seqId, from: 0) else { return nil }
            }
            #endif
            if seqId == self.evalSeqId, self.evaluationHistoryLength > 0 {
                return self.copyEvaluationHistory(to: seqId) ? 0 : nil
            }
            #if ZenzaiCPU && os(macOS)
            if seqId == self.evalSeqId, let prepareRecurrentPrompt {
                return self.restoreEvaluationPrompt(tokens: tokens, logitsStart: logitsStart, prepare: prepareRecurrentPrompt)
            }
            #endif
            return 0
        }

        var prefixCount = min(currentPrevInput.commonPrefix(with: tokens).count, logitsStart)
        let otherSeqId: Int32? = if seqId == evalSeqId {
            inputPredictionSeqId
        } else if seqId == inputPredictionSeqId {
            evalSeqId
        } else {
            nil
        }
        if let otherSeqId, let otherPrevInput = self.prevInputBySeq[otherSeqId] {
            let copiedPrefixCount = min(otherPrevInput.commonPrefix(with: tokens).count, logitsStart)
            if copiedPrefixCount > prefixCount {
                guard self.removeSequence(seqId, from: 0) else { return nil }
                self.copySequencePrefix(from: otherSeqId, to: seqId, count: copiedPrefixCount)
                prefixCount = copiedPrefixCount
            }
        }
        return self.removeSequence(seqId, from: prefixCount) ? prefixCount : nil
    }

    #if Zenzai && !ZenzaiCPU && os(macOS)
    private func prepareSurroundingContext(
        tokens: [NeuralToken], logitsStart: Int, promptTokenCount: Int
    ) -> Int? {
        let cachedCount = self.evaluationPromptPrefix.count
        if cachedCount > 0, cachedCount <= logitsStart, tokens.starts(with: self.evaluationPromptPrefix),
           self.context.sequencePosition(self.evaluationPromptSeqId) == Int32(self.evaluationHistoryLength + cachedCount - 1) {
            return cachedCount
        }
        // Cache the exact tokens through the input tag, including surrounding document text.
        let tag = self.inputTagTokens
        let lastStart = min(promptTokenCount, tokens.count) - tag.count
        guard !tag.isEmpty, lastStart >= 0,
              let separator = (0...lastStart).reversed().first(where: { tokens[$0 ..< $0 + tag.count].elementsEqual(tag) }) else {
            return nil
        }
        let count = separator + tag.count
        guard count >= 8, count <= logitsStart else { return nil }
        let prefix = tokens.prefix(count)
        let lastPosition = Int32(self.evaluationHistoryLength + count - 1)
        self.evaluationPromptPrefix = []
        guard self.removeSequence(self.evaluationPromptSeqId, from: 0),
              self.copyEvaluationHistory(to: self.evaluationPromptSeqId) else {
            return nil
        }
        guard self.context.decode(prefix, position: self.evaluationHistoryLength,
                                  sequence: self.evaluationPromptSeqId, logitsStart: count),
              self.context.sequencePosition(self.evaluationPromptSeqId) == lastPosition else {
            _ = self.removeSequence(self.evaluationPromptSeqId, from: 0)
            return nil
        }
        self.evaluationPromptPrefix = Array(prefix)
        return count
    }
    #endif

    #if ZenzaiCPU && os(macOS)
    private func restoreEvaluationPrompt(
        tokens: [NeuralToken],
        logitsStart: Int,
        prepare: Bool
    ) -> Int? {
        let minimumPrefixCount = 16
        guard logitsStart >= minimumPrefixCount else { return 0 }
        let promptCount = self.evaluationPromptPrefix.count
        if promptCount == 0 || promptCount > logitsStart
            || !tokens.starts(with: self.evaluationPromptPrefix)
            || self.context.sequencePosition(self.evaluationPromptSeqId) != Int32(promptCount - 1) {
            guard prepare else { return 0 }
            self.evaluationPromptPrefix = []
            guard self.removeSequence(self.evaluationPromptSeqId, from: 0) else { return 0 }
            // Save the state immediately before the first requested logits row.
            guard self.context.decode(tokens.prefix(logitsStart), position: 0,
                                      sequence: self.evaluationPromptSeqId, logitsStart: logitsStart),
                  self.context.sequencePosition(self.evaluationPromptSeqId) == Int32(logitsStart - 1) else {
                _ = self.removeSequence(self.evaluationPromptSeqId, from: 0)
                return 0
            }
            self.evaluationPromptPrefix = Array(tokens.prefix(logitsStart))
        }
        let count = self.evaluationPromptPrefix.count
        self.copySequencePrefix(from: self.evaluationPromptSeqId, to: self.evalSeqId, count: count)
        guard self.context.sequencePosition(self.evalSeqId) == Int32(count - 1) else {
            return self.removeSequence(self.evalSeqId, from: 0) ? 0 : nil
        }
        return count
    }
    #endif

    private func getLogits(
        tokens: [NeuralToken],
        logits_start_index: Int = 0,
        seqId: Int32 = 0,
        prepareRecurrentPrompt: Bool? = nil,
        promptTokenCount: Int = 0
    ) -> UnsafeMutablePointer<Float>? {
        guard tokens.count <= Int(self.n_len), tokens.indices.contains(logits_start_index) else { return nil }
        guard let prefixCacheCount = self.reusePrefix(
            tokens: tokens,
            logitsStart: logits_start_index,
            seqId: seqId,
            prepareRecurrentPrompt: prepareRecurrentPrompt,
            promptTokenCount: promptTokenCount
        ) else {
            debug("llama sequence reset failed")
            self.prevInputBySeq.removeValue(forKey: seqId)
            return nil
        }
        let historyOffset = seqId == self.evalSeqId ? self.evaluationHistoryLength : 0
        if !self.context.decode(tokens.dropFirst(prefixCacheCount),
                                position: historyOffset + prefixCacheCount,
                                sequence: seqId, logitsStart: logits_start_index - prefixCacheCount) {
            debug("llama_decode() failed")
            self.prevInputBySeq.removeValue(forKey: seqId)
            _ = self.removeSequence(seqId, from: 0)
            #if (Zenzai || ZenzaiCPU) && os(macOS)
            if !self.evaluationPromptPrefix.isEmpty {
                self.evaluationPromptPrefix = []
                _ = self.removeSequence(self.evaluationPromptSeqId, from: 0)
            }
            #endif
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

    func evaluationLogits(
        tokens: [NeuralToken], startOffset: Int, prepareRecurrentPrompt: Bool? = nil, promptTokenCount: Int = 0
    ) -> UnsafeMutablePointer<Float>? {
        self.getLogits(
            tokens: tokens, logits_start_index: startOffset, seqId: evalSeqId,
            prepareRecurrentPrompt: prepareRecurrentPrompt, promptTokenCount: promptTokenCount
        )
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
