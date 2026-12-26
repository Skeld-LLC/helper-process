// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// The helper's output, one line per element, without the newline and without a carriage return before it. Empty lines are skipped.
///
/// - One reader at a time. A second one gets `HelperError.linesAlreadyBeingRead`. Once the first has finished, broken off
///   or been cancelled, the next goes on where it stopped: no line is lost in between.
/// - It ends when the output ends. That says nothing about how the helper ended: ask `waitForEnd` for that.
/// - It throws what stopped it early: `lineTooLong`, `incompleteLine`, `outputCut`, or the error `start` threw. After
///   `stop` it just ends, and `HelperEnd.outputIsComplete` says whether anything is missing.
/// - Reading does not keep the helper going. Hold on to the `HelperProcess`: letting go of that ends the helper.
public struct HelperLines: AsyncSequence, Sendable {
    public typealias Element = Data
    let core: Core

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(reader: Reader(core)) }

    public struct AsyncIterator: AsyncIteratorProtocol, Sendable {
        let reader: Reader
        private var isDone = false

        init(reader: Reader) { self.reader = reader }

        public mutating func next() async throws -> Data? {
            guard !isDone else { return nil }
            do {
                if case .line(let line)? = try await reader.next(timeout: nil) { return line }
                isDone = true
                return nil
            } catch {
                isDone = true
                throw error
            }
        }
    }

    /// One reader's turn. It is over when the reader is done or gone.
    final class Reader: Sendable {
        private let core: Core
        private let id: UInt64

        init(_ core: Core) {
            self.core = core
            id = core.newReader()
        }

        deinit { core.readerIsDone(id) }

        func next(timeout: Duration?) async throws -> Core.Next? {
            do {
                let next = try await core.nextLine(for: id, timeout: timeout)
                if case .end? = next { core.readerIsDone(id) }
                return next
            } catch {
                core.readerIsDone(id)
                throw error
            }
        }
    }
}
