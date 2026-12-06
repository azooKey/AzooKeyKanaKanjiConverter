import Foundation
import SwiftUtils
#if os(macOS)
import CryptoKit
import Darwin
#endif

struct NagamochiCorrectionTerm: Codable, Hashable {
    let reading: String
    let surface: String

    init?(reading: String, surface: String) {
        let reading = Self.normalize(reading)
        guard [reading, surface].allSatisfy({
            !$0.isEmpty && $0.utf8.count <= 1024 && !$0.contains(where: \.isNewline)
                && !$0.unicodeScalars.contains { (0xEE00...0xEE08).contains($0.value) }
        }) else { return nil }
        self.reading = reading
        self.surface = surface
    }

    static func normalize(_ reading: String) -> String {
        reading.precomposedStringWithCompatibilityMapping.toKatakana().filter { !$0.isWhitespace }
    }
}

final class NagamochiCorrectionHistory {
    struct Context: Codable, Equatable {
        let left: String
        let right: String

        init(_ mode: ConvertRequestOptions.ZenzaiVersionDependentMode) {
            if case let .v3(config) = mode {
                self.left = String((config.leftSideContext ?? "").suffix(40))
                self.right = String((config.rightSideContext ?? "").prefix(40))
            } else {
                self.left = ""
                self.right = ""
            }
        }

        func overlap(with other: Self) -> Int {
            func pairs(_ text: String) -> Set<String> {
                Set(zip(text, text.dropFirst()).map { String([$0, $1]) })
            }
            return pairs(self.left).intersection(pairs(other.left)).count
                + pairs(self.right).intersection(pairs(other.right)).count
        }
    }

    struct Entry: Codable {
        let id: UUID
        let term: NagamochiCorrectionTerm
        let aliases: [NagamochiCorrectionTerm]
        let context: Context
        let position: Int
        let size: Int
        let digest: Data

        var terms: Set<NagamochiCorrectionTerm> { Set([self.term] + self.aliases) }
    }

    private struct Index: Codable {
        let entries: [Entry]
    }

    static let maxStateSize = 16 * 1024 * 1024
    private static let capacity = 256
    private static let maxIndexSize = 2 * 1024 * 1024
    private let directory: URL
    private var indexURL: URL { self.directory.appendingPathComponent("index-v1.plist") }
    private var entries: [Entry] = []
    private var indexModificationDate: Date?
    private(set) var terms: Set<NagamochiCorrectionTerm> = []

    init(root: URL, model: URL, library: URL) throws {
        guard root.isFileURL, model.isFileURL, library.isFileURL else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let modelID = try Self.fingerprint(file: model)
        let backendID = try Self.fingerprint(file: library)
        self.directory = root.appendingPathComponent("nagamochi-corrections-v1", isDirectory: true)
            .appendingPathComponent(modelID, isDirectory: true)
            .appendingPathComponent(backendID, isDirectory: true)
        self.refresh()
    }

    func refresh() {
        let updated = try? self.indexURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        guard updated != self.indexModificationDate else { return }
        self.loadIndex()
    }

    func previous(term: NagamochiCorrectionTerm, context: Context) -> Entry? {
        self.entries.last { $0.term == term && $0.context == context }
    }

    func select(matching terms: Set<NagamochiCorrectionTerm>, context: Context) -> Entry? {
        // Reactivate a state only when the matching dictionary spans agree.
        let matches = Set(terms.map(\.reading)).compactMap { reading in
            self.entries.enumerated().filter { item in
                item.element.terms.contains { $0.reading == reading }
            }.max {
                ($0.element.context.overlap(with: context), $0.offset)
                    < ($1.element.context.overlap(with: context), $1.offset)
            }?.element
        }
        guard let first = matches.first, matches.allSatisfy({ $0.id == first.id }) else { return nil }
        return first
    }

    func load(_ entry: Entry) -> Data? {
        let url = self.file(entry.id)
        guard (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == entry.size,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count == entry.size, (try? Self.digest(data)) == entry.digest else { return nil }
        return data
    }

    func store(term: NagamochiCorrectionTerm, aliases: [NagamochiCorrectionTerm], context: Context,
               state: Data, position: Int) throws {
        guard !state.isEmpty, state.count <= Self.maxStateSize,
              position > 0, position < Int(Int32.max) - 512 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try self.withWriteLock {
            self.loadIndex()
            let entry = try Entry(id: UUID(), term: term, aliases: Array(aliases.prefix(16)), context: context,
                                  position: position, size: state.count, digest: Self.digest(state))
            let payload = self.file(entry.id)
            try state.write(to: payload, options: .atomic)
            var next = self.entries.filter { $0.term != term || $0.context != context }
            next.append(entry)
            do {
                try self.writeIndex(Array(next.suffix(Self.capacity)))
            } catch {
                try? FileManager.default.removeItem(at: payload)
                throw error
            }
        }
    }

    func clear() throws {
        try self.withWriteLock {
            try self.writeIndex([])
        }
    }

    private func loadIndex() {
        let attributes = try? self.indexURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        self.indexModificationDate = attributes?.contentModificationDate
        guard let size = attributes?.fileSize, size <= Self.maxIndexSize,
              let bytes = try? Data(contentsOf: self.indexURL), bytes.count <= Self.maxIndexSize,
              let index = try? PropertyListDecoder().decode(Index.self, from: bytes) else {
            self.entries = []
            self.terms = []
            return
        }
        self.entries = index.entries.suffix(Self.capacity).filter {
            (1...Self.maxStateSize).contains($0.size) && $0.position > 0 && $0.position < Int(Int32.max) - 512
                && $0.digest.count == 32
        }
        self.terms = Set(self.entries.flatMap(\.terms))
    }

    private func writeIndex(_ entries: [Entry]) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(Index(entries: entries))
        guard data.count <= Self.maxIndexSize else { throw CocoaError(.fileWriteOutOfSpace) }
        try data.write(to: self.indexURL, options: .atomic)
        self.loadIndex()
        let active = Set(entries.map(\.id))
        // Old states can be collected only after publishing the new index.
        if let files = try? FileManager.default.contentsOfDirectory(at: self.directory, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "bin" {
                if let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent), !active.contains(id) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    private func file(_ id: UUID) -> URL {
        self.directory.appendingPathComponent(id.uuidString + ".bin")
    }

    private func withWriteLock<T>(_ body: () throws -> T) throws -> T {
        #if os(macOS)
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = self.directory.appendingPathComponent("write.lock")
        let descriptor = url.path.withCString { open($0, O_CREAT | O_RDWR, 0o600) }
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        return try body()
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }

    private static func fingerprint(file: URL) throws -> String {
        try self.digest(Data(contentsOf: file, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
    }

    private static func digest(_ data: Data) throws -> Data {
        #if os(macOS)
        return Data(SHA256.hash(data: data))
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }
}
