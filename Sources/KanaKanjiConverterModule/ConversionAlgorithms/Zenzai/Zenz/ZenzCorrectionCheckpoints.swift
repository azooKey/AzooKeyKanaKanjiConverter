import Foundation
import SwiftUtils
#if canImport(CZenzBackend)
import CZenzBackend
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

extension KanaKanjiConverter {
    /// The local text visible around the conversion before the span is committed.
    public struct ZenzaiCheckpointContext: Equatable, Sendable {
        public let documentID: String?
        public let left: String
        public let right: String
        public let previousSurface: String?
        public let inferDocumentScope: Bool
        public let useLearnedCandidates: Bool
        /// Additional search keys for each correction in the recorded batch.
        public var correctionTerms: [Int: [ZenzaiCheckpointTerm]]

        public init(documentID: String? = nil, left: String = "", right: String = "",
                    previousSurface: String? = nil, inferDocumentScope: Bool = false, useLearnedCandidates: Bool = false,
                    correctionTerms: [Int: [ZenzaiCheckpointTerm]] = [:]) {
            self.documentID = documentID
            self.left = String(left.suffix(40))
            self.right = String(right.prefix(40))
            self.previousSurface = previousSurface
            self.inferDocumentScope = inferDocumentScope
            self.useLearnedCandidates = useLearnedCandidates
            self.correctionTerms = correctionTerms
        }
    }

    public struct ZenzaiCheckpointLookup: Sendable {
        public let matched: Bool
        public let restored: Bool
        public let elapsedNanoseconds: UInt64
    }
}

public struct ZenzaiCheckpointTerm: Hashable, Codable, Sendable {
    public let reading: String
    public let surface: String

    public init(reading: String, surface: String) {
        self.reading = ZenzCorrectionCheckpoints.normalizedReading(reading)
        self.surface = surface
    }

    var canUseAsDictionaryHistory: Bool {
        [self.reading, self.surface].allSatisfy { text in
            !text.isEmpty && text.count <= ZenzCorrectionCheckpoints.maxReadingLength && !text.contains(where: \.isNewline)
                && !text.unicodeScalars.contains { (0xEE00...0xEE08).contains($0.value) }
        }
    }

    public static func fromConfirmedCandidate(_ candidate: Candidate, includeWords: Bool) -> [Self] {
        let reading = candidate.data.map(\.ruby).joined()
        guard candidate.isLearningTarget, !reading.isEmpty, !candidate.text.isEmpty else { return [] }
        let whole = Self(reading: reading, surface: candidate.text)
        guard includeWords else { return [whole] }
        return [whole] + candidate.data.filter(DicdataStore.needWValueMemory).map {
            .init(reading: $0.ruby, surface: $0.word)
        }
    }
}

/// A bounded, model-specific checkpoint index. State payloads live in separate files
/// so only the selected checkpoint and the small read cache need to be resident.
final class ZenzCorrectionCheckpoints {
    private static let capacity = 256
    private static let memoryCapacity = 8
    fileprivate static let maxReadingLength = 256
    private static let maxStateSize = 64 * 1024 * 1024
    private static let maxIndexSize = 8 * 1024 * 1024

    struct Key: Hashable, Codable {
        let documentID: String?
        let scope: UInt64?
        let unscopedContext: String?
        let reading: String
        let surface: String

        var term: ZenzaiCheckpointTerm { .init(reading: self.reading, surface: self.surface) }
    }

    struct Entry: Codable {
        let key: Key
        let id: UInt64
        let position: Int
        let size: Int
        let digest: Data
        let bigrams: Set<UInt64>
        let aliases: [ZenzaiCheckpointTerm]?
        var lastAccess: UInt64

        var scope: UInt64? { self.key.scope }
    }

    private struct Index: Codable {
        let entries: [Entry]
        let scopes: Data?
    }

    let directoryURL: URL
    private var indexURL: URL { self.directoryURL.appendingPathComponent("index-v1.plist") }
    private var clock: UInt64 = 0
    private var entries: [Key: Entry] = [:]
    private(set) var terms: Set<ZenzaiCheckpointTerm> = []
    private var keysByTerm: [ZenzaiCheckpointTerm: Set<Key>] = [:]
    private var readings: [String: Set<Key>] = [:]
    private var prefixes: [String: Set<Key>] = [:]
    private var states: [UInt64: Data] = [:]
    private var memoryLRU: [UInt64] = []
    private var retiredFiles: Set<UInt64> = []
    private var savedScopes: Data?
    private var indexChanged = false
    private var checkpointsChanged = false

