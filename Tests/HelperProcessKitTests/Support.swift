// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Testing
@testable import HelperProcessKit

/// Swift hides popen on a Mac. It is what an older library in an app might use.
@_silgen_name("popen") func cPopen(_ command: UnsafePointer<CChar>, _ mode: UnsafePointer<CChar>) -> OpaquePointer?
@_silgen_name("pclose") func cPclose(_ program: OpaquePointer) -> Int32

let cat = URL(fileURLWithPath: "/bin/cat")

/// Long times to wait, because these tests run many at once, and on a busy machine. A test about a time limit gives its own.
let patient = StopSequence(afterClosingInput: .seconds(20), afterTerminate: .seconds(20), afterKill: .seconds(20))

func shell(_ script: String, maxLine: Int = 1 << 20, maxUnread: Int = 8 << 20, maxUnsent: Int = 16 << 20,
           quiet: Duration = .seconds(20), stderr: HelperSpec.StandardError = .keepTail(bytes: 64),
           environment: HelperSpec.Environment = .inherited(adding: [:]), folder: URL? = nil) -> HelperProcess {
    HelperProcess(spec: HelperSpec(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], environment: environment,
                                   currentDirectory: folder, maxLineBytes: maxLine, maxUnreadBytes: maxUnread,
                                   maxUnsentBytes: maxUnsent, outputWaitAfterExit: quiet, standardError: stderr))
}

func started(_ helper: HelperProcess) throws -> HelperProcess {
    try helper.start()
    return helper
}

func text(_ line: Data) -> String { String(decoding: line, as: UTF8.self) }

/// Something a helper's script can wait for, without its input: `gate.wait`, until the test calls `open`.
struct Gate {
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("gate-\(UUID().uuidString)")
    var wait: String { "while [ ! -e '\(file.path)' ]; do sleep 0.02; done" }
    func open() { _ = FileManager.default.createFile(atPath: file.path, contents: nil) }
    func remove() { try? FileManager.default.removeItem(at: file) }
}

/// Everything `lines` gives, and the error it ends with.
func collect(_ lines: HelperLines) async -> (lines: [String], error: HelperError?) {
    var got: [String] = []
    do {
        for try await line in lines { got.append(text(line)) }
        return (got, nil)
    } catch {
        return (got, error as? HelperError)
    }
}

/// Asks again until the answer is yes, or for twenty seconds.
func soon(_ isTrue: () -> Bool) async -> Bool {
    for _ in 0..<2000 {
        if isTrue() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return isTrue()
}

/// False for one that has ended and is not collected yet, too. A Mac says so a moment after the program's group is empty, so
/// there ask with `soon`.
func isAlive(_ pid: Int32) -> Bool {
    guard Glue.kill(pid, 0) == 0 else { return false }
    #if canImport(Darwin)
    var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    var found = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    return sysctl(&name, UInt32(name.count), &found, &size, nil, 0) == 0 && size > 0 && Int32(found.kp_proc.p_stat) != SZOMB
    #else
    let stat = (try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8)) ?? ") Z "
    return !stat.contains(") Z ")
    #endif
}

/// What this test process holds in memory, in megabytes.
func megabytesHeld() -> Int {
    #if canImport(Darwin)
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return Int(info.phys_footprint / 1_000_000)
    #else
    let pages = (try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8))?.split(separator: " ")[1]
    return Int(pages ?? "0")! * 4096 / 1_000_000
    #endif
}

final class Box<Item: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Item] = []
    func add(_ item: Item) { lock.lock(); items.append(item); lock.unlock() }
    var all: [Item] { lock.lock(); defer { lock.unlock() }; return items }
}

let quickly = StopSequence(afterClosingInput: .milliseconds(100), afterTerminate: .milliseconds(200), afterKill: .seconds(5))
