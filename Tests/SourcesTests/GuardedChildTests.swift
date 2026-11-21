import Darwin
import Foundation
import Testing
@testable import Sources

@Suite(.serialized) struct GuardedChildTests {
    /// Pids of processes whose command line matches `pattern`.
    private func pids(matching pattern: String, parent: Int32? = nil) throws -> [Int32] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = (parent.map { ["-P", String($0)] } ?? []) + ["-f", pattern]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        p.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return text.split(separator: "\n").compactMap { Int32($0) }
    }

    private func alive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    /// Polls for up to `seconds` until `condition` holds.
    private func eventually(_ seconds: Double = 3, _ condition: () throws -> Bool) rethrows -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if try condition() { return true }
            usleep(50_000)
        }
        return try condition()
    }

    /// A `sleep` with a duration no other process will have, so it can be found by pgrep.
    private func uniqueSleep() -> String { "^/bin/sleep 600.\(UInt32.random(in: 1...UInt32.max))$" }

    /// Starts a guarded `sleep`, returning it and the sleep's pid.
    private func start() throws -> (GuardedChild, Int32) {
        let pattern = uniqueSleep()
        let duration = String(pattern.dropFirst("^/bin/sleep ".count).dropLast())
        let child = try GuardedChild(executable: "/bin/sleep", arguments: [duration], output: .nullDevice)
        var pid: Int32?
        _ = try eventually { pid = try pids(matching: pattern, parent: child.processIdentifier).first; return pid != nil }
        guard let pid else {
            child.stop()
            throw SourceError.failed("guarded sleep never started")
        }
        return (child, pid)
    }

    @Test func stopKillsTheChild() throws {
        let (child, pid) = try start()
        defer { child.stop(); kill(pid, SIGKILL) }
        #expect(alive(pid))
        child.stop()
        // stop() waits, so the child is gone as soon as it returns.
        #expect(!alive(pid))
        #expect(!alive(child.processIdentifier))
    }

    @Test func childDiesWhenTheParentGoesAway() throws {
        let (child, pid) = try start()
        defer { child.stop(); kill(pid, SIGKILL) }
        // What the kernel does to our end of the lifeline on a crash or `kill -9`.
        child.releaseLifeline()
        #expect(eventually { !alive(pid) })
        #expect(eventually { !alive(child.processIdentifier) })
    }

    @Test func watchdogExitsWhenTheChildDoes() throws {
        let (child, pid) = try start()
        defer { child.stop() }
        kill(pid, SIGKILL)
        #expect(eventually { !alive(child.processIdentifier) })
    }

    @Test func stopRightAfterStartLeavesNothingBehind() throws {
        let pattern = uniqueSleep()
        let duration = String(pattern.dropFirst("^/bin/sleep ".count).dropLast())
        for _ in 0..<30 {
            let child = try GuardedChild(executable: "/bin/sleep", arguments: [duration], output: .nullDevice)
            child.stop()
        }
        // Give any orphan time to show up, then check none survived.
        usleep(300_000)
        let orphans = try pids(matching: pattern)
        for pid in orphans { kill(pid, SIGKILL) }
        #expect(orphans.isEmpty)
    }
}
