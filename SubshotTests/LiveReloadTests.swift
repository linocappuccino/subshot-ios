import XCTest
@testable import Subshot

/// 2026-12-03 — live shot list: a burst of Pusher pings becomes ONE reload; a ping during a reload gets exactly
/// one follow-up reload (the final state is never missed).
@MainActor
final class LiveReloadTests: XCTestCase {
    func testBurstBecomesOneReload() async throws {
        var calls = 0
        let c = LiveReloadCoalescer(debounce: .milliseconds(100)) { calls += 1 }
        for _ in 0..<5 {
            c.trigger()
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(c.reloads, 1)
    }

    func testPingDuringReloadGetsOneFollowUp() async throws {
        var calls = 0
        var c: LiveReloadCoalescer!
        c = LiveReloadCoalescer(debounce: .milliseconds(20)) {
            calls += 1
            try? await Task.sleep(for: .milliseconds(150))
        }
        c.trigger()
        try await Task.sleep(for: .milliseconds(60)) // first reload is running now
        c.trigger()
        c.trigger()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(calls, 2)
    }

    func testNowSkipsTheDebounce() async throws {
        var calledAt: ContinuousClock.Instant?
        let start = ContinuousClock.now
        let c = LiveReloadCoalescer(debounce: .seconds(5)) { calledAt = .now }
        c.now()
        try await Task.sleep(for: .milliseconds(200))
        let at = try XCTUnwrap(calledAt)
        XCTAssertLessThan(at - start, .milliseconds(200))
    }

    func testCancelDropsAWaitingReload() async throws {
        var calls = 0
        let c = LiveReloadCoalescer(debounce: .milliseconds(100)) { calls += 1 }
        c.trigger()
        c.cancel()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(calls, 0)
    }

    func testShotListChannelIsTheProjectChannel() {
        XCTAssertEqual(ShotListViewModel(projectId: "abc").liveChannel, "project-abc")
    }
}
