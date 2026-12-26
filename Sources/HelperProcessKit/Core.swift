// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// Everything `HelperProcess` knows and does, apart from being the object an app holds. It is separate so that work still
/// under way (a write that waits, a read, a timer) keeps this alive and not the app's object: letting go of that one is
/// what ends the helper.
///
/// All state is guarded by one lock. Whatever somebody may be waiting for is changed inside `update`, which then looks
/// whether they got it. Nothing waits while it holds the lock.
final class Core: @unchecked Sendable {
    /// Where the helper is in its life. It only moves down this list, except that a failed start can be tried again.
    enum Phase {
        case notStarted
        case stoppedBeforeStart
        case failedToStart(HelperError)
        case running(pid_t)
        /// It has ended but is not collected yet, so its number and its group's are still its own and can be signalled.
        case exited(pid_t, HelperExit)
        /// Everything it said is in, nothing of its group is left, and it is collected.
        case over(pid_t, HelperEnd)
    }

    let spec: HelperSpec
    private let lock = NSLock()
    private var phase = Phase.notStarted
    private var output = Output()
    private var errors = ErrorText()
    private var input = Input()
    private var cleanUp = CleanUp.notBegun
    private var waiters: [UInt64: Waiter] = [:]
    private var lastID: UInt64 = 0
    /// When the helper ended, and when the app asked for the end. For how long to go on waiting for output.
    private var exitedAt: DispatchTime?
    private var stoppedAt: DispatchTime?
    /// How long what the helper started gets between SIGTERM and SIGKILL, once the helper has ended.
    private var leftoverWait = StopSequence().afterTerminate
    /// Writing to this wakes the loop. Nil when there is no loop.
    private var alarm: Int32?
    private var isAlarmed = false
    /// For timers, and for looking after what the helper left behind.
    private let queue = DispatchQueue(label: "llc.skeld.helper-process.work")
    /// For the app's handler of error lines, which may take its time.
    private let handlerQueue = DispatchQueue(label: "llc.skeld.helper-process.errors")

    init(spec: HelperSpec) { self.spec = spec }

    // MARK: State and waiting

    private struct Waiter {
        /// Run under the lock. Gives back how to wake the waiter, once there is something to wake it with.
        let look: () -> (() -> Void)?
        let giveUp: (_ cancelled: Bool) -> Void
    }

    /// Changes something, and wakes whoever waited for it. `later` is for what must not happen under the lock.
    @discardableResult
    private func update<T>(_ change: (_ later: inout [() -> Void]) throws -> T) rethrows -> T {
        var later: [() -> Void] = []
        lock.lock()
        defer {
            for (id, waiter) in waiters {
                if let wake = waiter.look() { waiters[id] = nil; later.append(wake) }
            }
            lock.unlock()
            later.forEach { $0() }
        }
        return try change(&later)
    }

    private func peek<T>(_ value: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return value()
    }

    private func newID() -> UInt64 {
        lastID += 1
        return lastID
    }

