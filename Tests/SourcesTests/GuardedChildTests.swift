import Darwin
import Foundation
import Testing
@testable import Sources

@Suite(.serialized) struct GuardedChildTests {
    /// The guarded command's pid: the watchdog shell's child that runs `sleep`.
    private func guardedPid(of watchdog: Int32) throws -> Int32? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-P", String(watchdog), "-x", "sleep"]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        p.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return text.split(separator: "\n").first.flatMap { Int32($0) }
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

    private func start() throws -> (GuardedChild, Int32) {
        let child = try GuardedChild(executable: "/bin/sleep", arguments: ["60"], output: .nullDevice)
        var pid: Int32?
        _ = try eventually { pid = try guardedPid(of: child.processIdentifier); return pid != nil }
        return (child, try #require(pid))
    }

    @Test func stopKillsTheChild() throws {
        let (child, pid) = try start()
        #expect(alive(pid))
        child.stop()
        #expect(eventually { !alive(pid) })
    }

    @Test func childDiesWhenTheParentGoesAway() throws {
        let (child, pid) = try start()
        // What the kernel does to our end of the lifeline on a crash or `kill -9`.
        child.releaseLifeline()
        #expect(eventually { !alive(pid) })
        #expect(eventually { !alive(child.processIdentifier) })
    }

    @Test func watchdogExitsWhenTheChildDoes() throws {
        let (child, pid) = try start()
        kill(pid, SIGKILL)
        #expect(eventually { !alive(child.processIdentifier) })
        child.stop()
    }
}
