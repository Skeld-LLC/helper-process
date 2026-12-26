// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

// The system calls, each in one place. The method follows swift-subprocess (swiftlang, Apache 2.0): start with
// posix_spawn in a process group of its own, notice the exit without collecting it, signal, and only then collect.

/// Pipes that no other program the app starts can hold open, but for one it starts in the instant between the two calls
/// here. macOS has no single call for both.
struct ChildPipe {
    let readEnd: Int32
    let writeEnd: Int32

    init() throws {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw HelperError.startFailed(systemReason(errno)) }
        for i in 0..<2 {
            if ends[i] > 2 {
                _ = fcntl(ends[i], F_SETFD, FD_CLOEXEC)
                continue
            }
            // An app without its own standard streams can be handed 0, 1 or 2 here. Wiring up the helper would then
            // overwrite an end it still needs, so move it up.
            let moved = fcntl(ends[i], F_DUPFD_CLOEXEC, 3)
            let reason = errno
            close(ends[i])
            ends[i] = moved
            guard moved > 2 else {
                if ends[1 - i] >= 0 { close(ends[1 - i]) }
                throw HelperError.startFailed(systemReason(reason))
            }
        }
        (readEnd, writeEnd) = (ends[0], ends[1])
    }

    func closeBoth() {
        close(readEnd)
        close(writeEnd)
    }
}

func systemReason(_ number: Int32) -> String { String(cString: strerror(number)) }

/// Makes reads or writes on the app's own end return at once. The helper's end is not affected.
func setNonBlocking(_ fd: Int32) {
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
}

enum ChildProcess {
    /// Starts the program in a new process group whose id is the pid it returns. With no `standardError`, that goes to /dev/null.
    /// The helper gets those three streams and no other open file, and default signal handling whatever the app has set.
    static func start(_ spec: HelperSpec, standardInput: Int32, standardOutput: Int32, standardError: Int32?) throws -> pid_t {
        let words = [spec.executable.path] + spec.arguments
        let variables = spec.environment.resolved().map { "\($0.key)=\($0.value)" }
        guard !(words + variables).contains(where: { $0.utf8.contains(0) }) else {
            throw HelperError.startFailed(systemReason(EINVAL))
        }

        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        var flags = POSIX_SPAWN_CLOEXEC_DEFAULT
        #else
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        var flags: Int32 = 0
        #endif
        flags |= Int32(POSIX_SPAWN_SETPGROUP) | Int32(POSIX_SPAWN_SETSIGDEF) | Int32(POSIX_SPAWN_SETSIGMASK)

        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }

        posix_spawn_file_actions_adddup2(&actions, standardInput, 0)
        posix_spawn_file_actions_adddup2(&actions, standardOutput, 1)
        if let standardError {
            posix_spawn_file_actions_adddup2(&actions, standardError, 2)
        } else {
            posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        }
        #if !canImport(Darwin)
        posix_spawn_file_actions_addclosefrom_np(&actions, 3)
        #endif
        if let folder = spec.currentDirectory {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else {
                throw HelperError.startFailed("The folder it should run in isn't there")
            }
            posix_spawn_file_actions_addchdir_np(&actions, folder.path)
        }

        var everySignal = sigset_t()
        sigfillset(&everySignal)
        sigdelset(&everySignal, SIGKILL)
        sigdelset(&everySignal, SIGSTOP)
        var noSignal = sigset_t()
        sigemptyset(&noSignal)
        posix_spawnattr_setsigdefault(&attributes, &everySignal)
        posix_spawnattr_setsigmask(&attributes, &noSignal)
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(&attributes, Int16(truncatingIfNeeded: flags))

