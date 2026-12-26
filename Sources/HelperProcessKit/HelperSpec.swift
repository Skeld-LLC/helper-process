// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// What to run, and the rules for talking to it.
public struct HelperSpec: Sendable {
    /// The environment the helper gets. There is no default: the app decides what the helper may see.
    public enum Environment: Sendable, Equatable {
        /// Exactly these variables and nothing else. An empty dictionary is an empty environment, so no PATH and no HOME.
        case exactly([String: String])
        /// This app's environment, with these variables added or replaced.
        case inherited(adding: [String: String])

        func resolved() -> [String: String] {
            switch self {
            case .exactly(let values): return values
            case .inherited(let extra): return ProcessInfo.processInfo.environment.merging(extra) { _, new in new }
            }
        }
    }

    /// What happens to the helper's standard error. It is never part of the protocol.
    public enum StandardError: Sendable {
        /// Thrown away.
        case discard
        /// Keep the last `bytes` bytes for tests and debugging (`HelperProcess.standardErrorTail`). Never show them to a person:
        /// a helper or a library under it can print anything there.
        case keepTail(bytes: Int)
        /// Hand each line to `handler`, in order, on a background queue. A line over `maxLine` bytes is cut to `maxLine`.
        /// While `handler` runs, the helper's next error lines wait, and so does `waitForEnd`.
        case lines(maxLine: Int, handler: @Sendable (String) -> Void)
    }

    public var executable: URL
    public var arguments: [String]
    public var environment: Environment
    public var currentDirectory: URL?
    /// The longest line either side may send, in bytes, without its newline. A longer line from the helper ends
    /// `lines` with `HelperError.lineTooLong` and stops the helper; a longer line to it is refused by `send`.
    public var maxLineBytes: Int
    /// How much the helper may say before the app reads it. Past this the helper has to wait, as with any full pipe.
    /// One line is always let through, however long.
    public var maxUnreadBytes: Int
    /// How much `send` may keep waiting for a helper that does not read. Past this `send` throws `HelperError.tooMuchUnsent`.
    /// One line is always let through, however long.
    public var maxUnsentBytes: Int
    /// After the helper has ended, something it started can still hold its output open. Lines from it are delivered for
    /// as long as they keep coming; after this long with nothing new, `lines` ends with `HelperError.outputCut` and the
    /// output is closed. After `stop`, it is closed after this long in any case.
    public var outputWaitAfterExit: Duration
    public var standardError: StandardError

    public init(
        executable: URL,
        arguments: [String] = [],
        environment: Environment,
        currentDirectory: URL? = nil,
        maxLineBytes: Int = 1 << 20,
        maxUnreadBytes: Int = 8 << 20,
        maxUnsentBytes: Int = 16 << 20,
        outputWaitAfterExit: Duration = .seconds(1),
        standardError: StandardError = .keepTail(bytes: 16 * 1024)
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.currentDirectory = currentDirectory
        self.maxLineBytes = maxLineBytes
        self.maxUnreadBytes = maxUnreadBytes
        self.maxUnsentBytes = maxUnsentBytes
        self.outputWaitAfterExit = outputWaitAfterExit
        self.standardError = standardError
    }
}

/// The steps of `HelperProcess.stop`: close standard input and wait, then SIGTERM and wait, then SIGKILL and wait.
public struct StopSequence: Sendable, Equatable {
    public var afterClosingInput: Duration
    public var afterTerminate: Duration
    public var afterKill: Duration

    public init(afterClosingInput: Duration = .seconds(1), afterTerminate: Duration = .seconds(1), afterKill: Duration = .seconds(1)) {
        self.afterClosingInput = afterClosingInput
        self.afterTerminate = afterTerminate
        self.afterKill = afterKill
    }
}
