// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Runs a helper program as a child process and talks to it in lines over its standard input and output.
///
/// One object runs one helper once. The helper lives until it ends by itself, until `stop`, or until the app lets go of
/// this object, whichever comes first. Whatever the helper started itself ends with it, unless it made a process group of
/// its own. Every call can be made from any thread, and none of them blocks except `waitForExitBlocking`.
///
/// Nothing here restarts a helper, opens a port, or shows a person what the helper wrote.
public final class HelperProcess: Sendable {
    public let spec: HelperSpec
    /// What the helper says, line by line. See `HelperLines` for how it ends and who may read it.
    public let lines: HelperLines
    private let core: Core

    public init(spec: HelperSpec) {
        self.spec = spec
        core = Core(spec: spec)
        lines = HelperLines(core: core)
    }

    deinit { core.abandon() }

    // MARK: Starting

    /// Starts the helper. When it returns, the helper runs and has a `pid`.
    /// Throws `missing` or `startFailed`, after which it can be tried again, `alreadyStarted` or `stoppedBeforeStart`.
    public func start() throws { try core.start() }

    /// The helper's first line, for a startup handshake. Read the rest from `lines`.
    /// Throws `timedOut` if none comes in time (the helper runs on, and a line that comes later is still in `lines`),
    /// `endedEarly` if the output ends first, or what `lines` threw.
    public func firstLine(timeout: Duration) async throws -> Data {
        switch try await HelperLines.Reader(core).next(timeout: timeout) {
        case .line(let line)?: return line
        case .end?: throw HelperError.endedEarly
        case nil: throw HelperError.timedOut
        }
    }

    // MARK: Writing

    /// Queues one line for the helper and returns at once. Lines go in the order sent.
    /// Throws `notStarted`, `helperGone`, `inputClosed`, `lineTooLong`, `containsNewline`, or `tooMuchUnsent` when the
    /// helper does not read. A line that is queued can still be lost if the helper ends first: see `HelperEnd.unsentByteCount`.
    public func send(_ line: Data) throws { try core.send(line) }

    /// Queues one line like `send`, and returns once all of it has gone into the helper's input. The helper may not have read
    /// it yet. Throws `helperGone` or `inputClosed` if it could not be written. `maxUnsentBytes` does not apply, since the caller waits.
    /// Cancelling the task takes the line back if none of it has gone out yet.
    public func sendAndWait(_ line: Data) async throws { try await core.sendAndWait(line) }

    /// Closes the helper's standard input after every line already queued. A well-behaved helper ends when it sees this.
    /// Before `start`, the helper starts with its input closed.
    public func closeInput() { core.closeInput() }

    // MARK: Ending

    /// Ends the helper politely, then less so: close its input, then SIGTERM, then SIGKILL, waiting between steps.
    /// Then ends whatever it started, and waits for the last output. Cancelling the task does not break this off.
    /// Returns nil if the helper never started, or outlived even SIGKILL. A helper stopped before `start` can't be started.
    @discardableResult
    public func stop(_ steps: StopSequence = StopSequence()) async -> HelperEnd? { await core.stop(steps) }

    /// SIGTERM, to the helper and what it started. Lines not written yet are dropped. Does nothing if it is not running.
    public func terminate() { core.signal(SIGTERM) }
    /// SIGKILL, to the helper and what it started. Lines not written yet are dropped. Does nothing if it is not running.
    public func kill() { core.signal(SIGKILL) }

    /// Waits until the helper itself has ended. Its last lines and error text may still be on their way: see `waitForEnd`.
    /// Throws `notStarted`, or `CancellationError` as soon as the task is cancelled.
    public func waitForExit() async throws -> HelperExit {
        guard let exit = try await core.waitForExit(timeout: nil) else { throw CancellationError() }
        return exit
    }

    /// The same. Nil if the helper has not ended within `timeout`.
    public func waitForExit(timeout: Duration) async throws -> HelperExit? { try await core.waitForExit(timeout: timeout) }

    /// Waits until everything is over: the helper has ended, all its lines are ready to be read, all its error text is in,
    /// and nothing it started that this app may end is left in its group. Nobody has to be reading `lines` for this to come.
    /// Throws `notStarted`, or `CancellationError` as soon as the task is cancelled.
    public func waitForEnd() async throws -> HelperEnd {
        guard let end = try await core.waitForEnd(timeout: nil) else { throw CancellationError() }
        return end
    }

    /// The same. Nil if it is not over within `timeout`.
    public func waitForEnd(timeout: Duration) async throws -> HelperEnd? { try await core.waitForEnd(timeout: timeout) }

    /// Waits for the helper's exit and blocks the calling thread. For `applicationWillTerminate` and similar, where nothing
    /// async can run. Nil if it has not ended within `timeout`, or was never started. Call `kill` after it, whatever it
    /// gives back: that ends a helper that stayed, and what the helper started.
    public func waitForExitBlocking(timeout: Duration) -> HelperExit? { core.waitForExitBlocking(timeout: timeout) }

    // MARK: State

    /// The helper's process id, for logs. Kept after it has ended, when the number may already be another program's: use
    /// `terminate` and `kill` here, never this.
    public var pid: Int32? { core.pid }
    /// Started, and not ended yet.
    public var isRunning: Bool { core.isRunning }
    /// How the helper ended. Nil until it has.
    public var exit: HelperExit? { core.exit }

    /// How much the helper has written to standard error, in bytes. Always 0 with `.discard`.
    public var standardErrorByteCount: Int { core.errorByteCount }
    /// The kept tail of standard error, for tests and a developer's debugger. All of it is in once `waitForEnd` has returned.
    /// Never put it in the interface or an error message.
    public var standardErrorTail: String { core.errorTail }
}
