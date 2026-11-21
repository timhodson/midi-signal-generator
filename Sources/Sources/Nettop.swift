import Darwin
import Foundation
import SignalBus

/// Parses `nettop -P -d -L 0 -s N -J bytes_in,bytes_out -x` output.
///
/// The output is a series of CSV blocks, each starting with the header ",bytes_in,bytes_out,".
/// The first block holds cumulative totals since boot and is skipped; every later block holds
/// per-process byte deltas for the last interval. Rows look like "Brave Browser H.10275,1234,56,".
/// Names are truncated by nettop (~15 chars) and may contain spaces and dots, so the pid is
/// split off at the *last* dot. Each process is named after its app (`AppName`), so an app's
/// helper processes are summed under one name.
public struct NettopParser: Sendable {
    public struct Snapshot: Sendable, Equatable {
        /// App name -> bytes in + out during the interval.
        public var bytesByApp: [String: Double]
        public var total: Double { bytesByApp.values.reduce(0, +) }
    }

    private var current: [String: Double]?
    private var blocksSeen = 0
    private let resolve: @Sendable (String, Int32) -> String
    /// pid -> app name, for the processes in the last two blocks (pids are reused eventually).
    private var names: [Int32: String] = [:]
    private var seen: Set<Int32> = []

    /// `resolve` names a process's app from nettop's name and its pid.
    public init(resolve: @escaping @Sendable (String, Int32) -> String = AppName.resolve(processName:pid:)) {
        self.resolve = resolve
    }

    /// Feed one line; returns a completed snapshot when a new block header closes the previous one.
    public mutating func feed(line raw: String) -> Snapshot? {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }

        if line.hasPrefix(",bytes_in") {
            defer {
                blocksSeen += 1
                current = [:]
                names = names.filter { seen.contains($0.key) }
                seen = []
            }
            // Block 1 is totals-since-boot; only emit deltas (block 2 onwards).
            guard blocksSeen >= 2, let finished = current else { return nil }
            return Snapshot(bytesByApp: finished)
        }

        guard current != nil else { return nil }
        let fields = line.split(separator: ",", omittingEmptySubsequences: false)
        guard fields.count >= 3,
              let bytesIn = Double(fields[fields.count - 3]),
              let bytesOut = Double(fields[fields.count - 2])
        else { return nil }
        let nameAndPid = fields[0..<(fields.count - 3)].joined(separator: ",")
        var process = nameAndPid, pid: Int32 = 0
        if let dot = nameAndPid.lastIndex(of: "."), let n = Int32(nameAndPid[nameAndPid.index(after: dot)...]) {
            process = String(nameAndPid[..<dot]).trimmingCharacters(in: .whitespaces)
            pid = n
        }
        let name: String
        if let known = names[pid], pid > 0 {
            name = known
        } else {
            name = resolve(process, pid)
            if pid > 0 { names[pid] = name }
        }
        if pid > 0 { seen.insert(pid) }
        let bytes = bytesIn + bytesOut
        if bytes > 0 { current?[name, default: 0] += bytes }
        return nil
    }
}

/// Per-app network traffic for this Mac, without root, by running `nettop`.
///
/// nettop block-buffers when its stdout is a pipe, so it is run on a pseudo-terminal to get
/// one block per interval (docs/decisions/0004-local-traffic-via-nettop.md). It runs under
/// `GuardedChild`, so it dies with this process even on a crash or `kill -9`.
///
/// Emits streams:
/// - `net.total.bytesPerSec`
/// - `net.app.bytesPerSec` keyed by app name (apps that go quiet are sent as 0 once)
public final class NettopSource: SignalSource, @unchecked Sendable {
    public let name = "nettop"
    public let interval: Int
    private var child: GuardedChild?
    private var master: FileHandle?
    private let lock = NSLock()

    public init(interval: Int = 1) { self.interval = max(interval, 1) }

    public func start(emit: @escaping @Sendable ([SignalSample]) -> Void) throws {
        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        guard openpty(&masterFD, &slaveFD, nil, nil, nil) == 0 else {
            throw SourceError.failed("openpty: \(String(cString: strerror(errno)))")
        }
        // Both ends are owned straight away, so they are closed if starting the child throws.
        let master = FileHandle(fileDescriptor: masterFD, closeOnDealloc: true)
        let slave = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: true)
        let child = try GuardedChild(
            executable: "/usr/bin/nettop",
            arguments: ["-P", "-d", "-L", "0", "-s", String(interval), "-J", "bytes_in,bytes_out", "-x"],
            output: slave)
        try? slave.close() // the child holds its own copy

