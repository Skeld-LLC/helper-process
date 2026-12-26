// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// What can go wrong. Every case has a plain sentence in `errorDescription`, with no path and nothing the helper printed.
public enum HelperError: Error, Sendable, Equatable {
    /// The program is not there or cannot be run.
    case missing
    /// The system refused to start it. The text is the system's own reason.
    case startFailed(String)
    /// `start` was called while the helper runs or after it ran. One object runs one helper once.
    case alreadyStarted
    /// `start` was called after `stop`.
    case stoppedBeforeStart
    /// The helper has not been started.
    case notStarted
    /// `send` after standard input was closed, by the app or by the helper.
    case inputClosed
    /// A line over `maxLineBytes`. When the helper sent it, `lines` ends and the helper is stopped.
    case lineTooLong
    /// A line given to `send` that has a newline in it, which would split it in two.
    case containsNewline
    /// `send` would keep more than `maxUnsentBytes` waiting. The helper is not reading.
    case tooMuchUnsent
    /// The helper has ended, so it cannot be sent anything.
    case helperGone
    /// No first line within the time allowed. A line that comes later is still in `lines`.
    case timedOut
    /// The output ended before a first line.
    case endedEarly
    /// Something else is reading `lines`. Two readers would each get only some of them.
    case linesAlreadyBeingRead
    /// The helper crashed, was killed or gave an error code in the middle of a line. The half line is not delivered.
    case incompleteLine
    /// The helper has ended, but something it started kept its output open and silent. Later lines may be missing.
    case outputCut
}

extension HelperError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missing: return "The helper program is missing or can't be run."
        case .startFailed(let reason): return "The helper program couldn't be started. The system said: \(reason)."
        case .alreadyStarted: return "This helper was already started."
        case .stoppedBeforeStart: return "This helper was stopped before it started."
        case .notStarted: return "The helper hasn't been started."
        case .inputClosed: return "The helper isn't taking any more input."
        case .lineTooLong: return "A message to or from the helper was too long."
        case .containsNewline: return "A message to the helper had a line break in it."
        case .tooMuchUnsent: return "The helper isn't reading what it is sent."
        case .helperGone: return "The helper has stopped running."
        case .timedOut: return "The helper took too long to answer."
        case .endedEarly: return "The helper ended before it was ready."
        case .linesAlreadyBeingRead: return "Something else is already reading what the helper says."
        case .incompleteLine: return "The helper ended in the middle of a message."
        case .outputCut: return "The helper ended, and the last of what it said may be missing."
        }
    }
}
