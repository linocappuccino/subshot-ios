import Foundation

/// 2026-12-03 (Lino: «ja das muss IMMER live sein!!») — turns a burst of Pusher «changed» pings into ONE silent
/// reload, the same way the web does (300 ms debounce, then refetch). A save often sends several pings at once
/// (scene channel + project channel, several rows); the reload starts 300 ms after the LAST one. If a ping arrives
/// while a reload is running, exactly one more reload follows it, so the final state is never missed.
@MainActor
final class LiveReloadCoalescer {
    private let debounce: Duration
    private let action: @MainActor () async -> Void
    private var waiting: Task<Void, Never>?
    private var running = false
    private var pending = false
    /// number of reloads actually started (tests / logging)
    private(set) var reloads = 0

    init(debounce: Duration = .milliseconds(300), action: @escaping @MainActor () async -> Void) {
        self.debounce = debounce
        self.action = action
    }

    func trigger() {
        if running {
            pending = true
            return
        }
        waiting?.cancel()
        waiting = Task { [weak self, debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            await self?.run()
        }
    }

    /// reload right away (foreground return, reconnect) — no debounce
    func now() {
        waiting?.cancel()
        if running {
            pending = true
            return
        }
        Task { [weak self] in await self?.run() }
    }

    func cancel() {
        waiting?.cancel()
        waiting = nil
        pending = false
    }

    private func run() async {
        running = true
        repeat {
            pending = false
            reloads += 1
            await action()
        } while pending
        running = false
    }
}
