import SwiftUI
import WebKit

// 2026-10-12 — the idea board in the app (Lino chose "Web-Board eingebettet"): the real web idea
// window (board, moodboard, GIFs, scenes with Drehorte, Fassungen, feedback, live collaboration) in a
// WKWebView, full screen. Replaces the old text editor (IdeaEditSheet), whose plain text no longer
// matched the board on the web.
//
// 2026-10-13, Lino: "ist es möglich, dass die app das board schneller lädt?" — one web view for the
// whole app (BoardWebPool), warmed up in the background (app.subshot.ch/embed/warm: Clerk + the idea
// window's code) while the ideas grid is visible; opening a board then only loads its data. Signed in
// already → straight to /embed/idea/{project}/{idea}; only when the web session is missing does the
// app fetch a one-time Clerk ticket (POST /me/web-ticket) and go through /embed/auth. After closing,
// the view goes back to the tiny warm page so the board's memory is freed.
//
// 2026-10-13, Lino: "herumgezoomed und jetzt wurde der bildschirm schwarz" — iOS killed the web
// content process (memory): reload automatically, after repeated crashes offer reload/close; a
// native ✕ is always reachable.

extension APIClient {
    struct WebTicket: Decodable { let ticket: String; let clerk_user_id: String }

    func webTicket() async throws -> WebTicket {
        let req = try await authorizedRequest("me/web-ticket", method: "POST")
        return try await send(req)
    }
}

/// the app's single board web view (warm, reused)
@MainActor
final class BoardWebPool: NSObject, WKScriptMessageHandler, WKNavigationDelegate, UIScrollViewDelegate {
    static let shared = BoardWebPool()
    static let base = URL(string: "https://app.subshot.ch")!
    static let host = "app.subshot.ch"
    private static let warmURL = base.appendingPathComponent("embed/warm")

    /// nil = not known yet
    private(set) var signedIn: Bool?
    private var inUse = false

    // the board screen currently using the view
    var onMessage: (([String: Any]) -> Void)?
    var onCrash: (() -> Void)?
    var onIdeaReached: (() -> Void)?
    var onNeedsSignIn: (() -> Void)?

