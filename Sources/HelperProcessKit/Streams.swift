// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

// What `Core` keeps about each of the helper's three streams. All of it is guarded by `Core`'s lock.

/// Standard output: the lines nobody has read yet, and how `lines` ends.
struct Output {
    /// Set until the loop has closed it.
    var fd: Int32?
    var cutter = LineCutter(cap: 0, cutsLongLines: false)
    private(set) var lines = Fifo<Data>()
    /// The bytes in `lines`, and something for each line's own upkeep so that a million tiny ones count too.
    private var held = 0
    var limit = 0
    /// Not read for now, so the helper has to wait. Goes on at half the limit, not after every line.
    private(set) var isPaused = false
    /// A line was dropped, so all that follow are too: there is an end that is missing, never a gap.
    private(set) var isDropping = false
    /// Nothing more will be read. A half line that is left waits in `cutter` until it is known how the helper ended.
    var isClosed = false
    var wasCut = false
    var isComplete = true
    var lastRead = DispatchTime.now()
    /// In bytes, from this helper and from whatever it left behind.
    var readSinceExit = 0
    /// How `lines` ends, once it does.
    var ending: Result<Void, HelperError>?
    /// Who is reading `lines` now.
    var readerID: UInt64?

    private static func cost(_ line: Data) -> Int { line.count + 64 }

    /// With `orDrop`, a line past the limit is dropped instead of making the helper wait.
    mutating func keep(_ line: Data, orDrop: Bool = false) {
        if isPaused && orDrop { isDropping = true }
        guard !isDropping else { isComplete = false; return }
        lines.append(line)
        held += Self.cost(line)
        if held > limit { isPaused = true }
    }

    /// The next line. `goesOn` says that the output is to be read again.
    mutating func take() -> (line: Data, goesOn: Bool)? {
        guard let line = lines.popFirst() else { return nil }
        held -= Self.cost(line)
        let goesOn = isPaused && (held <= limit / 2 || lines.isEmpty)
        if goesOn { isPaused = false }
        return (line, goesOn)
    }

    mutating func raiseLimit(by more: Int) {
        limit = min(limit, .max - more) + more
        if held <= limit { isPaused = false }
    }
}

/// Standard error: its tail, or its lines on their way to the app's handler.
struct ErrorText {
    var fd: Int32?
    var isClosed = true
    var lastRead = DispatchTime.now()
    var readSinceExit = 0
    private(set) var count = 0
    private var tail = Data()
    private var tailLimit = 0
    private var cutter = LineCutter(cap: 0, cutsLongLines: true)
    let handler: (@Sendable (String) -> Void)?
    /// The handler has lines and is not done with them. Nothing more is read until it is.
    var isHandling = false

    init() { handler = nil }

    init(_ choice: HelperSpec.StandardError, fd: Int32) {
        self.fd = fd
        isClosed = false
        switch choice {
        case .discard:
            handler = nil
        case .keepTail(let bytes):
            handler = nil
            tailLimit = max(0, bytes)
        case .lines(let maxLine, let handler):
            cutter = LineCutter(cap: maxLine, cutsLongLines: true)
            self.handler = handler
        }
    }

    /// Gives back what is for the handler.
    mutating func add(_ bytes: UnsafeRawBufferPointer) -> [String] {
        count += bytes.count
        guard handler == nil else {
            var arrived: [String] = []
            _ = cutter.add(bytes) { arrived.append(String(decoding: $0, as: UTF8.self)) }
            return arrived
        }
        tail.append(contentsOf: bytes.suffix(tailLimit))
        // A fresh copy: cutting the front off the old one would keep all its memory. Not on every chunk, as copies cost.
        if tail.count - tailLimit > max(tailLimit, 64 * 1024) { tail = Data(Array(tail.suffix(tailLimit))) }
        return []
    }

    /// A last line with no newline.
    mutating func rest() -> [String] { [cutter.rest().line].compactMap { $0.map { String(decoding: $0, as: UTF8.self) } } }

    var tailText: String { String(decoding: tail.suffix(tailLimit), as: UTF8.self) }
}

/// Standard input: the lines not written yet.
struct Input {
    struct Line {
        let id: UInt64
        let bytes: Data
        /// For a sender that waits. Called once, not under the lock.
        var done: ((Result<Void, any Error>) -> Void)?
    }

    var fd: Int32?
    var lines = Fifo<Line>()
    /// How much of the first line is written.
    var written = 0
    /// The loop is writing some of the first line right now.
    var isWriting = false
    var unsent = 0
    /// Close it once `lines` is empty.
    var isClosing = false
    var isClosed = false
}

/// First in, first out, without moving everything up each time.
struct Fifo<Element> {
    private var items: [Element?] = []
    private var head = 0

    var isEmpty: Bool { head == items.count }
    var count: Int { items.count - head }
    var first: Element? { isEmpty ? nil : items[head] }

    subscript(index: Int) -> Element {
        get { items[head + index]! }
        set { items[head + index] = newValue }
    }

    mutating func append(_ item: Element) { items.append(item) }

    mutating func popFirst() -> Element? {
        guard !isEmpty else { return nil }
        let item = items[head]
        items[head] = nil
        head += 1
        if head > 1024 && head * 2 > items.count { items.removeFirst(head); head = 0 }
        return item
    }

    mutating func remove(at index: Int) { items.remove(at: head + index) }

    func firstIndex(where matches: (Element) -> Bool) -> Int? {
        (0..<count).first { matches(self[$0]) }
    }
}
