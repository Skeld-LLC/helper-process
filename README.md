# helper-process

A Swift package that runs a helper program for a Mac app and talks to it in lines over its standard input and output. The module is called `HelperProcessKit`.

- No call blocks the app's thread while it waits for the helper, so a slow helper doesn't stall the app. There is one exception, for the moment the app quits: `waitForExitBlocking`.
- A helper that crashes, hangs or stops listening reaches the app as an error or an exit code.
- A helper ends when the app stops it, or when the app lets go of the object that owns it.

macOS 13 or later, Swift 6 or later, no dependencies. It also builds on Linux (tested on Ubuntu 24.04).

## What it does not do

- **It does not end every program that a helper started.** One that was put in a process group or a session of its own stays. Foundation's `Process` makes such a group for each program it starts, so a helper written in Swift has to end its own programs itself.
- If the app crashes or is killed, no code here runs. The helper then sees its input close, so it should end on that.
- A line that was sent may never be read. If that matters, have the helper answer.
- One object runs one helper once. Nothing restarts by itself.
- It has no message format. A line is bytes without a newline, and what they mean is up to the app and its helper.
- It does not run on an iPhone or iPad, where an app can't start other programs.
- If the app itself collects its child processes, with `waitpid(-1, …)` or by ignoring SIGCHLD, the exit can come back as `.unknown`, and what the helper left behind is not ended. Its number may be a stranger's by then, so nothing is signaled.
- If the app starts another program in its own way, such as `popen`, at the very instant a helper starts, that program can get a copy of the helper's input. The helper then doesn't see its input close until that program ends, and `stop` ends it with a signal. macOS has no way to rule this out.
- The helper is not in the terminal's foreground group, so Control-C in a terminal reaches the app and not the helper.

## Install

Add it to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/Skeld-LLC/helper-process", exact: "0.2.2"),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "HelperProcessKit", package: "helper-process")]),
]
```

In Xcode: File, Add Package Dependencies, then the same address.

## Use

```swift
import Foundation
import HelperProcessKit

let helper = HelperProcess(spec: HelperSpec(
    executable: Bundle.main.url(forAuxiliaryExecutable: "engine")!,
    arguments: ["serve"],
    environment: .exactly([:])))          // no PATH, no HOME, nothing of the app's

try helper.start()                        // it runs now, or this throws
let hello = try await helper.firstLine(timeout: .seconds(10))
print("ready:", String(decoding: hello, as: UTF8.self))

let lines = helper.lines                  // on its own, so that the task doesn't hold on to the helper
let reading = Task {
    for try await line in lines { print(String(decoding: line, as: UTF8.self)) }
}
try helper.send(Data(#"{"ask":"status"}"#.utf8))   // returns at once; lines go in order

// Later, when the app is done with it:
let end = await helper.stop()             // close its input, then SIGTERM, then SIGKILL
try await reading.value                   // everything it said has been read
if let end { print(end.exit) }            // exit code 0, or signal 9 and its name
```

Keep `helper` in a property. **Letting go of it ends the helper**, with SIGKILL and at once, so call `stop` if it has something to save. Reading `lines` alone does not hold on to the helper, but a task that says `helper.lines` does.

## How it ends

| You want to | Use |
|---|---|
| End it | `await stop()`. A second for each step, or give a `StopSequence` |
| Know when it ends by itself | `try await waitForEnd()`: the helper has ended and all its lines and error text are in |
| Know only that its process is gone | `try await waitForExit()` |
| End it in `applicationWillTerminate` | `closeInput()`, `waitForExitBlocking(timeout:)`, then always `kill()`, for a helper that stayed and for what it started |

- `exit` says how: `.code(3)` is exit code 3, `.signal(11)` is a crash.
- `lines` ending says only that the output is over. It throws when something may be missing: `lineTooLong`, `incompleteLine` (the helper failed in the middle of a line) or `outputCut`.
- What the helper started itself ends with it, unless it is in a session or process group of its own (see the top of this page).
- If something the helper started goes on printing after it, those lines still arrive. After a second of silence the output is cut, and `lines` says so.

## Limits

| | Default | Past it |
|---|---|---|
| `maxLineBytes`, a line either way | 1 MiB | From the helper: `lines` throws `lineTooLong` and the helper is ended. To it: `send` refuses |
| `maxUnreadBytes`, lines nobody has read | 8 MiB | The helper waits until somebody reads. After `stop`, if nobody does, the rest is dropped and `outputIsComplete` is false |
| `maxUnsentBytes`, lines the helper has not taken | 16 MiB | `send` throws `tooMuchUnsent`. `sendAndWait` waits |
| `.keepTail(bytes:)`, error text | 16 KiB | Only the end is kept |

Standard error is never part of the conversation. Keep its tail for debugging, get it line by line with `.lines`, or `.discard` it. A helper, or a library in it, can print anything there, so don't show it to a person.

## Why not something that exists

**[swift-subprocess](https://github.com/swiftlang/swift-subprocess)** (1.0.3, tried on December 22, 2026, and again on December 26), by the Swift project, is the right choice for running a program inside one async function. Our helpers live as long as an object of the app, and ordinary code starts them. In swift-subprocess the running program can be used only inside the closure given to its async `run`, and the exit status comes when `run` returns, after that closure is done. So we wrapped `run` in an ordinary call that waits until the program has started. When 4 or 8 Swift tasks made that call at once, all of them hung (Linux, 4 processors, Swift 6.2.4), because each held a thread that its own `run` needed. That is the wrapper's fault. Called with `await`, as it is meant to be, `run` handled 8 programs at once without trouble, and so did the wrapper when Dispatch threads called it. We have not tried any of this on a Mac.

**Foundation's `Process`** gives the app no say over the helper's process group and has no call for SIGKILL. It also collects the exit itself, so a signal that the app sends on its own can come a moment too late and reach another program that has the number by then.

`docs/DESIGN.md` has the other choices and the reasons for them.

## Tests

`swift test` runs them all against small shell scripts, on a Mac or on Linux. It needs Swift 6.2: with 6.0 the package builds and its tests don't. Three of them need `/usr/bin/perl` and are skipped without it. They start many programs at once, so on a very busy computer one can run out of time.

`.github/workflows/test.yml` runs them on Linux where GitHub Actions is turned on, and on a Mac when somebody starts it by hand and ticks "Run on a Mac too".

## Changes

See `CHANGELOG.md`. Before 1.0, a new middle number (0.1 to 0.2) can break an app, and the changelog says how. A new last number never does.

## License

Copyright Skeld LLC.

This package is under the Mozilla Public License 2.0. The full text is in `LICENSE`.

The way it starts a program and notices its end follows [swift-subprocess](https://github.com/swiftlang/swift-subprocess), by the Swift project (Apache License 2.0 with Runtime Library Exception). No code is copied from it.