    lazy var webView: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(self, name: "subshot")
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self
        web.isOpaque = false
        web.backgroundColor = UIColor(red: 0x16 / 255, green: 0x16 / 255, blue: 0x16 / 255, alpha: 1)
        web.scrollView.backgroundColor = web.backgroundColor
        // the page itself must never move (iOS scrolled it up when a text field got focus, so the
        // idea header disappeared) — the board pans/zooms on its own
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.isScrollEnabled = false
        web.scrollView.delegate = self
        web.allowsBackForwardNavigationGestures = false
        urlObservation = web.observe(\.url, options: [.new]) { [weak self] view, _ in
            let path = view.url?.path ?? ""
            Task { @MainActor in self?.urlChanged(path) }
        }
        return web
    }()
    private var urlObservation: NSKeyValueObservation?

    /// load the warm page in the background (no-op while a board is open or already warm)
    func prewarm() {
        guard !inUse else { return }
        if webView.url?.path.hasPrefix("/embed/warm") == true { return }
        webView.load(URLRequest(url: Self.warmURL))
    }

    func open(_ url: URL) {
        BoardNavLog.write("open signedIn=\(String(describing: signedIn)) \(BoardNavLog.clean(url))")
        BoardNavLog.cookieNames(webView)
        inUse = true
        webView.load(URLRequest(url: url))
    }

    /// the board was closed — free its memory, stay warm
    func release() {
        BoardNavLog.write("release")
        #if DEBUG
        probeTimer?.invalidate(); probeTimer = nil; probeTapDone = false
        #endif
        inUse = false
        onMessage = nil; onCrash = nil; onIdeaReached = nil; onNeedsSignIn = nil
        webView.load(URLRequest(url: Self.warmURL))
    }

    private func urlChanged(_ path: String) {
        if path.hasPrefix("/embed/idea") {
            signedIn = true
            // the auth page redirects client-side, so no didFinish for this URL — give it a moment
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.onIdeaReached?() }
        }
    }

    // MARK: WKScriptMessageHandler

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        // 2026-11-24 (audit #3) — only the board page itself (main frame on app.subshot.ch) may talk to the app
        guard BoardWebPolicy.acceptsMessage(isMainFrame: message.frameInfo.isMainFrame, host: message.frameInfo.securityOrigin.host) else { return }
        guard let body = message.body as? [String: Any] else { return }
        if body["type"] as? String == "warm" { signedIn = body["signedIn"] as? Bool; BoardNavLog.write("warm signedIn=\(String(describing: signedIn))") }
        if body["type"] as? String == "ready" { BoardNavLog.write("ready") ; startProbe() }
        onMessage?(body)
    }

    // MARK: WKNavigationDelegate

    // MARK: DEBUG probe for the UI-test proof (launch argument -UITestBoardProbe YES)

    #if DEBUG
    private var probeTimer: Timer?
    private var probeTapDone = false
    private var probeReadyAt: Date?
    #endif

    /// every 2 s: JS round trip (how blocked the page is, e.g. while zooming) + element counts; 20 s after
    /// «ready» one tap on the first video (pointer events like a finger) → must create exactly one player
    func startProbe() {
        #if DEBUG
        guard UserDefaults.standard.bool(forKey: "UITestBoardProbe"), probeTimer == nil else { return }
        probeReadyAt = Date()
        let metrics = "(function(){return [document.querySelectorAll('video').length, document.querySelectorAll('img[data-video-still]').length, document.querySelectorAll('img').length, document.querySelectorAll('[data-gif-still]').length].join(',')})()"
        probeTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.inUse else { return }
                let t0 = Date()
                self.webView.evaluateJavaScript(metrics) { result, _ in
                    let ms = Int(Date().timeIntervalSince(t0) * 1000)
                    let v = (result as? String) ?? "?"
                    BoardNavLog.write("ping ms=\(ms) videos,stills,imgs,gifstills=\(v)")
                }
                if !self.probeTapDone, let r = self.probeReadyAt, Date().timeIntervalSince(r) > 20 {
                    self.probeTapDone = true
                    let tap = """
                    (function(){var t=document.querySelector('[data-video-toggle]'); if(!t) return 'no-toggle';
                    var r=t.getBoundingClientRect(), x=r.left+r.width/2, y=r.top+r.height/2, o={bubbles:true,cancelable:true,clientX:x,clientY:y,pointerId:1,pointerType:'touch',isPrimary:true};
                    t.dispatchEvent(new PointerEvent('pointerdown',o)); t.dispatchEvent(new PointerEvent('pointerup',o)); t.dispatchEvent(new MouseEvent('click',o));
                    return 'tapped';})()
                    """
                    self.webView.evaluateJavaScript(tap) { result, _ in
                        BoardNavLog.write("videotap \((result as? String) ?? "?")")
                    }
                }
            }
        }
        #endif
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        BoardNavLog.write("TERMINATED inUse=\(inUse)")
        if inUse { onCrash?() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        BoardNavLog.write("didFinish \(BoardNavLog.clean(webView.url))")
        if webView.url?.path.hasPrefix("/embed/idea") == true { onIdeaReached?() }
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        BoardNavLog.write("serverRedirect → \(BoardNavLog.clean(webView.url))")
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let target = action.request.url else { return decisionHandler(.allow) }
        BoardNavLog.write("decidePolicyFor main=\(action.targetFrame?.isMainFrame ?? false) type=\(action.navigationType.rawValue) \(BoardNavLog.clean(target))")
        // the board needs a web session → let the screen fetch a ticket instead of showing a login form
        // 2026-11-18 — also Clerk's account portal (accounts.subshot.ch/sign-in), not only app.subshot.ch/sign-in:
        // missing it left the Clerk login page (behind a Cloudflare check) in the board view
        if let host = target.host, host == "subshot.ch" || host.hasSuffix(".subshot.ch"), target.path.hasPrefix("/sign-in") {
            signedIn = false
            if inUse { onNeedsSignIn?() }
            return decisionHandler(.cancel)
        }
        // links that leave the app (Google Maps, inspiration sites, downloads …) open in Safari
        if action.navigationType == .linkActivated || action.targetFrame == nil, target.host != Self.host {
            if BoardWebPolicy.isExternalOpenable(target) { UIApplication.shared.open(target) }
            return decisionHandler(.cancel)
        }
        // 2026-11-24 (audit #2) — the board PAGE (main frame) only ever shows Subshot / Clerk / R2; a redirect or
        // script navigation anywhere else goes to Safari instead. Embedded iframes (videos, previews) stay as they are.
        if action.targetFrame?.isMainFrame == true, !BoardWebPolicy.isAllowedPage(target) {
            if BoardWebPolicy.isExternalOpenable(target) { UIApplication.shared.open(target) }
            return decisionHandler(.cancel)
        }
        decisionHandler(.allow)
    }

    // MARK: UIScrollViewDelegate

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if scrollView.contentOffset != .zero { scrollView.contentOffset = .zero }
    }

    /// no pinch-zoom of the whole page (the board has its own zoom)
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { nil }
}

