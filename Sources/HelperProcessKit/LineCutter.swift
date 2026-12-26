// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Cuts a stream of bytes into lines. Holds at most the cap plus the chunk it was last given.
struct LineCutter {
    /// The longest line, without its newline or a carriage return before it.
    let cap: Int
    /// What to do with a longer one: cut it to `cap` and drop the rest of it, or refuse it.
    let cutsLongLines: Bool
    private var pending = Data()
    private var dropping = false

    init(cap: Int, cutsLongLines: Bool) {
        self.cap = max(0, cap)
        self.cutsLongLines = cutsLongLines
    }

    /// Nothing is waiting for its newline.
    var isEmpty: Bool { pending.isEmpty }

    /// Hands on every line that `chunk` completes, without its newline and without a carriage return before it.
    /// Empty lines are skipped. Returns false at a line that is refused; the cutter is not used after that.
    mutating func add(_ chunk: UnsafeRawBufferPointer, deliver: (Data) -> Void) -> Bool {
        guard let base = chunk.baseAddress else { return true }
        var start = 0
        while start < chunk.count {
            let left = chunk.count - start
            guard let newline = memchr(base + start, 0x0A, left) else {
                if !dropping { pending.append(contentsOf: UnsafeRawBufferPointer(start: base + start, count: left)) }
                // One byte over is allowed here, for a carriage return that may come before the newline.
                if pending.count - 1 > cap {
                    guard cutsLongLines else { return false }
                    emit(pending.prefix(cap), deliver)
                    pending = Data()
                    dropping = true
                }
                return true
            }
            let end = UnsafeRawPointer(newline) - base
            let part = UnsafeRawBufferPointer(start: base + start, count: end - start)
            start = end + 1
            if dropping { dropping = false; continue }
            pending.append(contentsOf: part)
            guard finishLine(deliver) else { return false }
        }
        return true
    }

    /// What came after the last newline, once there is no more to come. Nil if nothing did. False: it was refused.
    mutating func rest() -> (line: Data?, accepted: Bool) {
        guard !dropping, !pending.isEmpty else { return (nil, true) }
        var line: Data?
        let accepted = finishLine { line = $0 }
        return (line, accepted)
    }

    private mutating func finishLine(_ deliver: (Data) -> Void) -> Bool {
        if pending.last == 0x0D { pending.removeLast() }
        if pending.count > cap {
            guard cutsLongLines else { return false }
            emit(pending.prefix(cap), deliver)
        } else {
            emit(pending, deliver)
        }
        pending = Data()
        return true
    }

    private func emit(_ line: Data, _ deliver: (Data) -> Void) {
        if !line.isEmpty { deliver(Data(line)) }
    }
}
