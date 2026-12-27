import AppKit
import os
import Testing
@testable import LumaApp

struct HandoffRecoveryTests {
    @MainActor @Test func recoveryIsOptIn() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ClipboardSettings(defaults: defaults)
        let delegate = LumaAppDelegate(clipboardSettings: settings)
        func visible() -> Bool {
            delegate.makeMenu().items.contains { $0.action == NSSelectorFromString("recoverHandoff") }
        }
        #expect(!visible())
        settings.recovery = true
        #expect(visible())
        #expect(ClipboardSettings(defaults: defaults).recovery)
        settings.recovery = false
        #expect(!visible())
    }

    @Test func simulatedRestart() async throws {
        typealias Agent = HandoffRecovery.Agent
        let old = Agent(pid: 100, seconds: 1, microseconds: 0)
        let replacement = Agent(pid: 101, seconds: 2, microseconds: 0)
        let reused = Agent(pid: 100, seconds: 2, microseconds: 0)
        func check(_ sequence: [Agent?], _ expected: HandoffRecovery.Outcome,
                   allowed: Bool = true, signalled: [pid_t] = [100]) async throws {
            let remaining = OSAllocatedUnfairLock(initialState: sequence)
            let calls = OSAllocatedUnfairLock(initialState: [pid_t]())
            let recovery = HandoffRecovery(locate: {
                remaining.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] }
            }, terminate: { pid in
                calls.withLock { $0.append(pid) }
                return allowed
            })
            #expect(try await recovery.run(interval: .zero) == expected)
            #expect(calls.withLock { $0 } == signalled)
        }
        try await check([nil], .unavailable, signalled: [])
        try await check([old, reused], .unavailable, signalled: [])
        try await check([old], .denied, allowed: false)
        try await check([old, old, nil, replacement], .restarted)
        try await check([old, old, nil], .waiting)
        try await check([old], .timeout)
    }
}