    /// Waits until `ready`, which runs under the lock, gives a value or throws. Nil after `timeout`. Throws
    /// `CancellationError` as soon as the task is cancelled.
    private func wait<T: Sendable>(timeout: Duration?, _ ready: @escaping () throws -> T?) async throws -> T? {
        let id = peek { newID() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (caller: CheckedContinuation<T?, any Error>) in
                update { later in
                    // The flag is up before the handler below runs. So either this sees it, or the handler finds the waiter.
                    if Task.isCancelled { later.append { caller.resume(throwing: CancellationError()) }; return }
                    waiters[id] = Waiter(
                        look: {
                            do {
                                guard let value = try ready() else { return nil }
                                return { caller.resume(returning: value) }
                            } catch {
                                return { caller.resume(throwing: error) }
                            }
                        },
                        giveUp: { cancelled in
                            if cancelled { caller.resume(throwing: CancellationError()) } else { caller.resume(returning: nil) }
                        })
                }
                if let timeout {
                    queue.asyncAfter(deadline: .now() + timeout.forDispatch) { [weak self] in self?.giveUp(id, cancelled: false) }
                }
            }
        } onCancel: {
            giveUp(id, cancelled: true)
        }
    }

    private func giveUp(_ id: UInt64, cancelled: Bool) {
        peek { waiters.removeValue(forKey: id) }?.giveUp(cancelled)
    }

    // MARK: Starting

    func start() throws {
        try update { _ in
            switch phase {
            case .notStarted, .failedToStart: break
            case .stoppedBeforeStart: throw HelperError.stoppedBeforeStart
            case .running, .exited, .over: throw HelperError.alreadyStarted
            }
            do {
                try launch()
            } catch {
                // Whoever already waits for a line is told too.
                phase = .failedToStart(error as? HelperError ?? .startFailed("unknown"))
                throw error
            }
        }
    }

    /// Under the lock, so nobody ever sees a helper that has half started.
    private func launch() throws {
        var isFolder: ObjCBool = false
        let path = spec.executable.path
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), !isFolder.boolValue,
              FileManager.default.isExecutableFile(atPath: path) else { throw HelperError.missing }

        var opened: [ChildPipe] = []
        let pid: pid_t
        let hasErrors: Bool
        if case .discard = spec.standardError { hasErrors = false } else { hasErrors = true }
        do {
            for _ in 0..<(hasErrors ? 4 : 3) { opened.append(try ChildPipe()) }
            pid = try ChildProcess.start(spec, standardInput: opened[0].readEnd, standardOutput: opened[1].writeEnd,
                                         standardError: hasErrors ? opened[3].writeEnd : nil)
        } catch {
            opened.forEach { $0.closeBoth() }
            throw error
        }
        phase = .running(pid)
        // The helper has its ends now.
        close(opened[0].readEnd)
        close(opened[1].writeEnd)

        Glue.prepareForWriting(opened[0].writeEnd)
        input.fd = opened[0].writeEnd
        setNonBlocking(opened[1].readEnd)
        output.fd = opened[1].readEnd
        output.cutter = LineCutter(cap: spec.maxLineBytes, cutsLongLines: false)
        output.limit = spec.maxUnreadBytes
        if hasErrors {
            close(opened[3].writeEnd)
            setNonBlocking(opened[3].readEnd)
            errors = ErrorText(spec.standardError, fd: opened[3].readEnd)
        }
        let bell = opened[2].readEnd
        setNonBlocking(bell)
        Glue.prepareForWriting(opened[2].writeEnd)
        alarm = opened[2].writeEnd

        startThread("helper-pipes") { self.serveStreams(bell: bell) }
        // Waiting for an exit without collecting it has no form that works everywhere but this one, which blocks.
        startThread("helper-exit") { self.exited(ChildProcess.waitForExit(pid)) }
    }

    private func startThread(_ name: String, _ body: @escaping @Sendable () -> Void) {
        let thread = Thread(block: body)
        thread.name = name
        thread.stackSize = 512 * 1024
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    // MARK: The loop

    /// Does all reading, writing and closing of the helper's streams, on one thread that sleeps until something can be done.
    ///
    /// Plain `poll`, not Dispatch sources: on Linux those drop a pipe when its other end closes, without a word, and can
    /// crash the app over it (swift-corelibs-libdispatch 6.2.4, `_dispatch_event_merge_hangup`). One way for both systems
    /// also means that what is tested on one holds for the other.
    private func serveStreams(bell: Int32) {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 16)
        defer { buffer.deallocate() }
        while let round = nextRound() {
            // `poll` passes over a negative number, so every stream keeps its place.
            var watched = [
                pollfd(fd: bell, events: Int16(POLLIN), revents: 0),
                pollfd(fd: round.output ?? -1, events: Int16(POLLIN), revents: 0),
                pollfd(fd: round.errors ?? -1, events: Int16(POLLIN), revents: 0),
                pollfd(fd: round.input ?? -1, events: Int16(POLLOUT), revents: 0),
            ]
            _ = poll(&watched, nfds_t(watched.count), round.milliseconds)
            if watched[0].revents != 0 {
                // In this order. The other way round, an alarm in between would be read away and still count as given.
                _ = Glue.read(bell, buffer)
                update { _ in isAlarmed = false }
            }
            if watched[1].revents != 0 {
                readSome(watched[1].fd, buffer, received: receivedOutput) { outputEnded(wasCut: false) }
            }
            if watched[2].revents != 0 {
                readSome(watched[2].fd, buffer, received: receivedErrors, ended: errorsEnded)
            }
            if watched[3].revents != 0 { writeSome(watched[3].fd) }
        }
        close(bell)
    }

    private func readSome(_ fd: Int32, _ buffer: UnsafeMutableRawBufferPointer, received: (UnsafeRawBufferPointer) -> Void, ended: () -> Void) {
        let (count, error) = Glue.read(fd, buffer)
        if count > 0 {
            received(UnsafeRawBufferPointer(rebasing: buffer[0..<count]))
        } else if count == 0 || (error != EAGAIN && error != EINTR) {
            ended()
        }
    }

    private struct Round {
        var output, errors, input: Int32?
        /// How long to sleep at most. -1 is for ever.
        var milliseconds: Int32
    }

    /// Closes what is done with, cuts what has been quiet for too long, and says what to wait for. Nil once all is closed.
    private func nextRound() -> Round? {
        let now = DispatchTime.now()
        let (outputLimit, errorLimit) = peek {
            (output.isClosed ? nil : cutTime(since: output.lastRead), errors.isClosed || errors.isHandling ? nil : cutTime(since: errors.lastRead))
        }
        // It was not quiet if something has arrived and this thread is only late to read it, as in an app that was held up.
        let (unreadOutput, unreadErrors) = peek {
            (readsOutput && mayBeLate(output.readSinceExit) ? output.fd : nil, mayBeLate(errors.readSinceExit) ? errors.fd : nil)
        }
        if let outputLimit, now >= outputLimit, !isWaiting(unreadOutput) { outputEnded(wasCut: true) }
        if let errorLimit, now >= errorLimit, !isWaiting(unreadErrors) { errorsEnded() }
        return update { _ in
            if output.isClosed, let fd = output.fd { close(fd); output.fd = nil }
            if errors.isClosed, let fd = errors.fd { close(fd); errors.fd = nil }
            if input.isClosing, input.lines.isEmpty, let fd = input.fd { close(fd); input.fd = nil; input.isClosed = true }
            if output.fd == nil, errors.fd == nil, input.fd == nil {
                if let alarm { close(alarm) }
                alarm = nil
                return nil
            }
            var round = Round(milliseconds: -1)
            if readsOutput { round.output = output.fd }
            if !errors.isHandling { round.errors = errors.fd }
            if !input.lines.isEmpty { round.input = input.fd }
            if let limit = [outputLimit, errorLimit].compactMap({ $0 }).filter({ $0 > now }).min() {
                round.milliseconds = Int32(clamping: (limit.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1)
            }
            return round
        }
    }

    private var readsOutput: Bool { !output.isPaused || output.isDropping || dropsUnread }

    /// After `stop`, a program that never stops printing must not hold up the end. What the helper itself said is in once as
    /// much has been read since its exit as a pipe can hold.
    private func mayBeLate(_ readSinceExit: Int) -> Bool { stoppedAt == nil || readSinceExit < 1 << 20 }

    /// Whether a stream has something to read, or has ended.
    private func isWaiting(_ fd: Int32?) -> Bool {
        var watched = pollfd(fd: fd ?? -1, events: Int16(POLLIN), revents: 0)
        return poll(&watched, 1, 0) > 0
    }

    /// When to stop reading a stream that the helper left open. Nil while the helper runs. After `stop` it does not help to
    /// go on printing.
    private func cutTime(since lastRead: DispatchTime) -> DispatchTime? {
        guard let exitedAt else { return nil }
        return max(exitedAt, stoppedAt ?? lastRead) + spec.outputWaitAfterExit.forDispatch
    }

    /// Has the loop look at everything again.
    private func wakeLoop() {
        guard let alarm, !isAlarmed else { return }
        isAlarmed = true
        withUnsafeBytes(of: UInt8(0)) { _ = Glue.write(alarm, $0) }
    }

    // MARK: Output

    private func receivedOutput(_ bytes: UnsafeRawBufferPointer) {
        update { later in
            output.lastRead = .now()
            if exitedAt != nil { output.readSinceExit += bytes.count }
            guard !output.isClosed else { return }
            var arrived: [Data] = []
            let accepted = output.cutter.add(bytes) { arrived.append($0) }
            for line in arrived { output.keep(line, orDrop: dropsUnread) }
            if !accepted { refuseLongLine(&later) }
        }
    }

    /// After `stop`, when nobody reads: a helper that is stuck on writing would never see its input close.
    private var dropsUnread: Bool { stoppedAt != nil && output.readerID == nil }

    private func refuseLongLine(_ later: inout [() -> Void]) {
        output.isComplete = false
        output.isClosed = true
        output.ending = .failure(.lineTooLong)
        later += discardInput()
        signalGroup(SIGTERM)
        queue.asyncAfter(deadline: .now() + StopSequence().afterTerminate.forDispatch) { [weak self] in self?.signal(SIGKILL) }
        finishIfOver()
    }

    private func outputEnded(wasCut: Bool) {
        update { _ in
            guard !output.isClosed else { return }
            output.isClosed = true
            output.wasCut = wasCut
            settleOutput()
            finishIfOver()
        }
    }

    /// Decides how `lines` ends, as soon as that can be known.
    private func settleOutput() {
        guard output.isClosed, output.ending == nil else { return }
        let broken: HelperError?
        if output.cutter.isEmpty {
            broken = output.wasCut ? .outputCut : nil
        } else {
            // A last line with no newline is a whole line from a helper that ended well, and half of one from a helper
            // that did not. So wait and see.
            guard let exit = exitNow else { return }
            if exit.isSuccess && !output.wasCut {
                let (line, accepted) = output.cutter.rest()
                if let line { output.keep(line) }
                broken = accepted ? nil : .lineTooLong
            } else {
                broken = output.wasCut ? .outputCut : .incompleteLine
            }
        }
        if broken != nil { output.isComplete = false }
        if let broken, stoppedAt == nil { output.ending = .failure(broken) } else { output.ending = .success(()) }
    }

    enum Next: Sendable {
        case line(Data)
        case end
    }

    /// The next line for this reader. Nil after `timeout`: the line is still there for whoever asks next.
    func nextLine(for readerID: UInt64, timeout: Duration?) async throws -> Next? {
        try await wait(timeout: timeout) { [self] in
            guard output.readerID == nil || output.readerID == readerID else { throw HelperError.linesAlreadyBeingRead }
            output.readerID = readerID
            if let (line, goesOn) = output.take() {
                if goesOn { wakeLoop() }
                return .line(line)
            }
            if let ending = output.ending {
                try ending.get()
                return .end
            }
            switch phase {
            case .failedToStart(let error): throw error
            case .stoppedBeforeStart: return .end
            default: return nil
            }
        }
    }

    func newReader() -> UInt64 { peek { newID() } }

    func readerIsDone(_ id: UInt64) {
        update { _ in
            guard output.readerID == id else { return }
            output.readerID = nil
            if stoppedAt != nil { wakeLoop() }
        }
    }

    // MARK: Standard error

    private func receivedErrors(_ bytes: UnsafeRawBufferPointer) {
        handOn(update { _ in
            errors.lastRead = .now()
            if exitedAt != nil { errors.readSinceExit += bytes.count }
            return errors.add(bytes)
        }) {}
    }

    private func errorsEnded() {
        // The handler first: once the helper is over, no more error lines come.
        handOn(update { _ in errors.rest() }) {
            self.update { _ in
                self.errors.isClosed = true
                self.finishIfOver()
            }
        }
    }

    /// Not on the loop's thread: a slow handler holds up the helper's error text, but never its answers.
    private func handOn(_ lines: [String], then: @escaping @Sendable () -> Void) {
        guard let handler = peek({ errors.handler }), !lines.isEmpty else { return then() }
        update { _ in errors.isHandling = true }
        handlerQueue.async {
            lines.forEach(handler)
            then()
            self.update { _ in
                self.errors.isHandling = false
                self.errors.lastRead = .now()
                self.wakeLoop()
            }
        }
    }

    var errorByteCount: Int { peek { errors.count } }
    var errorTail: String { peek { errors.tailText } }

    // MARK: Input

    /// Checks one line and puts it in the queue. `done` is for a sender that waits, which the limit does not apply to.
    private func enqueue(_ line: Data, done: ((Result<Void, any Error>) -> Void)?) throws -> UInt64 {
        guard line.count <= max(0, spec.maxLineBytes) else { throw HelperError.lineTooLong }
        guard !line.contains(0x0A) else { throw HelperError.containsNewline }
        var bytes = Data(capacity: line.count + 1)
        bytes.append(line)
        bytes.append(0x0A)
        return try update { _ in
            switch phase {
            case .notStarted, .stoppedBeforeStart, .failedToStart: throw HelperError.notStarted
            case .exited, .over: throw HelperError.helperGone
            case .running: break
            }
            guard !input.isClosing, !input.isClosed else { throw HelperError.inputClosed }
            guard done == nil || !Task.isCancelled else { throw CancellationError() }
            guard done != nil || input.lines.isEmpty || input.unsent + bytes.count <= spec.maxUnsentBytes else {
                throw HelperError.tooMuchUnsent
            }
            let id = newID()
            input.lines.append(Input.Line(id: id, bytes: bytes, done: done))
            input.unsent += bytes.count
            wakeLoop()
            return id
        }
    }

    func send(_ line: Data) throws { _ = try enqueue(line, done: nil) }

    func sendAndWait(_ line: Data) async throws {
        let sending = Sending()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (caller: CheckedContinuation<Void, any Error>) in
                do {
                    let id = try enqueue(line) { caller.resume(with: $0) }
                    // Cancelled in between, when the handler below had no id yet.
                    if sending.wasCancelled(before: id) { cancelSend(id) }
                } catch {
                    caller.resume(throwing: error)
                }
            }
        } onCancel: {
            if let id = sending.cancel() { cancelSend(id) }
        }
    }

    /// Lets the sender go at once. A line that is partly written still goes out whole, or the next one would be joined to it.
    private func cancelSend(_ id: UInt64) {
        update { later in
            guard let index = input.lines.firstIndex(where: { $0.id == id }), let done = input.lines[index].done else { return }
            if index == 0 && (input.written > 0 || input.isWriting) {
                input.lines[index].done = nil
            } else {
                input.unsent -= input.lines[index].bytes.count
                input.lines.remove(at: index)
                wakeLoop()   // it may have been the last one before closing
            }
            later.append { done(.failure(CancellationError())) }
        }
    }

    /// What is queued and not written yet.
    var unsentByteCount: Int { peek { input.unsent } }

    func closeInput() {
        update { _ in
            input.isClosing = true
            wakeLoop()
        }
    }

    private func writeSome(_ fd: Int32) {
        let next: (bytes: Data, from: Int)? = update { _ in
            guard let line = input.lines.first else { return nil }
            input.isWriting = true
            return (line.bytes, input.written)
        }
        guard let next else { return }
        let (count, error) = next.bytes.withUnsafeBytes { Glue.write(fd, UnsafeRawBufferPointer(rebasing: $0[next.from...])) }
        update { later in
            input.isWriting = false
            guard !input.isClosed else { return }   // stopped meanwhile
            if count > 0 {
                input.written += count
                input.unsent -= count
                if input.written == next.bytes.count, let line = input.lines.popFirst() {
                    input.written = 0
                    if let done = line.done { later.append { done(.success(())) } }
                }
            } else if error != EAGAIN && error != EINTR {
                // The helper closed its input or is gone. What it said before that still arrives.
                later += discardInput()
            }
        }
    }

    /// Drops what is not written yet and closes the pipe. Gives back what to tell the senders that wait.
    private func discardInput() -> [() -> Void] {
        guard !input.isClosed else { return [] }
        input.isClosing = true
        input.isClosed = true
        let error: HelperError = exitNow == nil ? .inputClosed : .helperGone
        var tell: [() -> Void] = []
        while let line = input.lines.popFirst() {
            if let done = line.done { tell.append { done(.failure(error)) } }
        }
        wakeLoop()
        return tell
    }

    // MARK: Ending

    /// Looking for programs the helper started and left behind, once it has ended itself.
    private enum CleanUp {
        case notBegun
        case underWay
        case done
    }

    private var exitNow: HelperExit? {
        switch phase {
        case .exited(_, let exit): return exit
        case .over(_, let end): return end.exit
        default: return nil
        }
    }

    private func exited(_ exit: HelperExit) {
        update { later in
            guard case .running(let pid) = phase else { return }
            phase = .exited(pid, exit)
            exitedAt = .now()
            later += discardInput()
            // Make room for whatever a pipe can still hold, so that the end never waits for somebody to read `lines`. That is
            // 64 KB, and as much may have been read past the limit already. In lines of one letter they count as 4.1 MB.
            output.raiseLimit(by: 5 << 20)
            wakeLoop()
            settleOutput()
            finishIfOver()
        }
    }

    private func finishIfOver() {
        guard case .exited(let pid, let exit) = phase else { return }
        let allIn = output.isClosed && errors.isClosed
        if exit == .unknown { cleanUp = .done }   // somebody else collected it, so its number may already be a stranger's
        if case .notBegun = cleanUp, allIn || stoppedAt != nil { beginCleanUp(pid) }
        guard case .done = cleanUp, allIn else { return }
        // Last, because only now is nothing left to signal.
        if exit != .unknown { ChildProcess.collect(pid) }
        phase = .over(pid, HelperEnd(exit: exit, outputIsComplete: output.isComplete, unsentByteCount: input.unsent))
    }

    /// What the helper started ends with it: asked first, then made to.
    private func beginCleanUp(_ pid: pid_t) {
        let killAt = DispatchTime.now() + leftoverWait.forDispatch
        cleanUp = .underWay
        queue.async {
            if ChildProcess.isCollected(pid) || ChildProcess.groupHasOthers(pid) == false { return self.cleanedUp() }
            ChildProcess.signalGroup(pid, SIGTERM)
            self.lookAgain(pid, killAt: killAt)
        }
    }

    /// Without the lock, which this does not need: we do not collect the helper before `cleanedUp`, so its number stays its own.
    private func lookAgain(_ pid: pid_t, killAt: DispatchTime) {
        queue.asyncAfter(deadline: .now() + 0.01) {
            if ChildProcess.isCollected(pid) { return self.cleanedUp() }   // something else in the app did
            let late = DispatchTime.now() >= killAt
            if late { ChildProcess.signalGroup(pid, SIGKILL) }
            switch ChildProcess.groupHasOthers(pid) {
            case false?: self.cleanedUp()
            case nil where late: self.cleanedUp()
            case true? where DispatchTime.now() >= killAt + 1: self.cleanedUp()   // not even SIGKILL ends it
            default: self.lookAgain(pid, killAt: killAt)
            }
        }
    }

    private func cleanedUp() {
        update { _ in
            cleanUp = .done
            finishIfOver()
        }
    }

    /// To the helper and everything it started that is still in its group.
    private func signalGroup(_ signal: Int32) {
        switch phase {
        case .running(let pid): ChildProcess.signalGroup(pid, signal)
        case .exited(let pid, let exit) where exit != .unknown: ChildProcess.signalGroup(pid, signal)
        default: break
        }
    }

    func signal(_ signal: Int32) {
        update { later in
            switch phase {
            case .running, .exited: break
            default: return
            }
            later += discardInput()
            signalGroup(signal)
        }
    }

    /// Begins to end the helper. False if there is none.
    private func beginStopping(_ steps: StopSequence) -> Bool {
        update { _ in
            switch phase {
            case .notStarted: phase = .stoppedBeforeStart; return false
            case .stoppedBeforeStart, .failedToStart: return false
            case .over: return true
            case .running, .exited: break
            }
            if stoppedAt == nil { stoppedAt = .now() }
            leftoverWait = steps.afterTerminate
            input.isClosing = true
            wakeLoop()
            let terminateAt = DispatchTime.now() + steps.afterClosingInput.forDispatch
            queue.asyncAfter(deadline: terminateAt) { [weak self] in self?.signal(SIGTERM) }
            queue.asyncAfter(deadline: terminateAt + steps.afterTerminate.forDispatch) { [weak self] in self?.signal(SIGKILL) }
            finishIfOver()
            return true
        }
    }

    func stop(_ steps: StopSequence) async -> HelperEnd? {
        guard beginStopping(steps) else { return nil }
        // In a task of its own, so that it is seen through even if the caller's is cancelled.
        return await Task.detached { [self] in
            let limit = steps.afterClosingInput + steps.afterTerminate + steps.afterKill
            guard (try? await waitForExit(timeout: limit)) != nil else { return nil }
            return try? await waitForEnd(timeout: nil)
        }.value
    }

    /// The app has let go of its object.
    func abandon() {
        update { later in
            if stoppedAt == nil { stoppedAt = .now() }
            if case .notStarted = phase { phase = .stoppedBeforeStart }
            wakeLoop()
            later += discardInput()
            signalGroup(SIGKILL)
            finishIfOver()
        }
    }

    private func exitOrThrow() throws -> HelperExit? {
        switch phase {
        case .notStarted, .stoppedBeforeStart, .failedToStart: throw HelperError.notStarted
        default: return exitNow
        }
    }

    func waitForExit(timeout: Duration?) async throws -> HelperExit? {
        try await wait(timeout: timeout) { [self] in try exitOrThrow() }
    }

    func waitForEnd(timeout: Duration?) async throws -> HelperEnd? {
        try await wait(timeout: timeout) { [self] in
            if case .over(_, let end) = phase { return end }
            _ = try exitOrThrow()
            return nil
        }
    }

    func waitForExitBlocking(timeout: Duration) -> HelperExit? {
        let wake = DispatchSemaphore(value: 0)
        let id = update { _ in
            let id = newID()
            waiters[id] = Waiter(look: { [self] in
                if case .running = phase { return nil }
                return { wake.signal() }
            }, giveUp: { _ in })
            return id
        }
        _ = wake.wait(timeout: .now() + timeout.forDispatch)
        return peek {
            waiters[id] = nil
            return exitNow
        }
    }

    var pid: pid_t? {
        peek {
            switch phase {
            case .running(let pid), .exited(let pid, _), .over(let pid, _): return pid
            default: return nil
            }
        }
    }

    var isRunning: Bool { peek { if case .running = phase { return true } else { return false } } }
    var exit: HelperExit? { peek { exitNow } }
}

/// Brings a waiting sender's cancellation and its line's id together, whichever comes first.
private final class Sending: @unchecked Sendable {
    private let lock = NSLock()
    private var id: UInt64?
    private var isCancelled = false

    func wasCancelled(before id: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        self.id = id
        return isCancelled
    }

    func cancel() -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        isCancelled = true
        return id
    }
}
