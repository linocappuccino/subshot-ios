import XCTest
@testable import Subshot

/// 2026-12-03 — live proof against the real API + Pusher, only when the CI job hands over a test setup (otherwise
/// skipped): the app's own RealtimeClient subscribes to `project-<id>` like the shot list does, a GUEST ticks a
/// dialogue line and sets «Tick off» on a scene through the shot-list link, and we measure
///   ping_ms  — guest request sent → «changed» arrives in the app's client
///   state_ms — guest request sent → the app's live reload (LiveReloadCoalescer, 300 ms debounce like the shot list)
///              has fetched the new state and it is correct
/// Everything is set back afterwards (same measurements). Test account + its own temporary section only.
/// Env (via TEST_RUNNER_…): LIVE_PROJECT, LIVE_SHARE, LIVE_SCENE, LIVE_DIALOGUE.
@MainActor
final class LiveGuestTicksIntegrationTests: XCTestCase {
    private let api = URL(string: "https://subshot.ch")!

    private struct Preview: Decodable {
        struct Dialogue: Decodable { let id: String; let done: Bool }
        struct Scene: Decodable { let id: String; let completed: Bool; let not_shot: Bool?; let dialogues: [Dialogue]? }
        let scenes: [Scene]
    }

    private func post(_ path: String, _ body: [String: Any]) async throws -> Int {
        var r = URLRequest(url: api.appendingPathComponent(path))
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, resp) = try await URLSession.shared.data(for: r)
        return (resp as? HTTPURLResponse)?.statusCode ?? 0
    }

    private func preview(_ share: String) async throws -> Preview {
        var r = URLRequest(url: api.appendingPathComponent("share/\(share)/scenes-preview"))
        r.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let (data, _) = try await URLSession.shared.data(for: r)
        return try JSONDecoder().decode(Preview.self, from: data)
    }

    func testGuestTicksArriveLive() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let project = env["LIVE_PROJECT"], let share = env["LIVE_SHARE"], let sceneId = env["LIVE_SCENE"],
              let dialogueId = env["LIVE_DIALOGUE"], !share.isEmpty else {
            throw XCTSkip("no live setup (CI job live-guest-ticks only)")
        }
        let channel = "project-\(project)"
        var pings: [ContinuousClock.Instant] = []
        let token = RealtimeClient.shared.subscribe(channel) { pings.append(.now) }
        defer { RealtimeClient.shared.unsubscribe(channel, token: token) }
        try await Task.sleep(for: .seconds(4)) // socket + subscription up

        var results: [[String: Any]] = []
        func step(_ name: String, _ path: String, _ body: [String: Any], check: @escaping (Preview) -> Bool) async throws {
            pings.removeAll()
            var stateAt: ContinuousClock.Instant?
            var reloadOk = false
            let reload = LiveReloadCoalescer { [weak self] in
                guard let self, let p = try? await self.preview(share) else { return }
                if check(p) { reloadOk = true; stateAt = .now }
            }
            let token2 = RealtimeClient.shared.subscribe(channel) { reload.trigger() }
            defer { RealtimeClient.shared.unsubscribe(channel, token: token2) }
            let t0 = ContinuousClock.now
            let status = try await post(path, body)
            XCTAssertEqual(status, 200, name)
            let deadline = t0 + .seconds(10)
            while (pings.isEmpty || stateAt == nil) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let ping = pings.first.map { Int(($0 - t0) / .milliseconds(1)) }
            let state = stateAt.map { Int(($0 - t0) / .milliseconds(1)) }
            XCTAssertNotNil(ping, "\(name): no live ping")
            XCTAssertTrue(reloadOk, "\(name): state not correct after the live reload")
            results.append(["step": name, "http": status, "ping_ms": ping ?? -1, "state_ms": state ?? -1])
            try await Task.sleep(for: .milliseconds(700)) // let the reload of this step settle
        }

        try await step("dialogue done", "share/\(share)/dialogues/\(dialogueId)/done", ["done": true]) { p in
            p.scenes.first { $0.id == sceneId }?.dialogues?.first { $0.id == dialogueId }?.done == true
        }
        try await step("scene tick off", "share/\(share)/scenes/\(sceneId)/status", ["completed": true]) { p in
            p.scenes.first { $0.id == sceneId }?.completed == true
        }
        try await step("scene cancel", "share/\(share)/scenes/\(sceneId)/status", ["not_shot": true]) { p in
            p.scenes.first { $0.id == sceneId }?.not_shot == true
        }
        // set back
        try await step("reset scene", "share/\(share)/scenes/\(sceneId)/status", ["not_shot": false]) { p in
            let s = p.scenes.first { $0.id == sceneId }
            return s?.completed == false && s?.not_shot == false
        }
        try await step("reset dialogue", "share/\(share)/dialogues/\(dialogueId)/done", ["done": false]) { p in
            p.scenes.first { $0.id == sceneId }?.dialogues?.first { $0.id == dialogueId }?.done == false
        }
        let json = try JSONSerialization.data(withJSONObject: results)
        print("LIVE_RESULT " + (String(data: json, encoding: .utf8) ?? ""))
        // the simulator shares the Mac's file system: the CI job reads the measurements from here
        if let out = ProcessInfo.processInfo.environment["LIVE_OUT"], !out.isEmpty {
            try json.write(to: URL(fileURLWithPath: out))
        }
    }
}
