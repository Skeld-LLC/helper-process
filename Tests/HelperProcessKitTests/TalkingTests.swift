// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Testing
@testable import HelperProcessKit

/// Lines in, lines out, and the limits on both.
@Suite(.timeLimit(.minutes(1))) struct TalkingTests {
    @Test func linesGoBothWaysInOrder() async throws {
        let h = try started(HelperProcess(spec: HelperSpec(executable: cat, environment: .exactly([:]))))
        for i in 0..<200 { try h.send(Data("line \(i)".utf8)) }
        h.closeInput()
        let got = await collect(h.lines)
        #expect(got.lines == (0..<200).map { "line \($0)" } && got.error == nil)
        #expect(try await h.waitForEnd() == HelperEnd(exit: .code(0), outputIsComplete: true, unsentByteCount: 0))
    }

    /// Two sends a hair apart, over and over: the second must not get lost while the loop wakes up for the first.
    @Test func aSendWhileTheLoopWakesUpIsNotLost() async throws {
        let h = try started(HelperProcess(spec: HelperSpec(executable: cat, environment: .exactly([:]))))
        for round in 0..<2000 {
            try h.send(Data("a".utf8))
            for _ in 0..<(round % 50) * 20 { _ = h.pid }
            try h.send(Data("b".utf8))
            #expect(text(try await h.firstLine(timeout: .seconds(20))) == "a")
            #expect(text(try await h.firstLine(timeout: .seconds(20))) == "b")
        }
    }

    /// The example in README.md, which must reach its last line.
    @Test func theReadmeExample() async throws {
        let shown = Box<String>()
        let helper = shell("echo hello; while read line; do echo \"got $line\"; done", environment: .exactly([:]))
        try helper.start()
        let hello = try await helper.firstLine(timeout: .seconds(10))
        #expect(text(hello) == "hello")

        let lines = helper.lines
        let reading = Task {
            for try await line in lines { shown.add(text(line)) }
        }
        try helper.send(Data(#"{"ask":"status"}"#.utf8))

        let end = await helper.stop(StopSequence(afterClosingInput: .seconds(20)))
        try await reading.value
        #expect(end?.exit == .code(0) && shown.all == [#"got {"ask":"status"}"#])
    }

    @Test func aLongLineGoesThereAndBack() async throws {
        let h = try started(HelperProcess(spec: HelperSpec(executable: cat, environment: .exactly([:]), maxLineBytes: 64 << 20)))
        let long = Data((0..<(20 << 20)).map { UInt8(truncatingIfNeeded: 97 + $0 % 26) })
        try h.send(long)
        h.closeInput()
        #expect(try await h.firstLine(timeout: .seconds(30)) == long)
    }

    @Test func carriageReturnsAndEmptyLinesAndALastLineWithoutItsNewline() async throws {
        let h = try started(shell(#"printf 'a\r\n\n\nb\nc'"#))
        let got = await collect(h.lines)
        #expect(got.lines == ["a", "b", "c"] && got.error == nil)
        #expect(try await h.waitForEnd().outputIsComplete)
    }

    @Test(arguments: ["kill -9 $$", "exit 1"]) func aHalfLineFromAFailedHelperIsNotPassedOffAsWhole(_ end: String) async throws {
        let h = try started(shell("echo whole; printf 120; \(end)"))
        let got = await collect(h.lines)
        #expect(got.lines == ["whole"] && got.error == .incompleteLine)
        #expect(try await h.waitForEnd().outputIsComplete == false)
    }

    @Test func aTooLongLineEndsTheOutputAndTheHelperEvenIfItIgnoresTerm() async throws {
        let h = try started(shell("trap '' TERM PIPE; echo first; head -c 5000 /dev/zero | tr '\\0' a; echo; while :; do sleep 0.05; done", maxLine: 1000))
        let got = await collect(h.lines)
        #expect(got.lines == ["first"] && got.error == .lineTooLong)
        let end = try await h.waitForEnd(timeout: .seconds(10))
        #expect(end == HelperEnd(exit: .signal(SIGKILL), outputIsComplete: false, unsentByteCount: 0))
    }

    @Test func aLineExactlyAtTheLimitPasses() async throws {
        let h = try started(shell("head -c 1000 /dev/zero | tr '\\0' a; printf '\\r\\n'", maxLine: 1000))
        let got = await collect(h.lines)
        #expect(got.lines.map(\.utf8.count) == [1000] && got.error == nil)
    }

    @Test func noLimitsAtAllAreFine() async throws {
        let h = try started(shell("cat; cat >&2 </dev/null", maxLine: .max, maxUnread: .max, maxUnsent: .max, quiet: .seconds(Int64.max), stderr: .keepTail(bytes: .max)))
        try h.send(Data("hello".utf8))
        #expect(text(try await h.firstLine(timeout: .seconds(Int64.max))) == "hello")
        h.closeInput()
        #expect(try await h.waitForEnd(timeout: .seconds(Int64.max))?.exit == .code(0))
    }

    @Test func sendRefusesBadLines() async throws {
        let gate = Gate()
        defer { gate.remove() }
        let h = shell("cat; \(gate.wait)", maxLine: 4)
        #expect(throws: HelperError.notStarted) { try h.send(Data("ok".utf8)) }
        try h.start()
        #expect(throws: HelperError.lineTooLong) { try h.send(Data("12345".utf8)) }
        #expect(throws: HelperError.containsNewline) { try h.send(Data("a\nb".utf8)) }
        h.closeInput()
        #expect(throws: HelperError.inputClosed) { try h.send(Data("ok".utf8)) }
        gate.open()
        _ = try await h.waitForExit()
        #expect(throws: HelperError.helperGone) { try h.send(Data("ok".utf8)) }
    }

    @Test func aHelperThatDoesNotReadStallsNobodyAndHoldsLimitedMemory() async throws {
        let h = try started(shell("exec sleep 30", maxUnsent: 2 << 20))
        let half = Data(repeating: 0x61, count: 512 * 1024)
        let took = try ContinuousClock().measure { for _ in 0..<3 { try h.send(half) } }
        #expect(took < .seconds(20))
        #expect(throws: HelperError.tooMuchUnsent) { for _ in 0..<3 { try h.send(half) } }
        let end = await h.stop(StopSequence(afterClosingInput: .milliseconds(100), afterTerminate: .seconds(5)))
        #expect(end?.exit == .signal(SIGTERM))
        #expect((end?.unsentByteCount ?? 0) > 1 << 20)
    }

    @Test func sendAndWaitWaitsForRoom() async throws {
        let gate = Gate()
        defer { gate.remove() }
        let h = try started(shell("\(gate.wait); exec cat >/dev/null", maxUnsent: 0))
        try await h.sendAndWait(Data("small".utf8))
        let sent = Box<Bool>()
        let sending = Task { try await h.sendAndWait(Data(repeating: 0x61, count: 1 << 20)); sent.add(true) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(sent.all.isEmpty)
        gate.open()
        try await sending.value
        await h.stop()
    }

    @Test func sendAndWaitCanBeCancelledAndNeverLeavesHalfALine() async throws {
        let gate = Gate()
        defer { gate.remove() }
        let h = try started(shell("\(gate.wait); exec cat"))
        let big = Data(repeating: 0x61, count: 1 << 20)
        let begun = Task { try await h.sendAndWait(big) }
        #expect(await soon { (1...(1 << 20)).contains(h.lines.core.unsentByteCount) })
        try await Task.sleep(for: .milliseconds(50))   // the pipe is full by now
        let left = h.lines.core.unsentByteCount
        let queued = Task { try await h.sendAndWait(Data("never".utf8)) }
        #expect(await soon { h.lines.core.unsentByteCount == left + 6 })
        begun.cancel()
        queued.cancel()
        await #expect(throws: CancellationError.self) { try await begun.value }
        await #expect(throws: CancellationError.self) { try await queued.value }
        gate.open()
        try h.send(Data("after".utf8))
        h.closeInput()
        let got = await collect(h.lines)
        #expect(got.lines.map(\.utf8.count) == [1 << 20, 5] && got.lines.last == "after")
        #expect(try await h.waitForEnd().unsentByteCount == 0)
    }

    @Test func sendAndWaitHearsThatTheHelperEnded() async throws {
        let h = try started(shell("sleep 0.2; exit 4"))
        await #expect(throws: HelperError.self) { try await h.sendAndWait(Data(repeating: 0x61, count: 1 << 20)) }
        #expect(try await h.waitForExit() == .code(4))
    }

    @Test func lastWordsArriveAfterTheHelperStopsListening() async throws {
        let gate = Gate()
        defer { gate.remove() }
        let h = try started(shell("exec 0<&-; echo ready; \(gate.wait); echo 'the answer'"))
        #expect(text(try await h.firstLine(timeout: .seconds(20))) == "ready")
        // Nobody will read what is sent now. The first lines can still go out: a program that another test starts at this
        // moment holds a copy of the pipe for an instant.
        #expect(await soon { (try? h.send(Data("x".utf8))) == nil })
        #expect(throws: HelperError.inputClosed) { try h.send(Data("x".utf8)) }
        gate.open()
        let got = await collect(h.lines)
        #expect(got.lines == ["the answer"] && got.error == nil)
        #expect(try await h.waitForEnd().unsentByteCount > 0)
    }

    @Test func aHelperThatTalksTooMuchHasToWait() async throws {
        let done = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: done) }
        let h = try started(shell("i=0; while [ $i -lt 40 ]; do head -c 250000 /dev/zero | tr '\\0' a; echo; i=$((i+1)); done; touch '\(done.path)'", maxUnread: 1 << 20))
        try await Task.sleep(for: .seconds(1))
        #expect(!FileManager.default.fileExists(atPath: done.path) && h.isRunning)
        let got = await collect(h.lines)
        #expect(got.lines.count == 40 && got.lines.allSatisfy { $0.utf8.count == 250_000 } && got.error == nil)
        #expect(try await h.waitForEnd() == HelperEnd(exit: .code(0), outputIsComplete: true, unsentByteCount: 0))
    }

    @Test func theEndComesWithNobodyReadingAndNothingIsLost() async throws {
        let h = try started(shell("i=0; while [ $i -lt 50 ]; do head -c 1000 /dev/zero | tr '\\0' a; echo; i=$((i+1)); done", maxUnread: 0))
        // More than `maxUnread` allows, less than a pipe holds, so the helper itself can end.
        #expect(try await h.waitForEnd(timeout: .seconds(20))?.outputIsComplete == true)
        #expect(await collect(h.lines).lines.count == 50)
    }

    // MARK: Who reads

    @Test func aSecondReaderIsRefusedAndTheFirstGetsEverything() async throws {
        let h = try started(shell("read go; for i in 1 2 3; do echo $i; done"))
        let first = Task { await collect(h.lines) }
        try await Task.sleep(for: .milliseconds(100))
        let second = await collect(h.lines)
        #expect(second.lines.isEmpty && second.error == .linesAlreadyBeingRead)
        await #expect(throws: HelperError.linesAlreadyBeingRead) { try await h.firstLine(timeout: .seconds(1)) }
        try h.send(Data("go".utf8))
        let got = await first.value
        #expect(got.lines == ["1", "2", "3"] && got.error == nil)
    }

    @Test func aCancelledReaderSaysSoAndTheNextGoesOn() async throws {
        let h = try started(shell("echo a; read go; echo b; echo c"))
        let seen = Box<String>()
        let first = Task { for try await line in h.lines { seen.add(text(line)) } }
        #expect(await soon { seen.all == ["a"] })
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        try h.send(Data("go".utf8))
        #expect(await collect(h.lines).lines == ["b", "c"])
    }

    @Test func breakingOffLeavesTheRestForLater() async throws {
        let h = try started(shell("for i in 1 2 3 4; do echo $i; done"))
        for try await line in h.lines where text(line) == "2" { break }
        #expect(await collect(h.lines).lines == ["3", "4"])
        #expect(await collect(h.lines).lines == [])
    }

    @Test func firstLineHandshake() async throws {
        let h = try started(shell(#"echo '{"ready":true}'; echo second"#))
        #expect(text(try await h.firstLine(timeout: .seconds(20))) == #"{"ready":true}"#)
        #expect(await collect(h.lines).lines == ["second"])
    }

    @Test func aFirstLineThatIsLateIsNotLost() async throws {
        let h = try started(shell("read go; echo late"))
        await #expect(throws: HelperError.timedOut) { try await h.firstLine(timeout: .milliseconds(100)) }
        try h.send(Data("go".utf8))
        #expect(text(try await h.firstLine(timeout: .seconds(20))) == "late")
    }

    @Test func firstLineSeesTheEnd() async throws {
        let h = try started(shell("exit 3"))
        await #expect(throws: HelperError.endedEarly) { try await h.firstLine(timeout: .seconds(20)) }
        #expect(try await h.waitForExit() == .code(3))
    }

    // MARK: Standard error

    @Test func onlyTheTailOfTheErrorTextIsKeptAndItIsAllThereAtTheEnd() async throws {
        for _ in 0..<20 {
            let h = try started(shell("printf '%s' 0123456789012345678901234567890123456789012345678901234567890123456789XYZ >&2; exit 2", stderr: .keepTail(bytes: 10)))
            #expect(try await h.waitForEnd().exit == .code(2))
            #expect(h.standardErrorTail == "3456789XYZ" && h.standardErrorByteCount == 73)
        }
    }

    @Test func aFloodOfErrorTextIsNotKept() async throws {
        let before = megabytesHeld()
        let h = try started(shell("head -c 300000000 /dev/zero >&2; echo done", stderr: .keepTail(bytes: 100_000)))
        #expect(text(try await h.firstLine(timeout: .seconds(50))) == "done")
        _ = try await h.waitForEnd()
        #expect(h.standardErrorByteCount == 300_000_000 && h.standardErrorTail.utf8.count == 100_000)
        #expect(megabytesHeld() - before < 150)
    }

    @Test func errorLinesAreCutAndAllHandedOnBeforeTheEnd() async throws {
        let seen = Box<String>()
        let h = try started(shell("echo first >&2; head -c 100 /dev/zero | tr '\\0' e >&2; echo >&2; printf last >&2",
                                  stderr: .lines(maxLine: 10) { Thread.sleep(forTimeInterval: $0 == "last" ? 0.5 : 0.05); seen.add($0) }))
        _ = try await h.waitForEnd()
        #expect(seen.all == ["first", "eeeeeeeeee", "last"])
    }

    @Test func discardedErrorTextNeverBlocks() async throws {
        let h = try started(shell("head -c 1000000 /dev/zero >&2; echo done", stderr: .discard))
        #expect(await collect(h.lines).lines == ["done"])
        #expect(try await h.waitForEnd().exit == .code(0) && h.standardErrorByteCount == 0)
    }
}

/// The cutter alone, with the bytes split in every way.
@Suite struct LineCutterTests {
    private func cut(_ input: String, every size: Int, cap: Int, cutting: Bool) -> (lines: [String], accepted: Bool) {
        var cutter = LineCutter(cap: cap, cutsLongLines: cutting)
        var got: [String] = []
        let bytes = Array(input.utf8)
        for start in stride(from: 0, to: bytes.count, by: size) {
            let ok = bytes[start..<min(start + size, bytes.count)].withUnsafeBytes { chunk in cutter.add(chunk) { got.append(text($0)) } }
            if !ok { return (got, false) }
        }
        let (rest, accepted) = cutter.rest()
        return (got + [rest].compactMap { $0.map(text) }, accepted)
    }

    @Test(arguments: 1...12) func theSameLinesHoweverTheyArrive(_ size: Int) {
        #expect(cut("one\r\n\ntwo\n\r\nabcdef\r\nend", every: size, cap: 6, cutting: false) == (["one", "two", "abcdef", "end"], true))
        #expect(cut("one\nabcdefg\nend", every: size, cap: 6, cutting: false) == (["one"], false))
        #expect(cut("one\nabcdefg", every: size, cap: 6, cutting: false) == (["one"], false))
        #expect(cut("one\nabcdefghijkl\r\nend\nabcdefghi", every: size, cap: 6, cutting: true) == (["one", "abcdef", "end", "abcdef"], true))
        #expect(cut("a\rb\n\r", every: size, cap: .max, cutting: false) == (["a\rb"], true))
        #expect(cut("a\n\n", every: size, cap: 0, cutting: false) == ([], false))
    }
}
