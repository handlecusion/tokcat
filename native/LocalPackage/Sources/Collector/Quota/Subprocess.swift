import Foundation

// Port of the subprocess guard in agent_usage.rs (:865-946).
//
// `Command::output()` with a deadline, killing the child if it overruns.
// Both callers run on the refresh loop's schedule and shell out to binaries
// that can block forever: `security` raises a modal when the keychain ACL no
// longer matches the caller, and a wedged `claude` shim never returns.
//
// A spawn failure is a `.failure`. Otherwise the three outcomes stay
// distinct: `.failed` means the binary ran and answered no, `.timedOut`
// means we learned nothing. Callers must not collapse those two — for
// `security`, "no such keychain item" and "the read stalled" lead to
// opposite conclusions about whether Claude is set up at all.
// (Encodes commit a804dd5: the reap shares the read's deadline, and a
// timeout is never folded into "ran and said no".)

/// Ceiling for the helper binaries we shell out to (`security`, `claude`).
let subprocessTimeout: TimeInterval = 5

/// Outcome of `outputWithTimeout`, kept three-way on purpose.
enum SubprocessOutcome {
    /// Exited zero; stdout captured.
    case ok(Data)
    /// Ran to completion and exited non-zero.
    case failed
    /// Hit the deadline and was killed. Says nothing about the answer.
    case timedOut
}

/// Wrapper for moving non-Sendable Foundation handles into the reader
/// thread. Safe here because the semaphore orders every access.
private struct UncheckedSendable<T>: @unchecked Sendable {
    let value: T
}

private final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func store(_ new: Data) {
        lock.lock()
        data = new
        lock.unlock()
    }

    func take() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

/// `output_with_timeout`: run `executable` with `arguments`, reading stdout
/// with a deadline and optional byte ceiling. `.failure(message)` is a spawn
/// failure or an output limit violation.
func outputWithTimeout(
    _ executable: String,
    _ arguments: [String],
    timeout: TimeInterval,
    maximumOutputBytes: Int? = nil,
    currentDirectory: URL? = nil
) -> Result<SubprocessOutcome, QuotaError> {
    let deadline = DispatchTime.now() + timeout
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.currentDirectoryURL = currentDirectory
    process.standardInput = FileHandle.nullDevice
    let stdout = Pipe()
    process.standardOutput = stdout
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
    } catch {
        return .failure(QuotaError("\(error.localizedDescription)"))
    }

    // Read on a separate thread: past ~64KB the child blocks writing until
    // someone drains the pipe, so an in-line read before wait() can deadlock.
    let buffer = OutputBuffer()
    let semaphore = DispatchSemaphore(value: 0)
    let handleBox = UncheckedSendable(value: stdout.fileHandleForReading)
    Thread.detachNewThread {
        let data = readSubprocessOutput(handleBox.value, maximumBytes: maximumOutputBytes)
        buffer.store(data)
        semaphore.signal()
    }

    if semaphore.wait(timeout: deadline) == .timedOut {
        killSubprocess(process)
        return .success(.timedOut)
    }
    let data = buffer.take()
    if let maximumOutputBytes, data.count > maximumOutputBytes {
        killSubprocess(process)
        return .failure(QuotaError("Command output is too large."))
    }
    // A closed pipe doesn't mean the child is gone — it can close stdout and
    // keep running, so the reap gets the same deadline the read did. An
    // unbounded wait here would park this thread for the child's lifetime
    // and hand back a success as if nothing were wrong.
    guard let status = waitUntil(process, deadline: deadline) else {
        killSubprocess(process)
        return .success(.timedOut)
    }
    return .success(status == 0 ? .ok(data) : .failed)
}

/// stdout and stderr from one run. stderr is kept so a caller can tell
/// "please sign in" from "unexpected argument" without starting anything else.
struct CapturedProcessOutput: Equatable {
    var stdout: Data
    var stderr: Data
}

/// Same deadline rules as `outputWithTimeout`, but stderr is captured instead
/// of discarded. A non-zero exit still returns the pipes so the caller can
/// classify the failure.
enum CapturedSubprocessOutcome {
    case ok(CapturedProcessOutput)
    case failed(stdout: Data, stderr: Data)
    case timedOut
}