    init(directoryURL: URL, livePosition: Int, scopes: GooseDocumentScopes) throws {
        self.directoryURL = directoryURL
        try self.createDirectory()
        if let size = try? self.indexURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size <= Self.maxIndexSize,
           let data = try? Data(contentsOf: self.indexURL),
           let index = try? PropertyListDecoder().decode(Index.self, from: data) {
            var seenIDs: Set<UInt64> = []
            let recent = index.entries.sorted { $0.lastAccess > $1.lastAccess }.prefix(Self.capacity)
            for entry in recent where entry.position > 0 && entry.position <= livePosition
                && entry.size > 0 && entry.size <= Self.maxStateSize
                && entry.id > 0 && entry.lastAccess >= entry.id && entry.lastAccess < UInt64.max / 2
                && (entry.key.scope ?? 0) < UInt64.max / 2
                && !entry.key.reading.isEmpty && entry.key.reading.count <= Self.maxReadingLength {
                guard self.entries[entry.key] == nil, seenIDs.insert(entry.id).inserted else { continue }
                self.insert(entry)
                self.clock = max(self.clock, entry.lastAccess)
            }
            if !self.entries.isEmpty, self.entries.count == index.entries.count,
               let data = index.scopes, scopes.restore(data) {
                self.savedScopes = data
            }
            scopes.reserveScopeIDs(through: self.entries.keys.compactMap(\.scope).max() ?? 0)
            self.indexChanged = self.entries.count != index.entries.count
            self.checkpointsChanged = self.indexChanged
        }
        // Files from a crash before publishing the new index have no live references.
        if let files = try? FileManager.default.contentsOfDirectory(at: self.directoryURL, includingPropertiesForKeys: nil) {
            let ids = Set(self.entries.values.map(\.id))
            for file in files where file.pathExtension == "bin" {
                if let id = UInt64(file.deletingPathExtension().lastPathComponent) {
                    self.clock = max(self.clock, min(id, UInt64.max / 2))
                    if !ids.contains(id) { try? FileManager.default.removeItem(at: file) }
                }
            }
        }
    }

