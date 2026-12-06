import Foundation

/// A bounded index of sampled substrings from text already confirmed.
final class GooseDocumentScopes {
    private let capacity: Int
    private var anchors: [UInt64: UInt64] = [:]
    private var insertionOrder: [UInt64] = []
    private var nextVictim = 0
    private var lastScope: UInt64 = 0
    private var scopeCount: UInt64 = 0
    private var tail: [UInt32] = []
    private(set) var isDirty = false

    init(capacity: Int = 180_000) {
        self.capacity = capacity
    }

    private func scalars(_ text: String) -> [UInt32] {
        text.precomposedStringWithCompatibilityMapping.unicodeScalars.compactMap {
            CharacterSet.alphanumerics.contains($0) ? $0.value : nil
        }
    }

    private func anchors(in text: [UInt32]) -> Set<UInt64> {
        guard text.count >= 8 else { return [] }
        var values: Set<UInt64> = []
        for start in 0...(text.count - 8) {
            let fragment = text[start..<(start + 8)]
            if fragment.first == fragment.last && fragment.first == text[start + 1] { continue }
            var value: UInt64 = 0xcbf29ce484222325
            for scalar in fragment { value = (value ^ UInt64(scalar)) &* 0x100000001b3 }
            if (value ^ (value >> 32)) & 3 == 0 { values.insert(value) }
        }
        return values
    }

    private func scope(matching candidates: Set<UInt64>) -> UInt64? {
        var votes: [UInt64: Int] = [:]
        for key in candidates {
            if let scope = self.anchors[key], scope > 0 { votes[scope, default: 0] += 1 }
        }
        var best: (UInt64, Int) = (0, 0)
        var runnerUp = 0
        for (scope, votes) in votes {
            if votes > best.1 {
                runnerUp = best.1
                best = (scope, votes)
            } else {
                runnerUp = max(runnerUp, votes)
            }
        }
        return best.1 >= 2 && best.1 >= runnerUp + 2 ? best.0 : nil
    }

    func lookup(left: String, right: String) -> UInt64? {
        self.scope(matching: self.anchors(in: self.scalars(left)).union(self.anchors(in: self.scalars(right))))
    }

    @discardableResult
    func append(left: String, surface: String) -> UInt64 {
        let prefix = self.scalars(left)
        let scope: UInt64
        if self.tail.count >= 4 && prefix.suffix(self.tail.count).elementsEqual(self.tail) {
            scope = self.lastScope
        } else if let recovered = self.scope(matching: self.anchors(in: prefix)) {
            scope = recovered
        } else {
            self.scopeCount &+= 1
            scope = self.scopeCount
        }
        let text = prefix + self.scalars(surface)
        for key in self.anchors(in: text).sorted() {
            if let previous = self.anchors[key] {
                // Shared substrings never vote for one particular scope.
                if previous != scope { self.anchors[key] = 0 }
                continue
            }
            if self.insertionOrder.count == self.capacity {
                self.anchors.removeValue(forKey: self.insertionOrder[self.nextVictim])
                self.insertionOrder[self.nextVictim] = key
                self.nextVictim = (self.nextVictim + 1) % self.capacity
            } else {
                self.insertionOrder.append(key)
            }
            self.anchors[key] = scope
        }
        self.lastScope = scope
        self.tail = Array(text.suffix(12))
        self.isDirty = true
        return scope
    }

    func reserveScopeIDs(through id: UInt64) {
        self.scopeCount = max(self.scopeCount, id)
    }

    func didSave() {
        self.isDirty = false
    }

    /// Keep the rollback order as well as the scope mapping over application restarts.
    func snapshot() -> Data {
        var words: [UInt64] = [1, self.scopeCount, self.lastScope, UInt64(self.nextVictim), UInt64(self.tail.count)]
        words.reserveCapacity(words.count + self.tail.count + 2 * self.insertionOrder.count)
        words.append(contentsOf: self.tail.map(UInt64.init))
        for key in self.insertionOrder {
            words.append(key)
            words.append(self.anchors[key, default: 0])
        }
        return words.withUnsafeBytes { Data($0) }
    }

    func restore(_ data: Data) -> Bool {
        let wordSize = MemoryLayout<UInt64>.size
        guard data.count.isMultiple(of: wordSize), data.count >= 5 * wordSize else { return false }
        return data.withUnsafeBytes { bytes in
            func word(_ index: Int) -> UInt64 {
                bytes.loadUnaligned(fromByteOffset: index * wordSize, as: UInt64.self)
            }
            let count = data.count / wordSize
            let scopeCount = word(1)
            let tailSize = word(4)
            guard word(0) == 1, scopeCount < UInt64.max / 2, word(2) <= scopeCount, tailSize <= 12 else { return false }
            let firstAnchor = 5 + Int(tailSize)
            let anchorWords = count - firstAnchor
            guard anchorWords >= 0, anchorWords.isMultiple(of: 2) else { return false }
            let entries = anchorWords / 2
            let victim = word(3)
            guard entries <= self.capacity, victim < UInt64(self.capacity),
                  entries == self.capacity || victim == 0 else { return false }
            let tail = (5..<firstAnchor).compactMap { UInt32(exactly: word($0)) }
            guard tail.count == Int(tailSize) else { return false }
            var anchors: [UInt64: UInt64] = [:]
            var order: [UInt64] = []
            anchors.reserveCapacity(entries)
            order.reserveCapacity(entries)
            for index in stride(from: firstAnchor, to: count, by: 2) {
                let key = word(index)
                let value = word(index + 1)
                guard value <= scopeCount, anchors.updateValue(value, forKey: key) == nil else { return false }
                order.append(key)
            }
            self.anchors = anchors
            self.insertionOrder = order
            self.nextVictim = Int(victim)
            self.lastScope = word(2)
            self.scopeCount = scopeCount
            self.tail = tail
            self.isDirty = false
            return true
        }
    }

    func removeAll() {
        self.anchors.removeAll()
        self.insertionOrder.removeAll()
        self.nextVictim = 0
        self.lastScope = 0
        self.scopeCount = 0
        self.tail = []
        self.isDirty = false
    }
}
