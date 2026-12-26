# Design

What was chosen for this package, why, what was tried and dropped, and the limits that come with it. Where something was seen on one system or one version only, the text says which.

## Starting a helper: posix_spawn, in a thin layer of our own

`ChildProcess.swift` holds the system calls that start a helper, notice its end and signal it. It starts the helper with `posix_spawn` in a process group of its own, notices the exit without collecting it (`waitid` with `WNOWAIT`), signals, and only then collects. As long as the helper is not collected, its number and its group's number can't go to another program, so a signal can't reach a stranger. The method follows swift-subprocess. No code is copied from it, and the package has no dependencies.

**Why not Foundation's `Process`.** Version 0.1.0 was built on it. `Process` gives the app no say over the process group and has no call for SIGKILL. It also collects the exit itself, so a signal that the app sends on its own can come a moment too late, when the number is already another program's.

**Why not swift-subprocess.** It is the right choice for running a program inside one async function. Our case is another one: a helper that lives as long as an object of the app, and that ordinary code starts. We tried version 1.0.3 with Swift 6.2.4 on Linux, on a machine with 4 processors, on December 22, 2026, and repeated it on December 26. We have not tried it on a Mac.

1. An app needs a start that returns, or throws, on the spot. `run` is async, so we wrapped it in an ordinary call that blocks its thread until the program has started. When 1, 2 or 3 Swift tasks made that call at once, it worked. With 4 or 8 all of them hung, because each caller held a thread that its own `run` needed. This comes from the wrapping and would happen with any async call. Called with `await`, `run` handled 8 programs at once without trouble, and the wrapper worked when Dispatch threads called it. An app can't choose who calls its helper's `start`, so that did not help us.
2. The running program is valid only inside the closure given to `run`, and the exit status comes when `run` returns, after that closure is done. An app then can't wait for the exit alone while something else reads the output.

We will look again if swift-subprocess offers a handle to a running program that outlives a closure.

## What the helper started ends with the helper

- The helper leads a process group. `terminate`, `kill`, `stop` and letting go of the object signal the whole group.
- When the helper ends by itself, what is left in its group gets SIGTERM once the output is over, and SIGKILL a second later.
- Nothing is signalled once something else in the app has collected the helper, because the number may be a stranger's by then.
- A program that has a session or a group of its own is left alone. Its hold on the helper's output is cut, and that is reported. This is the right thing for a daemon. It is also what happens to every program that a helper starts with Foundation's `Process`, which puts each in a group of its own. Such a helper has to end them itself.
- Whether anything is left in the group is asked with signal 0. `proc_listpids` would list the programs, but a sandboxed Mac app may not call it, and with it every stop took a second longer there.
- Side effect: when a helper passes SIGTERM on to its own child, that child sees it twice.

## A line that may be half a line is not passed off as whole

A last line without a newline is delivered if the helper ended with exit code 0. After a crash, a signal or an error code, `lines` throws `incompleteLine` instead. A `120` that arrived may have been the start of `1200`.

## Full buffers: the helper waits, and send throws

- **Output that nobody reads.** Past `maxUnreadBytes` the package stops reading, so the helper has to wait, as with any full pipe. Dropping lines would lose data, and ending the helper would punish a slow reader.
- **After the exit** the rest of the pipe is always read, so waiting for the end never needs a reader. The room for it is counted for the shortest lines, which take the most.
- **After `stop`, with nobody reading,** lines past the limit are dropped, and the result says so. A helper stuck on writing would otherwise never see its input close and never get to its own clean-up.
- **Late is not quiet.** What has arrived when the time is up is read before the output is called quiet, because the app itself may have been held up. After `stop` that goes for the first 1 MB since the exit, which is more than a pipe holds, so a program that never stops printing can't hold up the end.
- **Input that the helper doesn't read.** `send` throws at `maxUnsentBytes`. It can't wait, because it is meant to be called from the main thread. `sendAndWait` waits.
- One line always passes, however long. `maxLineBytes` is the limit for that.

## One loop with poll

The first draft used Dispatch sources. On Linux, with swift-corelibs-libdispatch 6.2.4, they drop a pipe the moment its other end closes, without telling, and this crashed the test run. macOS has other code underneath, so with sources a test on Linux would say little about the Mac. With plain `poll` both systems run the same code.

Each helper costs the app two threads: this loop, and one that waits for the exit.

## The module's name

The module is `HelperProcessKit` and the class is `HelperProcess`. When a module and a type have the same name, `HelperProcess.HelperError` looks inside the class, and nothing else in the module can be named in full.