    private func createDirectory() throws {
        try FileManager.default.createDirectory(
            at: self.directoryURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
    }

    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func file(for id: UInt64) -> URL {
        self.directoryURL.appendingPathComponent("\(id).bin")
    }

    private static func digest(_ data: Data) -> Data {
        #if canImport(CryptoKit)
        return Data(SHA256.hash(data: data))
        #else
        return Data()
        #endif
    }

    private static func encode(_ state: Data) -> Data {
        #if canImport(CZenzBackend)
        let size = azk_rwkv7_int4_size(state.count)
        guard size > 0 else { return state }
        var encoded = Data(count: size)
        let packed = state.withUnsafeBytes { source in
            encoded.withUnsafeMutableBytes { destination in
                azk_rwkv7_pack_int4(source.bindMemory(to: UInt8.self).baseAddress, state.count,
                                   destination.bindMemory(to: UInt8.self).baseAddress, size)
            }
        }
        return packed ? encoded : state
        #else
        return state
        #endif
    }

    private static func decode(_ checkpoint: Data) -> Data? {
        #if canImport(CZenzBackend)
        return checkpoint.withUnsafeBytes { source in
            let input = source.bindMemory(to: UInt8.self).baseAddress
            guard azk_rwkv7_is_int4(input, checkpoint.count) else { return checkpoint }
            let size = azk_rwkv7_native_size(input, checkpoint.count)
            guard size > 0 else { return nil }
            var state = Data(count: size)
            let restored = state.withUnsafeMutableBytes { destination in
                azk_rwkv7_unpack_int4(input, checkpoint.count,
                                     destination.bindMemory(to: UInt8.self).baseAddress, size)
            }
            return restored ? state : nil
        }
        #else
        return checkpoint
        #endif
    }

    private func remember(_ data: Data, for id: UInt64) {
        self.states[id] = data
        self.memoryLRU.removeAll { $0 == id }
        self.memoryLRU.append(id)
        if self.memoryLRU.count > Self.memoryCapacity {
            self.states.removeValue(forKey: self.memoryLRU.removeFirst())
        }
    }

    func load(_ entry: Entry) -> Data? {
        if let data = self.states[entry.id] {
            self.remember(data, for: entry.id)
            return Self.decode(data)
        }
        let url = self.file(for: entry.id)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size == entry.size,
              let data = try? Data(contentsOf: url), data.count == entry.size,
              Self.digest(data) == entry.digest else { return nil }
        self.remember(data, for: entry.id)
        return Self.decode(data)
    }

    private func insert(_ entry: Entry) {
        let key = entry.key
        self.entries[key] = entry
        for term in [key.term] + (entry.aliases ?? []).filter(Self.validAlias) {
            self.terms.insert(term)
            self.keysByTerm[term, default: []].insert(key)
        }
        self.readings[key.reading, default: []].insert(key)
        for prefix in Self.indexPrefixes(key.reading) {
            self.prefixes[prefix, default: []].insert(key)
        }
    }

    func remove(_ key: Key) {
        guard let entry = self.entries.removeValue(forKey: key) else { return }
        self.states.removeValue(forKey: entry.id)
        self.memoryLRU.removeAll { $0 == entry.id }
        self.retiredFiles.insert(entry.id)
        self.readings[key.reading]?.remove(key)
        if self.readings[key.reading]?.isEmpty == true { self.readings.removeValue(forKey: key.reading) }
        for term in [key.term] + (entry.aliases ?? []) {
            self.keysByTerm[term]?.remove(key)
            if self.keysByTerm[term]?.isEmpty == true {
                self.keysByTerm.removeValue(forKey: term)
                self.terms.remove(term)
            }
        }
        for prefix in Self.indexPrefixes(key.reading) {
            self.prefixes[prefix]?.remove(key)
            if self.prefixes[prefix]?.isEmpty == true { self.prefixes.removeValue(forKey: prefix) }
        }
        self.indexChanged = true
        self.checkpointsChanged = true
    }

    func removeAll() {
        for key in Array(self.entries.keys) {
            self.remove(key)
        }
        self.savedScopes = nil
        self.indexChanged = true
        self.checkpointsChanged = true
        do {
            try FileManager.default.removeItem(at: self.directoryURL)
            self.retiredFiles.removeAll()
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            self.retiredFiles.removeAll()
        } catch {
            NSLog("Could not clear Goose checkpoints: %@", error.localizedDescription)
        }
    }

    private static func validAlias(_ term: ZenzaiCheckpointTerm) -> Bool {
        !term.reading.isEmpty && !term.surface.isEmpty
            && term.reading.count <= Self.maxReadingLength && term.surface.count <= Self.maxReadingLength
    }

    func store(reading: String, surface: String, state: Data, position: Int,
               context: KanaKanjiConverter.ZenzaiCheckpointContext, scope: UInt64?, aliases: [ZenzaiCheckpointTerm] = []) {
        let key = Key(
            documentID: context.documentID,
            scope: context.documentID == nil ? scope : nil,
            unscopedContext: context.documentID == nil && scope == nil ? context.left + "\u{0}" + context.right : nil,
            reading: Self.normalizedReading(reading), surface: surface
        )
        // Keep the previous manifest's payloads until the replacement is written.
        // If writing the manifest keeps failing, bound the extra disk use.
        guard !key.reading.isEmpty, key.reading.count <= Self.maxReadingLength,
              !state.isEmpty, state.count <= Self.maxStateSize, self.retiredFiles.count < Self.capacity else { return }
        let payload = Self.encode(state)
        self.clock += 1
        let id = self.clock
        do {
            try self.createDirectory()
            try self.write(payload, to: self.file(for: id))
        } catch {
            try? FileManager.default.removeItem(at: self.file(for: id))
            NSLog("Could not save a Goose checkpoint: %@", error.localizedDescription)
            return
        }
        if self.entries[key] != nil {
            self.remove(key)
        } else if self.entries.count == Self.capacity,
                  let oldest = self.entries.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key {
            self.remove(oldest)
        }
        let distinctAliases = Set(aliases.filter { $0 != key.term && Self.validAlias($0) })
            .sorted { ($0.reading, $0.surface) < ($1.reading, $1.surface) }
        self.insert(.init(key: key, id: id, position: position, size: payload.count,
                          digest: Self.digest(payload), bigrams: Self.bigrams(context),
                          aliases: distinctAliases.isEmpty ? nil : distinctAliases, lastAccess: id))
        self.remember(payload, for: id)
        self.indexChanged = true
        self.checkpointsChanged = true
    }

    func flush(scopes: GooseDocumentScopes, includeNewScopes: Bool) throws {
        guard self.indexChanged || (includeNewScopes && scopes.isDirty && !self.entries.isEmpty) else { return }
        let saveScopes = self.checkpointsChanged || includeNewScopes
        let scopeData = self.entries.isEmpty ? nil : (saveScopes ? scopes.snapshot() : self.savedScopes)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try self.createDirectory()
        try self.write(encoder.encode(Index(entries: Array(self.entries.values), scopes: scopeData)), to: self.indexURL)
        self.savedScopes = scopeData
        if saveScopes { scopes.didSave() }
        self.indexChanged = false
        self.checkpointsChanged = false
        for id in self.retiredFiles {
            try? FileManager.default.removeItem(at: self.file(for: id))
        }
        self.retiredFiles.removeAll()
    }

    static func normalizedReading(_ reading: String) -> String {
        reading.precomposedStringWithCompatibilityMapping.toKatakana().filter { !$0.isWhitespace }
    }

    private static func indexPrefixes(_ reading: String) -> [String] {
        let count = min(reading.count, Self.maxReadingLength + 1)
        return count > 3 ? (3..<count).map { String(reading.prefix($0)) } : []
    }

    private static func bigrams(_ context: KanaKanjiConverter.ZenzaiCheckpointContext) -> Set<UInt64> {
        var out: Set<UInt64> = []
        for side in [context.left, context.right] {
            let scalars = side.precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars
            var previous: UInt32?
            for scalar in scalars where CharacterSet.alphanumerics.contains(scalar) {
                if let previous {
                    out.insert(UInt64(previous) << 32 | UInt64(scalar.value))
                }
                previous = scalar.value
            }
        }
        return out
    }

    func select(terms: Set<ZenzaiCheckpointTerm>, context: KanaKanjiConverter.ZenzaiCheckpointContext,
                scopes: GooseDocumentScopes, competingReadings: Set<String> = []) -> Entry? {
        var groups: [Set<Key>] = []
        var alternatives: [String: Set<Key>] = [:]
        for term in terms {
            guard let keys = self.keysByTerm[term] else { continue }
            if competingReadings.contains(term.reading) {
                alternatives[term.reading, default: []].formUnion(keys)
            } else {
                groups.append(keys)
            }
        }
        groups.append(contentsOf: alternatives.values)
        guard !groups.isEmpty else { return nil }
        if groups.count == 1, groups[0].count == 1, let key = groups[0].first {
            return self.touch(key)
        }
        let scope = context.inferDocumentScope && context.documentID == nil
            ? scopes.lookup(left: context.left, right: context.right) : nil
        let bigrams = Self.bigrams(context)
        func score(_ entry: Entry) -> (Int, Double, Int, Int, UInt64) {
            let sameDocument = context.documentID.map { $0 == entry.key.documentID } ?? (scope != nil && scope == entry.scope)
            let overlap = entry.bigrams.intersection(bigrams).count
            let similarity = Double(overlap) / Double(max(1, min(entry.bigrams.count, bigrams.count)))
            return (sameDocument ? 1 : 0, similarity, overlap, entry.position, entry.id)
        }
        let keys = Set(groups.compactMap { group in
            group.compactMap { self.entries[$0] }.max { score($0) < score($1) }?.key
        })
        // Multiple terms may refer to the same snapshot. Conflicting snapshots
        // leave the live state in place.
        guard keys.count == 1, let chosen = keys.first else { return nil }
        return self.touch(chosen)
    }

    func select(reading raw: String, context: KanaKanjiConverter.ZenzaiCheckpointContext,
                scopes: GooseDocumentScopes) -> Entry? {
        let reading = Self.normalizedReading(raw)
        let exactMatches = self.readings[reading] ?? []
        var candidates = exactMatches
        candidates.formUnion(self.prefixes[reading] ?? [])
        for prefix in Self.indexPrefixes(reading) {
            candidates.formUnion(self.readings[prefix] ?? [])
        }
        guard !candidates.isEmpty else { return nil }
        let bigrams = Self.bigrams(context)
        let scope = context.inferDocumentScope && context.documentID == nil
            ? scopes.lookup(left: context.left, right: context.right) : nil
        func belongsToCurrentDocument(_ key: Key, _ entry: Entry) -> Bool {
            if let documentID = context.documentID { return documentID == key.documentID }
            return scope != nil && scope == entry.scope
        }
        let scopedSpellings = Set(exactMatches.compactMap { key -> String? in
            guard let entry = self.entries[key], belongsToCurrentDocument(key, entry) else { return nil }
            return key.surface
        })
        var best: (key: Key, score: (Int, Int, Double, Int, Int, UInt64))?
        for key in candidates {
            guard let entry = self.entries[key] else { continue }
            let sameDocument = belongsToCurrentDocument(key, entry)
            let exact = key.reading == reading
            let overlap = entry.bigrams.intersection(bigrams).count
            let similarity = Double(overlap) / Double(max(1, min(entry.bigrams.count, bigrams.count)))
            let allowed = if exact {
                (sameDocument && (scopedSpellings.count < 2 || (overlap >= 2 && similarity >= 0.10)))
                    || (overlap >= 3 && similarity >= 0.22)
            } else {
                (sameDocument && overlap >= 2 && similarity >= 0.16) || (overlap >= 5 && similarity >= 0.35)
            }
            guard allowed else { continue }
            let score = (sameDocument ? 1 : 0, exact ? 1 : 0, similarity, overlap, entry.position, entry.id)
            if best.map({ score > $0.score }) ?? true {
                best = (key, score)
            }
        }
        return best.flatMap { self.touch($0.key) }
    }

    private func touch(_ key: Key) -> Entry? {
        guard var selected = self.entries[key] else { return nil }
        if selected.lastAccess != self.clock {
            self.clock += 1
            selected.lastAccess = self.clock
            self.entries[key] = selected
            self.indexChanged = true
        }
        return selected
    }
}
