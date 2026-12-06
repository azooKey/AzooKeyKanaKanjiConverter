import Foundation
#if os(macOS) && arch(arm64) && (Zenzai || ZenzaiCPU)
import Darwin
#endif

typealias NeuralToken = Int32

#if (Zenzai || ZenzaiCPU) && AZKZenzFramework
import ZenzBackend
#else
import CZenzBackend
#endif

/// Keeps a backend and its function table alive as long as a native model uses them.
private final class NeuralLibrary: @unchecked Sendable {
    static let shared = NeuralLibrary()
    let api: azk_neural_api_v1?
    #if os(macOS) && arch(arm64) && (Zenzai || ZenzaiCPU)
    private let dynamicHandle: UnsafeMutableRawPointer?
    #endif

    private init() {
        #if os(macOS) && arch(arm64) && (Zenzai || ZenzaiCPU)
        self.dynamicHandle = nil
        #endif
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
    static func load(_ backend: ZenzaiBackend) throws -> NeuralLibrary {
        switch backend {
        case .zenz:
            return .shared
        case .nagamochi(let library):
            #if os(macOS) && arch(arm64) && (Zenzai || ZenzaiCPU)
            if let loaded = NeuralLibrary(url: library.absoluteURL) {
                return loaded
            }
            #endif
            throw ZenzError.couldNotLoadBackend(path: library.absoluteString)
        }
    }

    #if os(macOS) && arch(arm64) && (Zenzai || ZenzaiCPU)
    private init?(url: URL) {
        guard url.isFileURL, let handle = dlopen(url.path(percentEncoded: false), RTLD_NOW | RTLD_LOCAL | RTLD_FIRST) else {
            return nil
        }
        guard let symbol = dlsym(handle, "azk_neural_backend_v1"),
              let entry = unsafeBitCast(symbol, to: azk_neural_entry_v1.self)(),
              entry.pointee.size == MemoryLayout<azk_neural_api_v1>.size else {
            dlclose(handle)
            return nil
        }
        self.dynamicHandle = handle
        self.api = entry.pointee
    }

    deinit {
        if let dynamicHandle {
            dlclose(dynamicHandle)
        }
    }
    #endif
}

final class NeuralRuntimeModel {
    private let handle: OpaquePointer

    private let api: azk_neural_api_v1

    private let library: NeuralLibrary
    let backend: ZenzaiBackend
    var isRecurrent: Bool { self.backend.isRecurrent }

    private static let cpuOnly: Bool = {
        #if ZenzaiCPU
        true
        #else
        false
        #endif
    }()

    init(path: String, backend: ZenzaiBackend) throws {
        let library = try NeuralLibrary.load(backend)
        guard let api = library.api, let handle = api.load_model(path, Self.cpuOnly) else {
            throw ZenzError.couldNotLoadModel(path: path)
        }
        self.library = library
        self.backend = backend
        self.api = api
        self.handle = handle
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

    func makeContext(threads: Int32, useRecurrentHistory: Bool = false) throws -> NeuralRuntimeContext {
        guard let context = self.api.create_context(self.handle, threads, useRecurrentHistory, Self.cpuOnly) else {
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

    func copySequence(from source: Int32, to destination: Int32, start: Int32 = 0, end: Int32) {
        self.api.copy_sequence(self.handle, source, destination, start, end)
    }

    func snapshot(_ sequence: Int32) -> Data? {
        let size = self.api.state_size(self.handle, sequence)
        guard size > 0, size <= 64 * 1024 * 1024 else { return nil }
        var data = Data(count: size)
        let bytes = data.withUnsafeMutableBytes {
            self.api.read_state(self.handle, $0.bindMemory(to: UInt8.self).baseAddress, size, sequence)
        }
        return bytes == size ? data : nil
    }

    func restore(_ data: Data, into sequence: Int32) -> Bool {
        data.withUnsafeBytes {
            self.api.write_state(self.handle, $0.bindMemory(to: UInt8.self).baseAddress, data.count, sequence) == data.count
        }
    }

    func sequencePosition(_ sequence: Int32) -> Int32 {
        self.api.sequence_position(self.handle, sequence)
    }
}

func withNeuralCacheAutoreleasePool<T>(_ body: () throws -> T) rethrows -> T {
    #if canImport(ObjectiveC)
    try autoreleasepool(invoking: body)
    #else
    try body()
    #endif
}