/// hosts the pooled web view
private struct PooledBoardWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let host = UIView()
        host.backgroundColor = .clear
        let web = BoardWebPool.shared.webView
        web.removeFromSuperview()
        web.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(web)
        NSLayoutConstraint.activate([
            web.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            web.topAnchor.constraint(equalTo: host.topAnchor),
            web.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        return host
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

struct IdeaBoardScreen: View {
    let idea: Idea
    @ObservedObject var viewModel: ShotListViewModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var language = AppLanguage.shared
    @State private var failed = false
    @State private var loading = true
    @State private var crashed = false
    @State private var usedTicket = false
    /// the page said «ready» — from then on its own × (top left of the idea header) closes the board
    @State private var webReady = false
    /// 2026-11-01 (out of memory on big boards): after the first crash the board reloads in
    /// «Speichersparmodus» (?lite=1 — only the small R2 image versions) instead of trying the same thing 3×
    /// 2026-11-18 (Lino: «jedes board muss IMMER öffnen bar sein») — the board always opens with media as stills
    /// (?media=still: still image + play, exactly one <video> after a tap, GIFs as stills — measured in WebKit:
    /// <video> elements made every zoom step ≈6× slower). If iOS still ends the web process, one step lighter
    /// instead of the message; the message only if even the media-free step is too much:
    ///   0 ?media=still
    ///   1 ?lite=1&media=still   — also only the small R2 image versions
    ///   2 ?lite=1&media=off     — media as placeholders, text / structure only
    @State private var level = 0
    private static let maxLevel = 2

    private var levelQuery: [URLQueryItem] {
        var q: [URLQueryItem] = []
        if level >= 1 { q.append(URLQueryItem(name: "lite", value: "1")) }
        q.append(URLQueryItem(name: "media", value: level >= 2 ? "off" : "still"))
        return q
    }

    private var ideaPath: String {
        let q = levelQuery.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
        return "/embed/idea/\(viewModel.projectId)/\(idea.id)" + (q.isEmpty ? "" : "?" + q)
    }

    var body: some View {
        ZStack {
            Color(red: 0x16 / 255, green: 0x16 / 255, blue: 0x16 / 255).ignoresSafeArea()
            PooledBoardWebView()
                .ignoresSafeArea(edges: .bottom)
                .opacity(crashed || failed ? 0 : 1)
            if crashed {
                VStack(spacing: 14) {
                    Text(language.t("ideaBoard.crashed")).multilineTextAlignment(.center).foregroundStyle(.secondary)
                    Button(language.t("ideaBoard.reload")) {
                        crashed = false
                        loading = true
                        openBoard()
                    }
                    .buttonStyle(.borderedProminent)
                    Button(language.t("planning.close")) { dismiss() }
                }
                .padding(32)
            } else if failed {
                VStack(spacing: 12) {
                    Text(language.t("ideaBoard.loadFailed")).foregroundStyle(.secondary)
                    Button(language.t("planning.close")) { dismiss() }
                }
            } else if loading {
                ProgressView().tint(.white)
            }
        }
        .overlay(alignment: .topLeading) {
            // 2026-11-29 (Lino: the native × sat bottom left on top of the board's undo button) — top left, where the
            // page's own × sits once it is there. Shown only while the page is not ready (loading, hung, blank,
            // crashed, failed), so it is always reachable without covering any board control; after «ready» the
            // page's × does the same thing (tellApp close → dismiss).
            if !webReady || crashed || failed {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .padding(.leading, 10)
                .padding(.top, 10)
                .accessibilityIdentifier("ideaBoard.nativeClose")
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { start() }
        // safety net: never leave the spinner over a working board
        .task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            loading = false
        }
        .onDisappear {
            BoardWebPool.shared.release()
            // approval / scenes / title may have changed on the board
            Task { await viewModel.load(resetGeneration: false, includeSecondary: true) }
        }
    }

    private func start() {
        let pool = BoardWebPool.shared
        pool.onMessage = { message in
            switch message["type"] as? String {
            case "close", "deleted": dismiss()
            case "ready": loading = false; webReady = true
            default: break
            }
        }
        pool.onIdeaReached = { loading = false; BoardNavLog.write("ideaReached"); BoardWebPool.shared.startProbe() }
        pool.onCrash = { handleCrash() }
        pool.onNeedsSignIn = { Task { await signInWithTicket() } }
        if pool.signedIn == false {
            Task { await signInWithTicket() }
        } else {
            openBoard()
        }
    }

    /// straight to the board (the web session is there, or we find out via a /sign-in redirect)
    private func openBoard() {
        webReady = false
        var c = URLComponents(url: BoardWebPool.base.appendingPathComponent("embed/idea/\(viewModel.projectId)/\(idea.id)"), resolvingAgainstBaseURL: false)
        if !levelQuery.isEmpty { c?.queryItems = levelQuery }
        if let url = c?.url { BoardWebPool.shared.open(url) } else { failed = true }
    }

    private func signInWithTicket() async {
        guard !usedTicket else { failed = true; return }
        usedTicket = true
        do {
            let t = try await APIClient.shared.webTicket()
            var c = URLComponents(url: BoardWebPool.base.appendingPathComponent("embed/auth"), resolvingAgainstBaseURL: false)
            c?.queryItems = [
                URLQueryItem(name: "ticket", value: t.ticket),
                URLQueryItem(name: "uid", value: t.clerk_user_id),
                URLQueryItem(name: "next", value: ideaPath),
            ]
            if let url = c?.url { BoardWebPool.shared.open(url) } else { failed = true }
        } catch {
            failed = true
        }
    }

    private func handleCrash() {
        // one step lighter per crash; the message only after the lightest step (no media) crashed too
        if level < Self.maxLevel {
            level += 1
            print("board: web process ended, reloading at level \(level)")
            loading = true
            openBoard()
        } else {
            crashed = true
        }
    }

}


/// 2026-11-18 (board memory / sign-in path) — DEBUG-only navigation log of the board web view, written to
/// Documents/boardnav.log so the UI-test workflow can read it from the simulator. Query values are removed
/// (tickets!), cookie VALUES are never logged — only names and domains.
enum BoardNavLog {
    nonisolated static func clean(_ url: URL?) -> String {
        guard let url, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "nil" }
        c.queryItems = c.queryItems?.map { URLQueryItem(name: $0.name, value: $0.name == "next" ? $0.value : "…") }
        return c.string ?? "?"
    }

    nonisolated static func write(_ line: String) {
        #if DEBUG
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent("boardnav.log")
        let text = "\(Int(Date().timeIntervalSince1970)) \(line)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(Data(text.utf8)); try? h.close()
        } else {
            try? Data(text.utf8).write(to: url)
        }
        #endif
    }

    @MainActor static func cookieNames(_ web: WKWebView) {
        #if DEBUG
        web.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
            let names = cookies.filter { $0.domain.contains("subshot") }.map { "\($0.domain):\($0.name)" }.sorted()
            write("cookies \(names.isEmpty ? "none" : names.joined(separator: " "))")
        }
        #endif
    }
}
