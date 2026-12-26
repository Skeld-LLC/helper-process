# Changes

Before 1.0, a new middle number (0.1 to 0.2) can break an app, and says how here. A new last number never does. A version, once tagged, never changes.

0.2.2 is the first public version. The versions before it were used only inside our own apps and can't be downloaded. Their entries stay because the reasons behind the code are in them.

## 0.2.2 (December 26, 2026)

- The first public version, under the Mozilla Public License 2.0.
- The code is the same as in 0.2.1, apart from the license notice at the top of each file and the wording of two comments in the tests. No test was changed or removed.
- The Mac job of the test workflow uses `macos-26`. The tests need Swift 6.2, which the Xcode on `macos-15` does not have.
- README: how to install the package, what it does not do, how it compares with swift-subprocess and Foundation's `Process`, and the license. The example prints what the helper says, so it runs as it stands.
- `docs/DESIGN.md` is new. It has the reasons for the main choices.

## 0.2.1 (December 22, 2026)

Four faults of 0.2.0. An app changes nothing but the version.

- Output that had already arrived could be lost, with `outputCut`, if the app itself was held up for a second after its helper had ended. What is waiting is now read first. After `stop` too, where lines were lost without an error.
- Very many very short lines that nobody had read yet could be cut after the helper had ended. There is now room for all of them.
- On a Mac, a helper that was only paused, by a debugger or with SIGSTOP, was taken for one that had ended, and was then killed. macOS answers for a paused program although only ended ones are asked for.
- `HelperExit.code` is always 0 to 255, as a shell shows it. A helper that ended with `exit(-1)` could give another number on a Mac than on Linux.

## 0.2.0 (December 22, 2026)

New insides, and fixes from a code review and a design review of 0.1.0. The insides no longer use Foundation's `Process`. `docs/DESIGN.md` says why.

### Breaking: what an app has to change
- The module is `HelperProcessKit`. Write `import HelperProcessKit`, and in Package.swift `.product(name: "HelperProcessKit", package: "helper-process")`. The class is still `HelperProcess`.
- How a helper ended is a `HelperExit`, not a number: `.code(3)` for exit code 3, `.signal(9)` for one that was killed. `exitStatus` is now `exit`.
- `stop` gives back a `HelperEnd?`: the exit, whether all output arrived, and how many bytes never went out. It returns after the last output is in.
- `waitForExit(timeout:)` can throw: `notStarted`, or `CancellationError` as soon as its task is cancelled. It used to ignore both. In a loop, use the new `waitForExit()` without a time limit instead.
- `waitForExitBlocking(timeout:)` takes a `Duration`, such as `.seconds(3)`.
- `lines` is a `HelperLines`, not an `AsyncThrowingStream`. `for try await` works as before. Two readers at once used to crash the app; now the second gets `linesAlreadyBeingRead`.
- `lines` no longer ends with `helperGone` when a write fails. What the helper said last arrives, and then it ends.
- A half line at the end is delivered only if the helper ended with exit code 0. Otherwise `lines` throws `incompleteLine`.
- `send` before `start` throws `notStarted`, not `inputClosed`. After the helper has ended it throws `helperGone`.
- After `stop`, an object that was not started yet can't be started any more.
- There are new cases in `HelperError`, for a `switch` over all of them: `stoppedBeforeStart`, `notStarted`, `tooMuchUnsent`, `linesAlreadyBeingRead`, `incompleteLine`, `outputCut`.

### New
- `waitForEnd()` returns once the helper has ended, all its lines and error text are in, and nothing it started is left. No more waiting a moment for the last error text.
- `sendAndWait(_:)` returns when the line has gone into the helper's input.
- `waitForExit()` and `waitForEnd()` without a time limit.
- Limits: `maxUnreadBytes` (8 MiB), after which the helper has to wait (after `stop`, what nobody reads is dropped instead, and `outputIsComplete` says so), and `maxUnsentBytes` (16 MiB), after which `send` throws `tooMuchUnsent`.
- Every error has a plain sentence in `localizedDescription`.
- `firstLine` that times out no longer ends `lines`. A cancelled reader doesn't either.
- It builds and passes its tests on Linux as well, so they run on every push.

### Fixed
- The error text tail kept everything the helper ever wrote in memory (195 MB after 200 MB). It now keeps the tail.
- An object with an unfinished write was never let go, so its helper ran on.
- Crashes: `closeInput` or `terminate` before `start`, `start` again after a failed start, `start` from several threads, and `maxLineBytes: .max`.
- Unread lines and unsent lines filled memory without a limit.
- The last output was lost when a write failed, and output from programs the helper started was cut without a word after a second.
- `stop`, and letting go of the object, left running what the helper had started. A helper that sent a too long line and ignored SIGTERM ran on too.
- Another program started by the app could hold the helper's input open.
- `lines` never ended when the program was missing.
- A signal could in theory reach another program that had been given the helper's old number.

### Tests
The 21 old tests are rewritten for the new names and split into three groups. One was turned around on purpose: `writeToAGoneHelperEndsTheStream` expected the last output to be lost.

## 0.1.0 (December 11, 2026)

The first version, merged from three copies in our own apps.