func capturedOutputWithTimeout(
    _ executable: String,
    _ arguments: [String],
    timeout: TimeInterval,
    maximumOutputBytes: Int? = nil,
    currentDirectory: URL? = nil
) -> Result<CapturedSubprocessOutcome, QuotaError> {
    let deadline = DispatchTime.now() + timeout
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.currentDirectoryURL = currentDirectory
    // A closed stdin so the CLI cannot sit on an interactive prompt.
    process.standardInput = FileHandle.nullDevice
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    do {
        try process.run()
    } catch {
        return .failure(QuotaError("\(error.localizedDescription)"))
    }

    // Both pipes have to be drained. A full unread stderr buffer stalls the
    // child the same way an unread stdout buffer does.
    let stdoutBuffer = OutputBuffer()
    let stderrBuffer = OutputBuffer()
    let stdoutDone = DispatchSemaphore(value: 0)
    let stderrDone = DispatchSemaphore(value: 0)
    let stdoutHandle = UncheckedSendable(value: stdout.fileHandleForReading)
    let stderrHandle = UncheckedSendable(value: stderr.fileHandleForReading)
    Thread.detachNewThread {
        let data = readSubprocessOutput(stdoutHandle.value, maximumBytes: maximumOutputBytes)
        stdoutBuffer.store(data)
        stdoutDone.signal()
    }
    Thread.detachNewThread {
        // Keep the first slice for the error text and keep reading so a
        // chatty CLI cannot fill the pipe and block past the deadline.
        let data = readAndDrain(stderrHandle.value, maximumStoredBytes: 16 * 1024)
        stderrBuffer.store(data)
        stderrDone.signal()
    }

    // stdout is capped, so a huge body makes that reader return before the
    // child exits. Decide that case before waiting on stderr: the unread
    // tail can fill the pipe and stall the child, which would otherwise
    // look like a timeout.
    if stdoutDone.wait(timeout: deadline) == .timedOut {
        killSubprocess(process)
        return .success(.timedOut)
    }
    let stdoutData = stdoutBuffer.take()
    if let maximumOutputBytes, stdoutData.count > maximumOutputBytes {
        killSubprocess(process)
        _ = stderrDone.wait(timeout: deadline)
        return .failure(QuotaError("Command output is too large."))
    }
    if stderrDone.wait(timeout: deadline) == .timedOut {
        killSubprocess(process)
        return .success(.timedOut)
    }
    let stderrData = stderrBuffer.take()
    guard let status = waitUntil(process, deadline: deadline) else {
        killSubprocess(process)
        return .success(.timedOut)
    }
    if status == 0 {
        return .success(.ok(CapturedProcessOutput(stdout: stdoutData, stderr: stderrData)))
    }
    return .success(.failed(stdout: stdoutData, stderr: stderrData))
}

private func readSubprocessOutput(_ handle: FileHandle, maximumBytes: Int?) -> Data {
    guard let maximumBytes else { return (try? handle.readToEnd()) ?? Data() }
    var data = Data()
    while data.count <= maximumBytes {
        let count = min(64 * 1024 - 1, maximumBytes - data.count) + 1
        guard let chunk = try? handle.read(upToCount: count), !chunk.isEmpty else { break }
        data.append(chunk)
    }
    return data
}

/// Read until EOF, retaining only the first `maximumStoredBytes`.
private func readAndDrain(_ handle: FileHandle, maximumStoredBytes: Int) -> Data {
    var stored = Data()
    while true {
        guard let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty else { break }
        if stored.count < maximumStoredBytes {
            stored.append(contentsOf: chunk.prefix(maximumStoredBytes - stored.count))
        }
    }
    return stored
}

/// Poll for exit until `deadline`. `nil` means still running.
private func waitUntil(_ process: Process, deadline: DispatchTime) -> Int32? {
    while true {
        if !process.isRunning {
            return process.terminationStatus
        }
        if DispatchTime.now() >= deadline {
            return nil
        }
        usleep(10_000)
    }
}

/// Foundation reaps the child. A synchronous wait can outlast the deadline
/// when a descendant retains an inherited descriptor.
func killSubprocess(_ process: Process) {
    guard process.isRunning else { return }
    kill(process.processIdentifier, SIGKILL)
}
