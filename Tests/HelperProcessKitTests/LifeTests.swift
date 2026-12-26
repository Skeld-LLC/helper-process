// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Testing
@testable import HelperProcessKit

/// Starting, ending, and what is left afterwards.
@Suite(.timeLimit(.minutes(1))) struct LifeTests {
    // MARK: Starting

    @Test func environmentIsExactlyWhatWasGiven() async throws {
        let h = try started(HelperProcess(spec: HelperSpec(executable: URL(fileURLWithPath: "/usr/bin/env"), environment: .exactly(["ONLY": "this"]))))
        #expect(await collect(h.lines).lines == ["ONLY=this"])
        let none = try started(HelperProcess(spec: HelperSpec(executable: URL(fileURLWithPath: "/usr/bin/env"), environment: .exactly([:]))))
        #expect(await collect(none.lines).lines == [])
    }

    @Test func inheritedEnvironmentAddsToTheApps() async throws {
        let h = try started(shell(#"echo "$EXTRA"; test -n "$PATH" && echo path"#, environment: .inherited(adding: ["EXTRA": "x"])))
        #expect(await collect(h.lines).lines == ["x", "path"])
    }

    @Test func theFolderItRunsIn() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("a folder \(UUID().uuidString)")
        #expect(throws: HelperError.startFailed("The folder it should run in isn't there")) { try shell("pwd", folder: folder).start() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let h = try started(shell("pwd", folder: folder))
        #expect(await collect(h.lines).lines.first?.hasSuffix(folder.lastPathComponent) == true)
    }

    @Test func aMissingProgramIsAnErrorForEveryoneAndCanBeTriedAgain() async throws {
        let program = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: program) }
        let h = HelperProcess(spec: HelperSpec(executable: program, environment: .exactly([:])))
        let reader = Task { await collect(h.lines) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(throws: HelperError.missing) { try h.start() }
        #expect(throws: HelperError.missing) { try h.start() }
        #expect(await reader.value.error == .missing)
        #expect(h.pid == nil && !h.isRunning)
        try await writeProgram(["#!/bin/sh", "echo here"], to: program)
        #expect(throws: HelperError.missing) { try h.start() }   // there, but not allowed to run
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        try h.start()
        #expect(await collect(h.lines).lines == ["here"])
    }

    /// Has another program write it. Linux refuses to run a file that is open for writing, and whatever another test starts
    /// while we had it open could keep a copy of our open file.
    private func writeProgram(_ lines: [String], to file: URL) async throws {
        let writer = try started(shell("cat > '\(file.path)'"))
        for line in lines { try writer.send(Data(line.utf8)) }
        writer.closeInput()
        #expect(try await writer.waitForEnd().exit.isSuccess)
    }

    @Test func whatTheSystemRefusesIsAStartError() async throws {
        let program = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: program) }
        try await writeProgram(["#!/nonexistent/interpreter"], to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let refused = HelperProcess(spec: HelperSpec(executable: program, environment: .exactly([:])))
        #expect(throws: HelperError.startFailed("No such file or directory")) { try refused.start() }
        #expect(throws: HelperError.missing) { try HelperProcess(spec: HelperSpec(executable: URL(fileURLWithPath: "/tmp"), environment: .exactly([:]))).start() }
        #expect(throws: HelperError.startFailed("Invalid argument")) {
            try HelperProcess(spec: HelperSpec(executable: cat, arguments: ["a\0b"], environment: .exactly([:]))).start()
        }
    }

    @Test func manyStartsAtOnceMakeOneHelper() async throws {
        for _ in 0..<20 {
            let h = shell("echo one; read wait")
            let worked = Box<Bool>()
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                do { try h.start(); worked.add(true) } catch { worked.add(error as? HelperError != .alreadyStarted) }
            }
            #expect(worked.all.filter { $0 }.count == 1)
            h.closeInput()
            #expect(await collect(h.lines).lines == ["one"])
        }
    }

    /// An app may start helpers from ordinary calls that async code makes, so a start must not need a free thread of Swift's
    /// own. An ordinary call that waited for swift-subprocess's async `run` hung here: see docs/DESIGN.md.
    @Test func moreStartsAtOnceThanThereAreProcessors() async throws {
        let count = ProcessInfo.processInfo.activeProcessorCount * 8
        let pids = try await withThrowingTaskGroup(of: (HelperProcess, Int32?).self) { group in
            for _ in 0..<count { group.addTask { let h = try started(shell("read wait")); return (h, h.pid) } }
            return try await group.reduce(into: [(HelperProcess, Int32?)]()) { $0.append($1) }
        }
        #expect(Set(pids.compactMap(\.1)).count == count)
        for (h, _) in pids { #expect(await h.stop(patient)?.exit != nil) }
    }

    @Test func callsBeforeStartDoNotCrash() async throws {
        let ended = shell("cat; echo over")
        ended.closeInput()
        ended.terminate()
        ended.kill()
        try ended.start()
        #expect(await collect(ended.lines).lines == ["over"])   // it started with its input closed, and was not killed

        let stopped = shell("echo no")
        let reader = Task { await collect(stopped.lines) }
        #expect(await stopped.stop() == nil)
        #expect(throws: HelperError.stoppedBeforeStart) { try stopped.start() }
        let got = await reader.value
        #expect(got.lines.isEmpty && got.error == nil)
    }

    @Test func theHelperGetsNoneOfTheAppsFilesOrSignalSettings() async throws {
        let extra = open("/dev/null", O_RDONLY)   // not marked close-on-exec, as many libraries forget to
        defer { close(extra) }
        let before = signal(SIGUSR1, SIG_IGN)
        defer { signal(SIGUSR1, before) }
        let h = try started(shell("for f in 3 4 5 6 7 8 9 \(extra); do [ -e /dev/fd/$f ] && echo open $f; done; kill -USR1 $$; echo survived"))
        #expect(await collect(h.lines).lines == [])
        #expect(try await h.waitForExit() == .signal(SIGUSR1))
    }

    @Test func helpersSideBySideDoNotHoldEachOther() async throws {
        let one = try started(shell("exec cat")), two = try started(shell("exec cat"))
        #expect(await one.stop(StopSequence(afterClosingInput: .seconds(20)))?.exit == .code(0))
        #expect(two.isRunning)
        try two.send(Data("still here".utf8))
        #expect(text(try await two.firstLine(timeout: .seconds(20))) == "still here")
        await two.stop()
    }

    /// Programs that the app starts in other ways get a copy of every open file that is not marked close-on-exec. One with a
    /// copy of this helper's input would keep it open, and the helper would never see it close.
    @Test func otherProgramsTheAppStartsDoNotHoldTheHelpersInput() async throws {
        let h = try started(shell("exec cat"))
        let other = try #require(cPopen("exec cat >/dev/null", "w"))
        #expect(await h.stop(StopSequence(afterClosingInput: .seconds(20)))?.exit == .code(0))
        // Now, because it can hold what another test was just opening. See "What it does not do" in the README.
        #expect(cPclose(other) == 0)
    }

    // MARK: Ending

    @Test func aPoliteHelperStopsWhenItsInputCloses() async throws {
        let h = try started(HelperProcess(spec: HelperSpec(executable: cat, environment: .exactly([:]))))
        let took = await ContinuousClock().measure { #expect(await h.stop(StopSequence(afterClosingInput: .seconds(40)))?.exit == .code(0)) }
        #expect(took < .seconds(20))
        #expect(await h.stop()?.exit == .code(0))   // again is fine
    }

    /// 40 lines of 250 KB, of which the limit lets through four or five. Then it waits for its input to close.
    private func chatty() throws -> HelperProcess {
        try started(shell("i=0; while [ $i -lt 40 ]; do head -c 250000 /dev/zero | tr '\\0' a; echo; i=$((i+1)); done; cat >/dev/null; exit 3", maxUnread: 1 << 20))
    }

    @Test func stopIsPoliteToAHelperThatNobodyReadsFrom() async throws {
        let h = try chatty()
        let end = await h.stop(StopSequence(afterClosingInput: .seconds(20)))
        #expect(end?.exit == .code(3) && end?.outputIsComplete == false)
        let got = await collect(h.lines)
        #expect((1..<40).contains(got.lines.count) && got.error == nil)
    }

    @Test func stopDropsNothingWhileSomebodyReads() async throws {
        let h = try chatty()
        var reader = h.lines.makeAsyncIterator()
        #expect(try await reader.next() != nil)
        let stopping = Task { await h.stop(StopSequence(afterClosingInput: .seconds(20))) }
        try await Task.sleep(for: .milliseconds(300))
        var count = 1
        while try await reader.next() != nil { count += 1 }
        #expect(count == 40)
        #expect(await stopping.value == HelperEnd(exit: .code(3), outputIsComplete: true, unsentByteCount: 0))
    }

    /// What README.md says to do in `applicationWillTerminate`.
    @Test(arguments: ["", "trap '' TERM; "]) func nothingIsLeftWhenTheAppQuits(_ trap: String) async throws {
        let h = try started(shell("\(trap)sleep 60 & echo $!; [ -n \"\(trap)\" ] && while :; do sleep 0.05; done; exit 0"))
        let itsOwn = try #require(Int32(text(try await h.firstLine(timeout: .seconds(20)))))
        h.closeInput()
        _ = h.waitForExitBlocking(timeout: .milliseconds(200))
        h.kill()
        #expect(await soon { !isAlive(itsOwn) && !isAlive(h.pid!) })
    }

    @Test func aHelperThatIgnoresTermIsKilled() async throws {
        let h = try started(shell("trap '' TERM; echo up; while :; do sleep 0.05; done"))
        _ = try await h.firstLine(timeout: .seconds(20))
        #expect(await h.stop(quickly)?.exit == .signal(SIGKILL))
        #expect(!h.isRunning)
        let got = await collect(h.lines)
        #expect(got.lines == [] && got.error == nil)   // the app asked for this end
    }

    @Test func stopSeesItThroughWhenItsTaskIsCancelled() async throws {
        let h = try started(shell("trap '' TERM; echo up; while :; do sleep 0.05; done"))
        _ = try await h.firstLine(timeout: .seconds(20))
        let stopping = Task { await h.stop(quickly) }
        stopping.cancel()
        #expect(await stopping.value?.exit == .signal(SIGKILL))
    }

    /// By a debugger, or with SIGSTOP.
    @Test func aPausedHelperHasNotEnded() async throws {
        let h = try started(shell("cat"))
        try h.send(Data("before".utf8))
        #expect(text(try await h.firstLine(timeout: .seconds(20))) == "before")
        #expect(Glue.kill(h.pid!, SIGSTOP) == 0)
        #expect(try await h.waitForExit(timeout: .seconds(1)) == nil && h.isRunning)
        try h.send(Data("after".utf8))
        #expect(Glue.kill(h.pid!, SIGCONT) == 0)
        #expect(text(try await h.firstLine(timeout: .seconds(20))) == "after")
        #expect(await h.stop(patient)?.exit == .code(0))
    }

    @Test func aPausedHelperCanBeStopped() async throws {
        let h = try started(shell("trap '' TERM; echo up; while :; do sleep 0.05; done"))
        _ = try await h.firstLine(timeout: .seconds(20))
        #expect(Glue.kill(h.pid!, SIGSTOP) == 0)
        #expect(await h.stop(quickly)?.exit == .signal(SIGKILL))
        #expect(!isAlive(h.pid!))
    }

    @Test func anExitCodeAndASignalAreNotTheSame() async throws {
        #expect(try await started(shell("exit 9")).waitForExit(timeout: .seconds(20)) != .signal(9))
        for number in [SIGKILL, SIGUSR1, SIGTERM] {   // no SIGSEGV: a Mac would file a crash report for each run
            let coded = try started(shell("exit \(number)")), killed = try started(shell("kill -\(number) $$"))
            #expect(try await coded.waitForExit() == .code(number))
            #expect(try await killed.waitForExit() == .signal(number))
            #expect(coded.exit == .code(number) && killed.exit == .signal(number))
        }
        #expect("\(HelperExit.code(3)), \(HelperExit.signal(9))".hasPrefix("exit code 3, signal 9 (Killed"))
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/perl")), arguments: [(-1, 255), (256, 0), (259, 3)])
    func anExitCodeIsWhatAShellWouldShow(_ given: Int, _ shown: Int32) async throws {
        #expect(try await started(shell("exec perl -MPOSIX -e 'POSIX::_exit(\(given))'")).waitForExit() == .code(shown))
    }

    @Test func waitingForTheExit() async throws {
        let h = shell("read wait; exit 7")
        await #expect(throws: HelperError.notStarted) { try await h.waitForExit() }
        await #expect(throws: HelperError.notStarted) { try await h.waitForEnd(timeout: .seconds(1)) }
        #expect(h.waitForExitBlocking(timeout: .seconds(20)) == nil && h.pid == nil && h.exit == nil)
        try h.start()
        #expect(try await h.waitForExit(timeout: .milliseconds(50)) == nil)
        #expect(h.waitForExitBlocking(timeout: .milliseconds(50)) == nil)

        let waiting = Task { try await h.waitForExit() }
        try await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }   // while the helper runs on
        #expect(h.isRunning)

        let exits = Task {
            try await withThrowingTaskGroup(of: HelperExit.self) { group in
                for _ in 0..<20 { group.addTask { try await h.waitForExit() } }
                return try await group.reduce(into: []) { $0.append($1) }
            }
        }
        h.closeInput()
        #expect(h.waitForExitBlocking(timeout: .seconds(20)) == .code(7))
        #expect(try await exits.value == Array(repeating: .code(7), count: 20))
        #expect(h.pid != nil && h.exit == .code(7))
    }

    @Test func anExitSomebodyElseCollectedStillEndsEverything() async throws {
        for _ in 0..<20 {
            let h = try started(shell("sleep 0.02; exit 5"))
            let pid = try #require(h.pid)
            Thread { var status: Int32 = 0; waitpid(pid, &status, 0) }.start()
            let end = try await h.waitForEnd(timeout: .seconds(10))
            #expect(end?.exit == .code(5) || end?.exit == .unknown)
        }
    }

    /// The same, a moment later: we have seen the exit, and the app collects it before we have cleaned up.
    @Test func nothingIsSignalledOnceSomebodyElseCollectedTheHelper() async throws {
        let h = try started(shell("sleep 30 & echo $!; exit 5", quiet: .seconds(2)))
        let leftover = try #require(Int32(text(try await h.firstLine(timeout: .seconds(20)))))
        defer { _ = Glue.kill(leftover, SIGKILL) }
        #expect(try await h.waitForExit() == .code(5))
        var status: Int32 = 0
        #expect(waitpid(h.pid!, &status, 0) == h.pid!)
        #expect(try await h.waitForEnd(timeout: .seconds(20))?.exit == .code(5))
        #expect(isAlive(leftover))   // its group's number is nobody's now, so it could not be ended safely
    }

    // MARK: What the helper started itself

    @Test func outputFromWhatTheHelperStartedAllArrives() async throws {
        let h = try started(shell("(for i in 1 2 3 4 5 6 7 8; do echo $i; sleep 0.3; done) & exit 0"))
        let got = await collect(h.lines)
        #expect(got.lines == (1...8).map(String.init) && got.error == nil)
        #expect(try await h.waitForEnd() == HelperEnd(exit: .code(0), outputIsComplete: true, unsentByteCount: 0))
    }

    /// With no patience at all, what is there when the helper ends still counts. So does the end of the output itself.
    @Test func whatHasArrivedIsReadHoweverLateWeAre() async throws {
        for _ in 0..<20 {
            let h = try started(shell("i=0; while [ $i -lt 500 ]; do echo line $i; echo error $i >&2; i=$((i+1)); done", quiet: .zero, stderr: .keepTail(bytes: 1 << 20)))
            // Not that the output is complete: a program that another test starts at this moment holds a copy of the pipe for
            // an instant, and then its end is not there yet.
            #expect(await collect(h.lines).lines.count == 500)
            _ = try await h.waitForEnd()
            #expect(h.standardErrorTail.hasSuffix("error 499\n"))
        }
    }

    /// The same when the app asked for the end, and the last words are what the helper says to that.
    @Test func lastWordsAfterStopAreReadHoweverLateWeAre() async throws {
        for _ in 0..<20 {
            let h = try started(shell("cat >/dev/null; yes line | head -n 20000; yes error | head -n 20000 >&2; echo last >&2", quiet: .zero, stderr: .keepTail(bytes: 64)))
            let lines = h.lines
            let reading = Task { await collect(lines).lines.count }
            #expect(await h.stop(StopSequence(afterClosingInput: .seconds(20)))?.exit == .code(0))
            #expect(await reading.value == 20_000)
            #expect(h.standardErrorTail.hasSuffix("last\n"))
        }
    }

    /// The shortest lines take the most room for each byte. A helper that could write them all and end is never cut.
    @Test func manyTinyLinesThatNobodyReadsAreAllThereAfterTheExit() async throws {
        for count in stride(from: 24_000, through: 64_000, by: 8_000) {
            let h = try started(shell("yes a | head -n \(count); exit 0", maxUnread: 10_000))
            guard try await h.waitForExit(timeout: .milliseconds(500)) != nil else { h.kill(); continue }   // more than a pipe holds
            #expect(try await h.waitForEnd().outputIsComplete)
            let got = await collect(h.lines)
            #expect(got.lines.count == count && got.error == nil)
        }
    }

    @Test func aSilentLeftoverThatHoldsTheOutputIsReportedAndEnded() async throws {
        let h = try started(shell("sleep 60 & echo $!; exit 0", quiet: .milliseconds(300)))
        let got = await collect(h.lines)
        #expect(got.lines.count == 1 && got.error == .outputCut)
        #expect(try await h.waitForEnd() == HelperEnd(exit: .code(0), outputIsComplete: false, unsentByteCount: 0))
        let leftover = try #require(Int32(got.lines[0]))
        #expect(await soon { !isAlive(leftover) })
    }

    @Test func nothingIsLeftWhenTheHelperEndsByItself() async throws {
        let h = try started(shell("trap '' TERM; sleep 60 >/dev/null 2>&1 & echo $!; exit 0"))
        let left = try #require(Int32(text(try await h.firstLine(timeout: .seconds(20)))))
        #expect(try await h.waitForEnd().outputIsComplete)
        #expect(await soon { !isAlive(left) })
    }

    @Test(arguments: ["", "trap '' TERM; "]) func stopEndsWhatTheHelperStarted(_ trap: String) async throws {
        let h = try started(shell("\(trap)sleep 60 & echo $!; cat; exit 0"))
        let child = try #require(Int32(text(try await h.firstLine(timeout: .seconds(20)))))
        #expect(isAlive(child))
        #expect(await h.stop(StopSequence(afterClosingInput: .seconds(10)))?.exit == .code(0))
        #expect(await soon { !isAlive(child) })
    }

    /// One that makes a session of its own is a daemon and is left alone. It must not hold anybody up.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/perl")))
    func aDaemonThatKeepsPrintingDoesNotHoldUpStop() async throws {
        let h = try started(shell("perl -MPOSIX -e '$SIG{PIPE}=\"IGNORE\"; $|=1; setsid(); print \"$$\\n\"; for (1..1000) { print \"tick\\n\"; select(undef,undef,undef,0.05) }' & cat", quiet: .milliseconds(300)))
        let daemon = try #require(Int32(text(try await h.firstLine(timeout: .seconds(20)))))
        defer { _ = Glue.kill(daemon, SIGKILL) }
        let took = try await ContinuousClock().measure {
            let end = try #require(await h.stop(StopSequence(afterClosingInput: .seconds(20))))
            #expect(end.exit == .code(0) && !end.outputIsComplete)
        }
        #expect(took < .seconds(20) && isAlive(daemon))
        #expect(await collect(h.lines).error == nil)
    }

    /// The same, printing as fast as it can, with somebody reading.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/perl")))
    func aDaemonThatNeverPausesDoesNotHoldUpStop() async throws {
        let h = try started(shell("perl -MPOSIX -e '$|=1; setsid(); print \"$$\\n\"; $_ = \"x\" x 60 . \"\\n\"; $_ x= 1000; 1 while print' & cat", quiet: .milliseconds(300)))
        let daemon = try #require(Int32(text(try await h.firstLine(timeout: .seconds(20)))))
        defer { _ = Glue.kill(daemon, SIGKILL) }
        let reading = Task { try await h.lines.reduce(into: 0) { count, _ in count += 1 } }
        try await Task.sleep(for: .milliseconds(100))
        let took = await ContinuousClock().measure { #expect(await h.stop(StopSequence(afterClosingInput: .seconds(20)))?.exit == .code(0)) }
        #expect(took < .seconds(20))
        #expect(try await reading.value > 1000)
    }

    /// What is still planned for later must not keep anything in memory.
    @Test func longTimeLimitsHoldNothing() async throws {
        weak var core: Core?
        do {
            let h = try started(shell("echo hi; cat", quiet: .seconds(600)))
            core = h.lines.core
            _ = try await h.firstLine(timeout: .seconds(600))
            #expect(await h.stop(StopSequence(afterClosingInput: .seconds(600), afterTerminate: .seconds(600)))?.exit == .code(0))
        }
        #expect(await soon { core == nil })
    }

    @Test func anEndIsToldAtOnce() async throws {
        for script in ["exit 0", "echo a", "echo b >&2", "echo a; echo b >&2"] {
            let took = try await ContinuousClock().measure {
                for _ in 0..<5 {
                    let end = try await started(shell(script, quiet: .seconds(20))).waitForEnd()
                    #expect(end.outputIsComplete)
                }
            }
            #expect(took < .seconds(20), "\(script)")
        }
    }

    /// Nobody reads, so the loop pauses. The exit lifts the pause, and only then the line that is too long is read.
    @Test(arguments: [HelperSpec.StandardError.discard, .keepTail(bytes: 64)])
    func aTooLongLineReadAfterTheExitStillEndsEverything(_ stderr: HelperSpec.StandardError) async throws {
        let h = try started(shell("i=0; while [ $i -lt 20 ]; do printf '%0900d\\n' 0; i=$((i+1)); done; sleep 0.3; printf '%05000d\\n' 0; exit 0",
                                  maxLine: 1000, maxUnread: 10_000, stderr: stderr))
        let end = try await h.waitForEnd(timeout: .seconds(20))
        #expect(end?.exit == .code(0) && end?.outputIsComplete == false)
        let got = await collect(h.lines)
        #expect(got.lines.count == 20 && got.error == .lineTooLong)
    }

    // MARK: Letting go

    @Test(arguments: [0, 512 * 1024]) func lettingGoOfTheObjectEndsTheHelper(_ unsent: Int) async throws {
        var h: HelperProcess? = try started(shell("trap '' TERM; sleep 60 & echo $!; wait"))
        let pid = try #require(h?.pid)
        let child = try #require(Int32(text(try await h!.firstLine(timeout: .seconds(20)))))
        if unsent > 0 { try h!.send(Data(repeating: 0x61, count: unsent)) }   // a write that will never finish
        let lines = h!.lines
        let reading = Task { await collect(lines) }
        try await Task.sleep(for: .milliseconds(50))
        weak let gone = h
        h = nil
        #expect(gone == nil)
        #expect(await soon { !isAlive(pid) && !isAlive(child) })
        let got = await reading.value
        #expect(got.lines.isEmpty && got.error == nil)
        #expect(await soon { Glue.kill(pid, 0) == -1 })   // collected too
    }

    @Test func nothingBuildsUp() async throws {
        func openFiles() -> Int { (0..<4096).filter { fcntl($0, F_GETFD) != -1 }.count }
        weak var core: Core?
        do {
            let h = try started(shell("echo hi; cat"))
            core = h.lines.core
            _ = try await h.firstLine(timeout: .seconds(20))
            await h.stop()
        }
        #expect(await soon { core == nil })

        let before = openFiles()
        for _ in 0..<10 {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for i in 0..<30 {
                    group.addTask {
                        let h = try started(shell("echo \(i); echo e >&2; exit \(i)"))
                        #expect(await collect(h.lines).lines == ["\(i)"])
                        #expect(try await h.waitForEnd() == HelperEnd(exit: .code(Int32(i)), outputIsComplete: true, unsentByteCount: 0))
                        #expect(h.standardErrorTail == "e\n")
                    }
                }
                try await group.waitForAll()
            }
        }
        #expect(openFiles() - before < 150)   // other tests run meanwhile; a leak would leave 900
    }

    // MARK: Words

    @Test func everyErrorIsAPlainSentence() {
        let all: [HelperError] = [.missing, .startFailed("Permission denied"), .alreadyStarted, .stoppedBeforeStart, .notStarted, .inputClosed,
                                  .lineTooLong, .containsNewline, .tooMuchUnsent, .helperGone, .timedOut, .endedEarly, .linesAlreadyBeingRead, .incompleteLine, .outputCut]
        for error in all {
            let words = (error as any Error).localizedDescription
            #expect(words.hasSuffix(".") && !words.contains("HelperError") && !words.contains("HelperProcess"), "\(words)")
        }
        #expect(Set(all.map { ($0 as any Error).localizedDescription }).count == all.count)
    }
}