        var argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = variables.map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, words[0], &actions, &attributes, &argv, &envp)
        guard result == 0 else { throw HelperError.startFailed(systemReason(result)) }
        return pid
    }

    /// Blocks until the process has ended, and leaves it uncollected. Until `collect`, its number (and its group's) cannot
    /// be given to another process, so a signal sent to it can never reach a stranger.
    static func waitForExit(_ pid: pid_t) -> HelperExit {
        while true {
            var info = siginfo_t()
            guard waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == 0 else {
                if errno == EINTR { continue }
                return .unknown   // the app collected it, or has told the system to
            }
            #if canImport(Darwin)
            let status = info.si_status
            #else
            let status = info._sifields._sigchld.si_status
            #endif
            switch info.si_code {
            case Int32(CLD_EXITED): return .code(status & 0xFF)   // macOS gives the whole number here, unlike a shell or waitpid
            case Int32(CLD_KILLED), Int32(CLD_DUMPED): return .signal(status)
            default: usleep(50_000)   // only paused: macOS answers for that too, though it was not asked (golang/go#19314)
            }
        }
    }

    /// Lets the system forget a process that has ended. Never waits, in case the number is another child's by now.
    static func collect(_ pid: pid_t) {
        var status: Int32 = 0
        while waitpid(pid, &status, WNOHANG) < 0 && errno == EINTR {}
    }

    /// Whether something else in the app has collected the process, after which its number may be a stranger's.
    static func isCollected(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        return waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | WNOHANG) != 0 && errno == ECHILD
    }

    /// To the process and everything in its group. Does nothing once the process is collected.
    static func signalGroup(_ pid: pid_t, _ signal: Int32) {
        guard !isCollected(pid) else { return }
        _ = Glue.kill(-pid, signal)
    }

    /// Whether anything besides `pid`, which has ended, is left in its group. Nil if the system will not say.
    static func groupHasOthers(_ pid: pid_t) -> Bool? {
        #if canImport(Darwin)
        // Signal 0 only asks, and macOS counts nobody who has ended. `proc_listpids` would list them, but a sandboxed
        // app may not call it. What we may not signal does not count either: we could not end it.
        return Glue.kill(-pid, 0) == 0
        #else
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else { return nil }
        return names.lazy.compactMap { pid_t($0) }.contains { other in
            guard other != pid, getpgid(other) == pid else { return false }
            // One that has ended and waits to be collected does not count. Its state comes after its name.
            let stat = (try? String(contentsOfFile: "/proc/\(other)/stat", encoding: .utf8)) ?? ") Z "
            return !stat.contains(") Z ")
        }
        #endif
    }
}

/// Calls that differ between the two systems, or whose names are taken where they are needed.
enum Glue {
    static func kill(_ pid: pid_t, _ signal: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.kill(pid, signal)
        #else
        return Glibc.kill(pid, signal)
        #endif
    }

    /// `read`, with the error number.
    static func read(_ fd: Int32, _ buffer: UnsafeMutableRawBufferPointer) -> (count: Int, error: Int32) {
        #if canImport(Darwin)
        let count = Darwin.read(fd, buffer.baseAddress, buffer.count)
        #else
        let count = Glibc.read(fd, buffer.baseAddress, buffer.count)
        #endif
        return (count, count < 0 ? errno : 0)
    }

    /// Before the first `write` to a pipe whose reader may go away: that must be an error, not a signal that ends the app.
    static func prepareForWriting(_ fd: Int32) {
        #if canImport(Darwin)
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        #endif
        setNonBlocking(fd)
    }

    /// `write`, giving the error number instead of -1. The app's own SIGPIPE setting is left alone.
    static func write(_ fd: Int32, _ bytes: UnsafeRawBufferPointer) -> (count: Int, error: Int32) {
        #if canImport(Darwin)
        let count = Darwin.write(fd, bytes.baseAddress, bytes.count)
        return (count, count < 0 ? errno : 0)
        #else
        // No setting per file here. Hold the signal back on this thread, and take it away if this write raised it.
        var pipeSignal = sigset_t(), before = sigset_t(), waiting = sigset_t()
        sigemptyset(&pipeSignal)
        sigaddset(&pipeSignal, SIGPIPE)
        sigpending(&waiting)
        let wasWaiting = sigismember(&waiting, SIGPIPE) == 1
        pthread_sigmask(SIG_BLOCK, &pipeSignal, &before)
        let count = Glibc.write(fd, bytes.baseAddress, bytes.count)
        let error = count < 0 ? errno : 0
        if error == EPIPE && !wasWaiting {
            var noTime = timespec()
            _ = sigtimedwait(&pipeSignal, nil, &noTime)
        }
        pthread_sigmask(SIG_SETMASK, &before, nil)
        return (count, error)
        #endif
    }
}

extension Duration {
    /// For a Dispatch deadline: never negative, and at most ten years.
    var forDispatch: DispatchTimeInterval {
        let limit = Duration.seconds(10 * 366 * 86_400)
        let (seconds, attoseconds) = Swift.min(Swift.max(self, .zero), limit).components
        return .nanoseconds(Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))
    }
}