        let state = ReaderState(interval: Double(interval))
        master.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let samples = state.consume(data)
            if !samples.isEmpty { emit(samples) }
        }
        lock.withLock {
            self.child = child
            self.master = master
        }
    }

    public func stop() {
        lock.withLock {
            master?.readabilityHandler = nil
            child?.stop()
            child = nil
            master = nil
        }
    }
}

/// A child process that cannot outlive this one.
///
/// `Process.terminate()` only runs if we get to call it. If the app crashes, is force-quit or
/// is stopped in the debugger, the child is reparented to launchd and keeps running. A child
/// whose controlling terminal was the pty would get SIGHUP instead, but setting that up needs
/// `TIOCSCTTY` between fork and exec, which `posix_spawn` can't do.
///
/// So the child runs under a small `/bin/sh` watchdog whose stdin is a pipe that only this
/// process writes to. The kernel closes our end however we exit, the watchdog's `read` then
/// sees EOF, and it kills the child. `stop()` does the same thing on purpose.
///
/// Closing the lifeline is the *only* way the child is stopped. A signal sent to the shell
/// could arrive before the script has started the watcher, and would then kill the shell
/// alone, orphaning the child. EOF can't be missed: the watcher sees it however late it
/// starts reading.
final class GuardedChild: @unchecked Sendable {
    /// `$@` is the command. In a non-interactive shell a background job's stdin is /dev/null
    /// unless set explicitly, so the watcher is given the lifeline on fd 3. The child is
    /// killed from one place only, and only while it is still running, so a reaped pid that
    /// has since been reused is not signalled.
    static let watchdog = """
        "$@" </dev/null &
        child=$!
        exec 3<&0
        (read -r _ <&3; kill -0 $child 2>/dev/null && kill $child) </dev/null >/dev/null 2>&1 &
        watcher=$!
        wait $child
        kill $watcher 2>/dev/null
        """

    /// How long `stop()` waits for the child and watchdog to exit.
    static let stopTimeout: TimeInterval = 2

    private let process = Process()
    private let lifeline = Pipe()

    /// Starts `executable` with stdout and stderr on `output`.
    init(executable: String, arguments: [String], output: FileHandle) throws {
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", Self.watchdog, "guarded", executable] + arguments
        process.standardOutput = output
        process.standardError = output
        process.standardInput = lifeline
        try process.run()
        try? lifeline.fileHandleForReading.close() // only the watchdog may hold the read end
    }

    /// The watchdog shell's pid.
    var processIdentifier: Int32 { process.processIdentifier }

    /// Kills the child and its watchdog, and waits (up to `stopTimeout`) for them to exit, so
    /// a quick stop and restart never has two children running. The watchdog exits as soon
    /// as the child does; a child that ignores SIGTERM would outlast the wait.
    func stop() {
        releaseLifeline()
        let deadline = Date().addingTimeInterval(Self.stopTimeout)
        while process.isRunning, Date() < deadline { usleep(10_000) }
    }

    /// Closes our end of the lifeline, which is what the kernel does when this process dies.
    func releaseLifeline() {
        try? lifeline.fileHandleForWriting.close()
    }
}

/// Line assembly + parsing, confined to the FileHandle's reader callback.
private final class ReaderState: @unchecked Sendable {
    private var buffer = Data()
    private var parser = NettopParser()
    private var known: Set<String> = []
    private let interval: Double

    init(interval: Double) { self.interval = interval }

    func consume(_ data: Data) -> [SignalSample] {
        buffer.append(data)
        var out: [SignalSample] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let line = String(data: lineData, encoding: .utf8),
                  let snap = parser.feed(line: line) else { continue }
            out.append(.stream("net.total.bytesPerSec", snap.total / interval))
            for (app, bytes) in snap.bytesByApp {
                out.append(.stream("net.app.bytesPerSec", key: app, bytes / interval))
            }
            // Zero out apps that went silent so they can re-activate later.
            for gone in known.subtracting(snap.bytesByApp.keys) {
                out.append(.stream("net.app.bytesPerSec", key: gone, 0))
            }
            known = Set(snap.bytesByApp.keys)
        }
        return out
    }
}

public enum SourceError: Error, CustomStringConvertible {
    case failed(String)
    public var description: String {
        switch self { case .failed(let s): s }
    }
}
