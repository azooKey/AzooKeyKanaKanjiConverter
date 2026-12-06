import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// The directory and state.bin format used by the Desktop trial.
struct NagamochiHistoryDisk {
    private static let header = Data("azooKey.goose-state.v1\n".utf8)
    private static let digestSize = 32
    private static let maxSnapshotSize = 64 * 1024 * 1024

    let directory: URL
    private let modelDigest: Data

    init(directory: URL, model: URL) throws {
        guard directory.isFileURL, model.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        self.directory = directory
        self.modelDigest = try Self.digest(Data(contentsOf: model, options: .mappedIfSafe))
    }

    private var liveFile: URL { self.directory.appendingPathComponent("state.bin") }
    var checkpointDirectory: URL {
        let modelID = self.modelDigest.map { String(format: "%02x", $0) }.joined()
        return self.directory.appendingPathComponent("checkpoints", isDirectory: true)
            .appendingPathComponent(modelID, isDirectory: true)
    }

    func restore() -> Data? {
        let checksumStart = Self.header.count + Self.digestSize
        let snapshotStart = checksumStart + Self.digestSize
        guard let size = try? self.liveFile.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > snapshotStart, size <= snapshotStart + Self.maxSnapshotSize,
              let data = try? Data(contentsOf: self.liveFile, options: .mappedIfSafe),
              data.count == size, data.starts(with: Self.header),
              data[Self.header.count..<checksumStart] == self.modelDigest else { return nil }
        let snapshot = data[snapshotStart...]
        guard (try? Self.digest(snapshot)) == data[checksumStart..<snapshotStart] else { return nil }
        return snapshot
    }

    func save(_ snapshot: Data) throws {
        guard !snapshot.isEmpty, snapshot.count <= Self.maxSnapshotSize else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var data = Self.header
        data.append(self.modelDigest)
        data.append(try Self.digest(snapshot))
        data.append(snapshot)
        try data.write(to: self.liveFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: self.liveFile.path)
    }

    func clear() throws {
        // Other model versions have their own checkpoint directories.
        for url in [self.liveFile, self.checkpointDirectory] {
            do {
                try FileManager.default.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                continue
            }
        }
    }

    private static func digest(_ data: Data) throws -> Data {
        #if canImport(CryptoKit)
        return Data(SHA256.hash(data: data))
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }
}
