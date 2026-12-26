// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// How the helper's own process ended.
public enum HelperExit: Sendable, Equatable, CustomStringConvertible {
    /// It ended by itself, with this exit code: 0 to 255, as a shell shows it.
    case code(Int32)
    /// A signal ended it: a crash (SIGSEGV, SIGABRT), `terminate` (SIGTERM) or `kill` (SIGKILL).
    case signal(Int32)
    /// It has ended, but the system would not say how. Happens when the app itself collects its child processes.
    case unknown

    /// Exit code 0.
    public var isSuccess: Bool { self == .code(0) }

    public var description: String {
        switch self {
        case .code(let code): return "exit code \(code)"
        case .signal(let number): return "signal \(number) (\(String(cString: strsignal(number))))"
        case .unknown: return "unknown"
        }
    }
}

/// The whole result, once the helper has ended and everything it said has arrived.
public struct HelperEnd: Sendable, Equatable {
    public var exit: HelperExit
    /// False if any output may be missing from `lines`: a line was too long or half written, or the output had to be cut.
    public var outputIsComplete: Bool
    /// How many of the bytes given to `send` never went to the helper. More may have gone unread: only the helper can say.
    public var unsentByteCount: Int

    public init(exit: HelperExit, outputIsComplete: Bool, unsentByteCount: Int) {
        self.exit = exit
        self.outputIsComplete = outputIsComplete
        self.unsentByteCount = unsentByteCount
    }
}
