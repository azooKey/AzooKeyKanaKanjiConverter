import Foundation

typealias NeuralToken = Int32

#if (Zenzai || ZenzaiCPU) && AZKZenzFramework
import ZenzBackend
#else
import CZenzBackend
#endif

/// The function table and all native handles belong to this bundled framework.
private final class NeuralLibrary: @unchecked Sendable {
    static let shared = NeuralLibrary()
    let api: azk_neural_api_v1?

    private init() {
        #if (Zenzai || ZenzaiCPU) && AZKZenzFramework
        let entry = azk_neural_backend_v1()
        #else
        let entry = azk_linked_neural_backend_v1()
        #endif
        if let entry, entry.pointee.size == MemoryLayout<azk_neural_api_v1>.size {
            self.api = entry.pointee
        } else {
            self.api = nil
        }
    }
}

final class NeuralRuntimeModel {
    private let handle: OpaquePointer

    private let api: azk_neural_api_v1

    private static let defaultCPUOnly: Bool = {
        #if ZenzaiCPU
        true
        #else
        false
        #endif
    }()

    private let cpuOnly: Bool

    init(path: String, cpuOnly: Bool? = nil) throws {
        let cpuOnly = cpuOnly ?? Self.defaultCPUOnly
        guard let api = NeuralLibrary.shared.api, let handle = api.load_model(path, cpuOnly) else {
            throw ZenzError.couldNotLoadModel(path: path)
        }
        self.api = api
        self.handle = handle
        self.cpuOnly = cpuOnly
    }

    deinit {
        self.api.free_model(self.handle)
    }

    var vocabularySize: Int { Int(self.api.vocab_size(self.handle)) }
    var bos: NeuralToken { self.api.bos(self.handle) }
    var eos: NeuralToken { self.api.eos(self.handle) }

    func tokenize(_ text: String, byteCount: Int32, into buffer: UnsafeMutablePointer<NeuralToken>, capacity: Int32, addBOS: Bool) -> Int {
        Int(self.api.tokenize(self.handle, text, byteCount, buffer, capacity, addBOS))
    }

    func tokenPiece(_ token: NeuralToken, into buffer: UnsafeMutablePointer<CChar>, capacity: Int32) -> Int32 {
        self.api.token_piece(self.handle, token, buffer, capacity)
    }

    func makeContext(threads: Int32) throws -> NeuralRuntimeContext {
        guard let context = self.api.create_context(self.handle, threads, false, self.cpuOnly) else {
            throw ZenzError.couldNotLoadContext
        }
        return NeuralRuntimeContext(model: self, api: self.api, handle: context)
    }
}

final class NeuralRuntimeContext {
    private let model: NeuralRuntimeModel
    private let api: azk_neural_api_v1
    private let handle: OpaquePointer

    fileprivate init(model: NeuralRuntimeModel, api: azk_neural_api_v1, handle: OpaquePointer) {
        self.model = model
        self.api = api
        self.handle = handle
    }

    deinit {
        self.api.free_context(self.handle)
    }

    func decode(_ tokens: ArraySlice<NeuralToken>, position: Int, sequence: Int32, logitsStart: Int) -> Bool {
        tokens.withUnsafeBufferPointer {
            self.api.decode(self.handle, $0.baseAddress, Int32($0.count), Int32(position), sequence, Int32(logitsStart)) == 0
        }
    }

    var logits: UnsafeMutablePointer<Float>? { self.api.logits(self.handle) }

    @discardableResult
    func removeSequence(_ sequence: Int32, from start: Int32) -> Bool {
        self.api.remove_sequence(self.handle, sequence, start, -1)
    }

    func copySequence(from source: Int32, to destination: Int32, end: Int32) {
        self.api.copy_sequence(self.handle, source, destination, 0, end)
    }

    func sequencePosition(_ sequence: Int32) -> Int32 {
        self.api.sequence_position(self.handle, sequence)
    }
}
