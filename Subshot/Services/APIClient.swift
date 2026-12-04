import Foundation
import ImageIO
#if canImport(UIKit)
import UIKit
#endif

enum APIError: Error, LocalizedError {
    case notAuthenticated
    case server(status: Int, message: String)
    case decoding(Error)
    case network(Error)

    var errorDescription: String? {
        switch self {
        case .notAuthenticated: return "Nicht angemeldet."
        case .server(let status, let message):
            // 2026-09-08 (iOS parity pass) — `message` used to be shown
            // completely raw (the literal response body, e.g.
            // `{"detail":"Speicherlimit erreicht..."}`), unlike the web
            // app's lib/api.ts which always parses FastAPI's default
            // `{"detail": "..."}` error shape into just the human-readable
            // text. Every backend error (including the new storage-tier
            // 413 from _require_storage_within_tier) would otherwise show
            // as garbled JSON here. Falls back to the old raw format for a
            // genuinely non-JSON body (e.g. a plain-text 502 from a proxy),
            // same fallback web's own parsing has.
            // 2026-11-01 (web parity): a full storage gets its own clear message instead of the raw detail
            if status == 413, let data = message.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               json["error"] as? String == "storage_limit_reached" {
                if json["scope"] as? String == "trial" {
                    return "Speicher voll. In der Testphase sind 1 GB inklusive. Erstelle ein Team, um mehr Speicher zu bekommen."
                }
                let gb = { (v: Any?) -> String in
                    let bytes = (v as? NSNumber)?.doubleValue ?? 0
                    return String(format: "%.1f", bytes / 1_073_741_824)
                }
                let used = gb(json["used_bytes"]), limit = gb(json["limit_bytes"])
                return "Speicher voll (\(used) von \(limit) GB). Dein Team-Besitzer kann den Speicher unter Team erweitern."
            }
            if let data = message.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let detail = json["detail"] as? String {
                return detail
            }
            return "Serverfehler (\(status)): \(message)"
        case .decoding: return "Antwort konnte nicht gelesen werden."
        case .network(let e): return "Verbindungsfehler: \(e.localizedDescription)"
        }
    }

    /// A request cancelled mid-flight (e.g. pull-to-refresh released while
    /// the previous load was still running, or the view disappearing) isn't
    /// a real failure — it's expected, benign, and shouldn't ever reach the
    /// user as "Fehler: Verbindungsfehler: cancelled" (2026-07-13, Lino).
    /// Callers that show `errorMessage` from a `.refreshable`/load path
    /// should check this before doing so.
    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case .network(let inner) = error as? APIError, (inner as? URLError)?.code == .cancelled { return true }
        return (error as? URLError)?.code == .cancelled
    }
}

/// Thin async/await wrapper around the Subshot backend. Every call attaches the
/// current Clerk session token as a Bearer header via `tokenProvider` — injected
/// rather than imported directly so this file has no hard Clerk SDK dependency.
final class APIClient {
    static let shared = APIClient()

    // subshot.ch, live since 2026-07-08 (nginx + certbot on the same server
    // as subli.ch, proxying straight to the backend on :8010 — no more
    // /subshot-test/ path prefix now that it has its own domain).
    var baseURL = URL(string: "https://subshot.ch")!

    /// Set by the app at launch to `{ try await Clerk.shared.session?.getToken() }`.
    var tokenProvider: (() async throws -> String?)?
    /// Same, but always a NEW token from Clerk (skipCache) — used once after a 401 (see `performAuthorized`).
    var freshTokenProvider: (() async throws -> String?)?

    let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601WithFractionalSeconds
        return d
    }()
    let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    func authorizedRequest(_ path: String, method: String = "GET") async throws -> URLRequest {
        guard let token = try await tokenProvider?(), !token.isEmpty else {
            throw APIError.notAuthenticated
        }
        // Some paths come from the backend already prefixed with "/" (e.g.
        // shot.imageUrl); strip it so appendingPathComponent never double-slashes.
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        // Split off any query string ourselves — appendingPathComponent
        // percent-encodes "?"/"=" as literal path characters instead of
        // treating them as a query string, which 404s every call site that
        // passes one (found via /projects?folder_id=... always 404ing: the
        // folder move itself succeeded server-side, the project just never
        // showed up because listing its new folder's contents always failed
        // — same root cause silently broke /me/notifications?unread_only=
        // too, from the very first version of this client).
        let pathOnly: String
        let query: String?
        if let qIndex = cleanPath.firstIndex(of: "?") {
            pathOnly = String(cleanPath[cleanPath.startIndex..<qIndex])
            query = String(cleanPath[cleanPath.index(after: qIndex)...])
        } else {
            pathOnly = cleanPath
            query = nil
        }
        var components = URLComponents(url: baseURL.appendingPathComponent(pathOnly), resolvingAgainstBaseURL: false)
        if let query {
            components?.percentEncodedQuery = query
        }
        guard let url = components?.url else {
            throw APIError.network(URLError(.badURL))
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        // 2026-07-20, Lino: "es hat noch alte Projekte drin die schon lange
        // gelöscht wurden" — the backend's DB was already confirmed clean
        // (only 2 real projects for his account), so this was iOS's own
        // URLCache serving a stale disk-cached GET response instead of
        // hitting the network — `.useProtocolCachePolicy` (the default)
        // lets URLSession.shared cache and replay API responses on
        // heuristic freshness even with no explicit Cache-Control header
        // from the backend, a well-known URLSession gotcha for JSON APIs.
        // Every request through this app goes through this one function, so
        // bypassing the cache here covers all of them, not just /projects.
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return req
    }

    func send<T: Decodable>(_ req: URLRequest) async throws -> T {
        let (data, response) = try await performAuthorized(req)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.network(URLError(.badServerResponse))
        }
        try await endSessionOn401(http, req)
        guard (200..<300).contains(http.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? ""
            throw APIError.server(status: http.statusCode, message: message)
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw APIError.decoding(error)
        }
    }

    func sendNoContent(_ req: URLRequest) async throws {
        let (data, response) = try await performAuthorized(req)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.network(URLError(.badServerResponse))
        }
        try await endSessionOn401(http, req)
        guard (200..<300).contains(http.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? ""
            throw APIError.server(status: http.statusCode, message: message)
        }
    }

    /// 2026-12-04 (Lino: «werde ausgeloggt, sobald ich das Handy sperre», TestFlight 109) — a 401 is NOT proof that
    /// the session is gone. The API answers 401 for an EXPIRED token too (Clerk tokens live 60 s, auth.py verifies
    /// `exp` without leeway), and a request built just before the phone locks reaches the server only after the
    /// unlock, minutes later, with its old token. Before, that one 401 ran SessionGuard.sessionEnded → Clerk
    /// signOut → the session was really ended (API log 04.12.: 4 × GET /projects/<id> 401 right after 81 s – 7 min
    /// idle, each followed by /auth/kicked and Clerk's session webhook). Now: on a 401 the request is sent once
    /// more with a FRESH token from Clerk. A session that is really revoked (seat taken by another device) already
    /// fails at that fresh token («signed_out» → token provider → sessionEnded) or answers 401 again → sessionEnded.
    func performAuthorized(_ req: URLRequest) async throws -> (Data, URLResponse) {
        let first = try await perform(req)
        guard let http = first.1 as? HTTPURLResponse, http.statusCode == 401,
              req.value(forHTTPHeaderField: "Authorization") != nil,
              let fresh = freshTokenProvider else { return first }
        guard let token = try await fresh(), !token.isEmpty else { throw APIError.notAuthenticated }
        var retry = req
        retry.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try await perform(retry)
    }

    /// 2026-11-16 (seat protection) — a 401 on a request that carried our Bearer token means the
    /// session is gone (revoked: the account signed in on another device) → SessionGuard sends the
    /// app to the sign-in screen; callers get `.notAuthenticated` (no raw 401 in an alert).
    /// Since 2026-12-04 only reached when a fresh token got a 401 as well (see `performAuthorized`).
    private func endSessionOn401(_ http: HTTPURLResponse, _ req: URLRequest) async throws {
        guard http.statusCode == 401, req.value(forHTTPHeaderField: "Authorization") != nil else { return }
        await SessionGuard.shared.sessionEnded(sessionId: nil)
        throw APIError.notAuthenticated
    }

    func perform(_ req: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await URLSession.shared.data(for: req)
        } catch {
            throw APIError.network(error)
        }
    }

    // MARK: - Me

    func me() async throws -> Me {
        let req = try await authorizedRequest("me")
        return try await send(req)
    }

    func knownCollaborators() async throws -> [Member] {
        let req = try await authorizedRequest("me/known-collaborators")
        return try await send(req)
    }

    /// 2026-07-21 — Avatar-Dialog Sprachumschalter, siehe LanguageDialog.swift.
    /// Pro Account statt lokal (UserDefaults) gespeichert, damit Web und iOS
    /// immer dieselbe Sprache zeigen (matcht PATCH /me in main.py).
    func patchMe(language: String) async throws -> Me {
        var req = try await authorizedRequest("me", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let language: String }
        req.httpBody = try encoder.encode(Body(language: language))
        return try await send(req)
    }

    /// 2026-07-28 — NotificationSettingsView.swift's per-email-kind toggles.
    /// Every param optional (nil = don't touch), matching MePatch in
    /// schemas.py — a custom `encode(to:)` (not the default Encodable
    /// synthesis) so an omitted param is left OUT of the JSON body entirely
    /// rather than sent as an explicit `null`, since main.py's patch_me only
    /// updates a field when its Pydantic value `is not None`.
    func patchMe(
        emailNotifyIdeaFeedback: Bool? = nil,
        emailNotifyVideoFeedback: Bool? = nil,
        emailNotifyPostproductionStatus: Bool? = nil
    ) async throws -> Me {
        struct Body: Encodable {
            let emailNotifyIdeaFeedback: Bool?
            let emailNotifyVideoFeedback: Bool?
            let emailNotifyPostproductionStatus: Bool?

            enum CodingKeys: String, CodingKey {
                case emailNotifyIdeaFeedback = "email_notify_idea_feedback"
                case emailNotifyVideoFeedback = "email_notify_video_feedback"
                case emailNotifyPostproductionStatus = "email_notify_postproduction_status"
            }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encodeIfPresent(emailNotifyIdeaFeedback, forKey: .emailNotifyIdeaFeedback)
                try container.encodeIfPresent(emailNotifyVideoFeedback, forKey: .emailNotifyVideoFeedback)
                try container.encodeIfPresent(emailNotifyPostproductionStatus, forKey: .emailNotifyPostproductionStatus)
            }
        }
        var req = try await authorizedRequest("me", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(Body(
            emailNotifyIdeaFeedback: emailNotifyIdeaFeedback,
            emailNotifyVideoFeedback: emailNotifyVideoFeedback,
            emailNotifyPostproductionStatus: emailNotifyPostproductionStatus
        ))
        return try await send(req)
    }

    // MARK: - Projects

    /// nil = root level (folder_id IS NULL on the backend), a folder's id =
    /// that folder's contents.
    func listProjects(folderId: String? = nil) async throws -> [Project] {
        let path = folderId.map { "projects?folder_id=\($0)" } ?? "projects"
        let req = try await authorizedRequest(path)
        return try await send(req)
    }

    func createProject(
        name: String, color: String, emoji: String? = nil, clientName: String? = nil, folderId: String? = nil, sortOrder: Int = 0,
        moduleConcept: Bool = true, moduleScripting: Bool = true,
        modulePostproduction: Bool = true
    ) async throws -> Project {
        var req = try await authorizedRequest("projects", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable {
            let name: String; let client_name: String?; let color: String; let emoji: String?; let sort_order: Int
            let module_concept: Bool; let module_scripting: Bool
            let module_postproduction: Bool
        }
        req.httpBody = try encoder.encode(Body(
            name: name, client_name: clientName, color: color, emoji: emoji, sort_order: sortOrder,
            module_concept: moduleConcept, module_scripting: moduleScripting,
            module_postproduction: modulePostproduction
        ))
        let project: Project = try await send(req)
        // Creation has no folder_id param server-side (ProjectCreate doesn't
        // carry one) — a second patch is the simplest way to land a new
        // project directly inside the folder it was created from.
        guard let folderId else { return project }
        return try await patchProject(project.id, folderId: folderId)
    }

    func getProject(_ id: String) async throws -> ProjectDetail {
        let req = try await authorizedRequest("projects/\(id)")
        return try await send(req)
    }

    func patchProject(
        _ id: String, name: String? = nil, color: String? = nil,
        emoji: String? = nil, clearEmoji: Bool = false,
        shootDate: Date? = nil, locationAddress: String? = nil,
        locationLat: Double? = nil, locationLng: Double? = nil,
        clearLocation: Bool = false,
        clientName: String? = nil,
        folderId: String? = nil, clearFolder: Bool = false, sortOrder: Int? = nil,
        moduleConcept: Bool? = nil, moduleScripting: Bool? = nil,
        modulePostproduction: Bool? = nil
    ) async throws -> Project {
        var req = try await authorizedRequest("projects/\(id)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable {
            let name: String?; let color: String?
            let emoji: String?; let clear_emoji: Bool
            let shoot_date: Date?
            let location_address: String?; let location_lat: Double?; let location_lng: Double?
            let clear_location: Bool
            let client_name: String?
            let folder_id: String?; let clear_folder: Bool
            let sort_order: Int?
            let module_concept: Bool?; let module_scripting: Bool?
            let module_postproduction: Bool?
        }
        req.httpBody = try encoder.encode(Body(
            name: name, color: color, emoji: emoji, clear_emoji: clearEmoji, shoot_date: shootDate,
            location_address: locationAddress, location_lat: locationLat, location_lng: locationLng,
            clear_location: clearLocation,
            client_name: clientName,
            folder_id: folderId, clear_folder: clearFolder, sort_order: sortOrder,
            module_concept: moduleConcept, module_scripting: moduleScripting,
            module_postproduction: modulePostproduction
        ))
        return try await send(req)
    }

    func deleteProject(_ id: String) async throws {
        let req = try await authorizedRequest("projects/\(id)", method: "DELETE")
        try await sendNoContent(req)
    }

    // MARK: - Folders

    /// nil = root level (parent_folder_id IS NULL on the backend), a
    /// folder's id = that folder's direct subfolders (2026-07-20, see
    /// ProjectFolder.folderCount's own doc comment for why this changed).
    func listFolders(parentFolderId: String? = nil) async throws -> [ProjectFolder] {
        let path = parentFolderId.map { "folders?parent_folder_id=\($0)" } ?? "folders"
        let req = try await authorizedRequest(path)
        return try await send(req)
    }

    func createFolder(name: String, color: String? = nil, emoji: String? = nil, sortOrder: Int, parentFolderId: String? = nil) async throws -> ProjectFolder {
        var req = try await authorizedRequest("folders", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let name: String; let color: String?; let emoji: String?; let sort_order: Int; let parent_folder_id: String? }
        req.httpBody = try encoder.encode(Body(name: name, color: color, emoji: emoji, sort_order: sortOrder, parent_folder_id: parentFolderId))
        return try await send(req)
    }

    /// `parentFolderId`/`clearParentFolder` (2026-08-06) — nesting via drag,
    /// same escape-hatch convention as clearEmoji/clearBackgroundImage (a
    /// plain nil parentFolderId means "don't touch it", not "un-nest").
    /// Mirrors web's api.patchFolder exactly; the backend (patch_folder)
    /// already had this field, just unreachable from iOS before now — only
    /// FolderEditSheet's own creation-time parentFolderId path used it.
    func patchFolder(
        _ id: String, name: String? = nil, color: String? = nil,
        emoji: String? = nil, clearEmoji: Bool = false, sortOrder: Int? = nil,
        clearBackgroundImage: Bool = false, parentFolderId: String? = nil, clearParentFolder: Bool = false
    ) async throws -> ProjectFolder {
        var req = try await authorizedRequest("folders/\(id)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable {
            let name: String?; let color: String?
            let emoji: String?; let clear_emoji: Bool
            let sort_order: Int?
            let clear_background_image: Bool
            let parent_folder_id: String?
            let clear_parent_folder: Bool
        }
        req.httpBody = try encoder.encode(Body(
            name: name, color: color, emoji: emoji, clear_emoji: clearEmoji, sort_order: sortOrder,
            clear_background_image: clearBackgroundImage, parent_folder_id: parentFolderId, clear_parent_folder: clearParentFolder
        ))
        return try await send(req)
    }

    func deleteFolder(_ id: String) async throws {
        let req = try await authorizedRequest("folders/\(id)", method: "DELETE")
        try await sendNoContent(req)
    }

    #if canImport(UIKit)
    func uploadFolderImage(folderId: String, image: UIImage) async throws -> ProjectFolder {
        guard let jpegData = image.jpegData(compressionQuality: 0.85) else {
            throw APIError.network(URLError(.cannotCreateFile))
        }
        var req = try await authorizedRequest("folders/\(folderId)/image", method: "POST")
        let boundary = "Boundary-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"folder.jpg\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
        body.append(jpegData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        return try await send(req)
    }
    #endif

    struct ShareLinkResult: Decodable { let url: String; let expires_at: Date; let has_password: Bool }

    /// Idempotent server-side — calling this again just returns/extends the
    /// same link rather than minting a new URL (see get_or_create_share_link).
    /// `password`/`clearPassword` are optional on purpose: omitting both
    /// leaves whatever password an existing link already had untouched, so
    /// re-sharing without touching password settings can't silently wipe one.
    /// `kind` mirrors the web app's ShareLinkModal ("storyboard" | "ideas" |
    /// "video", 2026-07-17) — a project can have one LIVE link per kind at
    /// once (see backend get_or_create_share_link), so passing the wrong
    /// one here would silently fetch/rotate a different page's link.
    func projectShareLink(_ id: String, password: String? = nil, clearPassword: Bool = false, kind: String = "storyboard") async throws -> ShareLinkResult {
        var req = try await authorizedRequest("projects/\(id)/share-link", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let password: String?; let clear_password: Bool; let kind: String }
        req.httpBody = try encoder.encode(Body(password: password, clear_password: clearPassword, kind: kind))
        return try await send(req)
    }

    func projectPdf(_ id: String, view: String = "cards") async throws -> Data {
        let req = try await authorizedRequest("projects/\(id)/pdf?view=\(view)")
        let (data, response) = try await perform(req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? ""
            throw APIError.server(status: (response as? HTTPURLResponse)?.statusCode ?? 0, message: message)
        }
        return data
    }

    // MARK: - Scenes

    func createScene(
        projectId: String, name: String?, color: String,
        description: String? = nil, dialogue: String? = nil,
        scheduledAt: Date? = nil, durationMinutes: Int? = nil,
        assigneeId: String? = nil, sectionId: String? = nil, sortOrder: Int = 0,
        locationAddress: String? = nil, locationLat: Double? = nil, locationLng: Double? = nil,
        priority: ShotPriority? = nil, isIntermediateStep: Bool = false, isProjectInfo: Bool = false
    ) async throws -> Scene {
        var req = try await authorizedRequest("projects/\(projectId)/scenes", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable {
            let name: String?; let color: String; let description: String?
            let dialogue: String?; let scheduled_at: Date?
            let duration_minutes: Int?; let assignee_id: String?; let section_id: String?
            let sort_order: Int
            let location_address: String?; let location_lat: Double?; let location_lng: Double?
            let priority: String?
            let is_intermediate_step: Bool
            let is_project_info: Bool
        }
        req.httpBody = try encoder.encode(Body(
            name: name, color: color, description: description,
            dialogue: dialogue, scheduled_at: scheduledAt,
            duration_minutes: durationMinutes, assignee_id: assigneeId, section_id: sectionId,
            sort_order: sortOrder,
            location_address: locationAddress, location_lat: locationLat, location_lng: locationLng,
            priority: priority?.rawValue, is_intermediate_step: isIntermediateStep,
            is_project_info: isProjectInfo
        ))
        return try await send(req)
    }

    /// `clearAssignee`/`clearSection`/`clearLocation` mirror the backend's
    /// ScenePatch escape hatches — a plain nil assigneeId/sectionId/location
    /// here means "don't touch it", not "remove it" (same convention as
    /// patchTodoItem).
    func patchScene(
        _ id: String, name: String? = nil, color: String? = nil,
        description: String? = nil, dialogue: String? = nil,
        scheduledAt: Date? = nil, durationMinutes: Int? = nil, completed: Bool? = nil,
        // 2026-09-16, web-parity: roter X-Button "nicht geschossen" — see
        // Scene.notShot's own doc comment. Caller always passes this
        // together with `completed` in the right combination (see
        // ShotListViewModel.toggleNotShot), backend just stores it.
        notShot: Bool? = nil,
        assigneeId: String? = nil, clearAssignee: Bool = false,
        assigneeIds: [String]? = nil,
        sectionId: String? = nil, clearSection: Bool = false, sortOrder: Int? = nil,
        locationAddress: String? = nil, locationLat: Double? = nil, locationLng: Double? = nil,
        clearLocation: Bool = false,
        clientName: String? = nil,
        priority: ShotPriority? = nil, clearPriority: Bool = false,
        goodTakeFilename: String? = nil, clearGoodTake: Bool = false,
        // 2026-07-15, Lino: no way to remove a scene's cover photo, only
        // replace it (matches patchShotFull's clearImage, which shots
        // already had) — mirrors that same clear_image escape hatch
        // server-side (ScenePatch.clear_image, added same day).
        clearImage: Bool = false,
        // Explicit delta (seconds) for the server-side time-cascade
        // (2026-07-13, see patch_scene in the backend) — shifts every other
        // same-day-after scene in the project by this much, server-side, so
        // web and iOS always compute the identical result. Not inferred
        // from a before/after diff of THIS call's scheduledAt — the edit
        // and the cascade confirmation are two separate round-trips (the
        // scene is already saved by the time the confirmation dialog is
        // even answered), so pass the delta explicitly.
        cascadeShiftSeconds: Double? = nil
    ) async throws -> Scene {
        var req = try await authorizedRequest("scenes/\(id)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable {
            let name: String?; let color: String?; let description: String?
            let dialogue: String?; let scheduled_at: Date?
            let duration_minutes: Int?; let completed: Bool?
            let not_shot: Bool?
            let assignee_id: String?; let clear_assignee: Bool
            let assignee_ids: [String]?
            let section_id: String?; let clear_section: Bool
            let sort_order: Int?
            let location_address: String?; let location_lat: Double?; let location_lng: Double?
            let clear_location: Bool
            let client_name: String?
            let priority: String?; let clear_priority: Bool
            let good_take_filename: String?; let clear_good_take: Bool
            let clear_image: Bool
            let cascade_shift_seconds: Double?
        }
        req.httpBody = try encoder.encode(Body(
            name: name, color: color, description: description,
            dialogue: dialogue, scheduled_at: scheduledAt,
            duration_minutes: durationMinutes, completed: completed,
            not_shot: notShot,
            assignee_id: assigneeId, clear_assignee: clearAssignee,
            assignee_ids: assigneeIds,
            section_id: sectionId, clear_section: clearSection,
            sort_order: sortOrder,
            location_address: locationAddress, location_lat: locationLat, location_lng: locationLng,
            clear_location: clearLocation,
            client_name: clientName,
            priority: priority?.rawValue, clear_priority: clearPriority,
            good_take_filename: goodTakeFilename, clear_good_take: clearGoodTake,
            clear_image: clearImage,
            cascade_shift_seconds: cascadeShiftSeconds
        ))
        return try await send(req)
    }

    /// AI scene image (2026-07-15) — sourced entirely from the scene's own
    /// description server-side, no prompt param here. `style` is
    /// "realistic" or "sketch", `aspectRatio` "16:9" or "9:16" (see
    /// SceneEditSheet's pickers). Fire-and-forget: the backend queues the
    /// job as a background task and responds with 202 immediately, NOT
    /// once the image is actually ready (Lino: "man muss die möglichkeit
    /// haben die seite zu schliessen und die generierung läuft im
    /// hintergrund weiter") — the scene's imageUrl updates server-side
    /// once RunPod finishes, and ShotListView's existing 12s poll picks it
    /// up on its own, whether or not this sheet is still open by then. No
    /// long client-side timeout needed anymore since this call itself
    /// returns fast.
    struct GenerateImageAck: Decodable { let status: String }

    /// 2026-08-05 — `prompt` mirrors the backend's `SceneImageGenerate.prompt`
    /// (already optional there, added 2026-07-17 for web's own prompt popup,
    /// never wired up on iOS until now): nil/omitted falls back to the
    /// scene's own description server-side, exactly like the old
    /// description-only call still does.
    func generateSceneImage(_ sceneId: String, style: String, aspectRatio: String, prompt: String? = nil) async throws -> GenerateImageAck {
        var req = try await authorizedRequest("scenes/\(sceneId)/generate-image", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let style: String; let aspect_ratio: String; let prompt: String? }
        req.httpBody = try encoder.encode(Body(style: style, aspect_ratio: aspectRatio, prompt: prompt))
        return try await send(req)
    }

    /// Repositions a scene relative to its siblings — server renumbers just
    /// this scene (screenplay-style: stable numbers, letter suffix if it
    /// lands in a gap between two already-numbered scenes). Replaces the old
    /// client-computed multi-PATCH reorder for scenes specifically.
    func moveScene(_ id: String, beforeSceneId: String?) async throws -> Scene {
        var req = try await authorizedRequest("scenes/\(id)/move", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let before_scene_id: String? }
        req.httpBody = try encoder.encode(Body(before_scene_id: beforeSceneId))
        return try await send(req)
    }

    /// Auto-sort button (2026-07-13, Lino) — takes the full target order for
    /// one section (or the unsectioned bucket, sectionId nil) in a single
    /// request instead of one moveScene call per scene, same reasoning as
    /// the other bulk "server already knows the whole order" endpoints.
    func reorderScenes(projectId: String, sectionId: String?, orderedSceneIds: [String]) async throws -> [Scene] {
        var req = try await authorizedRequest("projects/\(projectId)/scenes/reorder", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let section_id: String?; let ordered_scene_ids: [String] }
        req.httpBody = try encoder.encode(Body(section_id: sectionId, ordered_scene_ids: orderedSceneIds))
        return try await send(req)
    }

    /// 2026-09-09 — independent "Shot-Reihenfolge" view (see
    /// Scene.shootingOrder's own doc comment): whole scene blocks within
    /// one Section reordered for the shooting-day schedule, separate from
    /// reorderScenes' narrative sort_order. Same bulk client-computes-the-
    /// order pattern.
    func reorderScenesShootingOrder(sectionId: String, orderedSceneIds: [String]) async throws -> [Scene] {
        var req = try await authorizedRequest("sections/\(sectionId)/scenes/reorder-shooting-order", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let ordered_scene_ids: [String] }
        req.httpBody = try encoder.encode(Body(ordered_scene_ids: orderedSceneIds))
        return try await send(req)
    }

    /// Server-authoritative reorder (2026-07-13) — same shared endpoint the
    /// web app now calls too, replacing what used to be a client-computed
    /// multi-PATCH loop independently implemented on both platforms.
    func moveSection(_ id: String, beforeSectionId: String?) async throws -> SceneSection {
        var req = try await authorizedRequest("sections/\(id)/move", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let before_section_id: String? }
        req.httpBody = try encoder.encode(Body(before_section_id: beforeSectionId))
        return try await send(req)
    }

    func moveShot(_ id: String, beforeShotId: String?) async throws -> Shot {
        var req = try await authorizedRequest("shots/\(id)/move", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let before_shot_id: String? }
        req.httpBody = try encoder.encode(Body(before_shot_id: beforeShotId))
        return try await send(req)
    }

    func deleteScene(_ id: String) async throws {
        let req = try await authorizedRequest("scenes/\(id)", method: "DELETE")
        try await sendNoContent(req)
    }

    /// Copies a scene server-side, landing right after the original in the
    /// same section (see duplicate_scene in main.py — matches the web app's
    /// api.duplicateScene exactly). No request body; the backend decides
    /// what to copy vs. reset.
    func duplicateScene(_ id: String) async throws -> Scene {
        let req = try await authorizedRequest("scenes/\(id)/duplicate", method: "POST")
        return try await send(req)
    }

    // MARK: - Scene dialogues

    func createSceneDialogue(sceneId: String, text: String, sortOrder: Int = 0) async throws -> SceneDialogue {
        var req = try await authorizedRequest("scenes/\(sceneId)/dialogues", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let text: String; let sort_order: Int }
        req.httpBody = try encoder.encode(Body(text: text, sort_order: sortOrder))
        return try await send(req)
    }

    func patchSceneDialogue(_ id: String, text: String? = nil, done: Bool? = nil) async throws -> SceneDialogue {
        var req = try await authorizedRequest("dialogues/\(id)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let text: String?; let done: Bool? }
        req.httpBody = try encoder.encode(Body(text: text, done: done))
        return try await send(req)
    }

    func deleteSceneDialogue(_ id: String) async throws {
        let req = try await authorizedRequest("dialogues/\(id)", method: "DELETE")
        try await sendNoContent(req)
    }

    #if canImport(UIKit)
    func uploadSceneImage(sceneId: String, image: UIImage) async throws -> Scene {
        guard let jpegData = image.jpegData(compressionQuality: 0.85) else {
            throw APIError.network(URLError(.cannotCreateFile))
        }
        var req = try await authorizedRequest("scenes/\(sceneId)/image", method: "POST")
        let boundary = "Boundary-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"scene.jpg\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
        body.append(jpegData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        return try await send(req)
    }
    #endif

    // MARK: - Ideas
    //
    // 2026-07-17 — ported from the web app's lib/api.ts idea* methods /
    // backend main.py's idea endpoints (§3039-3421). Same auth/Body/send
    // conventions as the Scenes section above.

    func listIdeas(projectId: String) async throws -> [Idea] {
        let req = try await authorizedRequest("projects/\(projectId)/ideas")
        return try await send(req)
    }

    // MARK: - Annotations (public-preview comments, PL-side triage)
    //
    // 2026-08-31, Todoist #96 — read/resolve/delete, mirrors the web app's
    // AnnotationsPanel.tsx (GET /projects/{id}/annotations, PATCH+DELETE
    // /annotations/{id}). This app never CREATES an annotation — that's the
    // public preview page's own job.

    func listProjectAnnotations(projectId: String) async throws -> [Annotation] {
        let req = try await authorizedRequest("projects/\(projectId)/annotations")
        return try await send(req)
    }

    func patchAnnotation(_ id: String, status: String) async throws -> Annotation {
        var req = try await authorizedRequest("annotations/\(id)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let status: String }
        req.httpBody = try encoder.encode(Body(status: status))
        return try await send(req)
    }

    /// 2026-09-08 (iOS parity pass, Lino: "man darf NUR eingeloggt
    /// kommentare löschen können! und das auch nur als admin") — mirrors
    /// the web app's api.deleteAnnotation, gated the same way there
    /// (ShotListViewModel.canDeleteComments, UI-only — the backend's
    /// _require_comment_delete_permission is the real enforcement).
    /// Regardless of status (open/resolved/rejected all deletable here).
    func deleteAnnotation(_ id: String) async throws {
        let req = try await authorizedRequest("annotations/\(id)", method: "DELETE")
        try await sendNoContent(req)
    }

    func createIdea(projectId: String, title: String, text: String = "", sortOrder: Int = 0) async throws -> Idea {
        var req = try await authorizedRequest("projects/\(projectId)/ideas", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let title: String; let text: String; let sort_order: Int }
        req.httpBody = try encoder.encode(Body(title: title, text: text, sort_order: sortOrder))
        return try await send(req)
    }

    func patchIdea(_ id: String, title: String? = nil, text: String? = nil) async throws -> Idea {
        var req = try await authorizedRequest("ideas/\(id)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let title: String?; let text: String? }
        req.httpBody = try encoder.encode(Body(title: title, text: text))
        return try await send(req)
    }

    func moveIdea(_ id: String, beforeIdeaId: String?) async throws -> Idea {
        var req = try await authorizedRequest("ideas/\(id)/move", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let before_idea_id: String? }
        req.httpBody = try encoder.encode(Body(before_idea_id: beforeIdeaId))
        return try await send(req)
    }

    /// 2026-11-01 (web parity, 2026-10-29) — how many shot-list scenes go with the idea, for the delete dialog.
    struct IdeaDeleteInfo: Decodable {
        let scenes: Int
        let sectionId: String?
        enum CodingKeys: String, CodingKey {
            case scenes
            case sectionId = "section_id"
        }
    }

    func ideaDeleteInfo(_ id: String) async throws -> IdeaDeleteInfo {
        let req = try await authorizedRequest("ideas/\(id)/delete-info")
        return try await send(req)
    }

    /// `keepScenes` (2026-11-01, «Idee löschen, Szenen behalten»): the idea goes, its shot-list scenes stay.
    func deleteIdea(_ id: String, keepScenes: Bool = false) async throws {
        let req = try await authorizedRequest(keepScenes ? "ideas/\(id)?keep_scenes=true" : "ideas/\(id)", method: "DELETE")
        try await sendNoContent(req)
    }

    /// Mirrors duplicateScene above — same "insert right after original,
    /// images copied by reference not file-bytes" shape, resets status/
    /// section/feedback, title gets a "Kopie" suffix (all server-side).
    func duplicateIdea(_ id: String) async throws -> Idea {
        let req = try await authorizedRequest("ideas/\(id)/duplicate", method: "POST")
        return try await send(req)
    }

    /// "Abgenommen" — idempotent server-side (a second call on an
    /// already-approved idea is a no-op, see backend approve_idea's own doc
    /// comment): creates a new Section named after the idea's title plus
    /// one real Scene inside it (title/text/cover image copied over),
    /// linked via the returned Idea's sectionId/sceneId.
    func approveIdea(_ id: String) async throws -> Idea {
        let req = try await authorizedRequest("ideas/\(id)/approve", method: "POST")
        return try await send(req)
    }

    /// 2026-07-27, Todoist #356 — "Intern abgenommen/abgelehnt", the
    /// internal PL/Admin review gate (separate from approveIdea above).
    /// Idempotent, same shape: a second call once internal_status is
    /// already set is a no-op, see backend's own doc comment.
    func internalApproveIdea(_ id: String) async throws -> Idea {
        let req = try await authorizedRequest("ideas/\(id)/internal-approve", method: "POST")
        return try await send(req)
    }

    /// Also sets the idea's regular `status` to "rejected" server-side
    /// (reuses the existing client-facing reject mechanism instead of a
    /// second parallel one) — see internal_reject_idea's doc comment.
    func internalRejectIdea(_ id: String) async throws -> Idea {
        let req = try await authorizedRequest("ideas/\(id)/internal-reject", method: "POST")
        return try await send(req)
    }

    /// Read-only from this app's side — client feedback is only ever
    /// WRITTEN on the public web share page (no login there). Only "sent"
    /// feedback is ever returned (drafts filtered out server-side).
    func ideaFeedback(_ ideaId: String) async throws -> [IdeaFeedback] {
        let req = try await authorizedRequest("ideas/\(ideaId)/feedback")
        return try await send(req)
    }

    /// 2026-07-18, web-parity: PL-side "abgehakt" toggle (see
    /// [[feedback_ios_web_parity]] and the web app's IdeaFeedbackPanel) —
    /// never reachable from the public share page, this is the same
    /// project-role-gated endpoint the logged-in web app uses.
    func setIdeaFeedbackResolved(ideaId: String, feedbackId: String, resolved: Bool) async throws -> IdeaFeedback {
        var req = try await authorizedRequest("ideas/\(ideaId)/feedback/\(feedbackId)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let resolved: Bool }
        req.httpBody = try encoder.encode(Body(resolved: resolved))
        return try await send(req)
    }

    /// 2026-09-08 (iOS parity pass) — mirrors the web app's
    /// api.deleteIdeaFeedback, same admin-only gate as deleteAnnotation
    /// above (ShotListViewModel.canDeleteComments). Plain IdeaFeedback had
    /// no delete at all from this app before this.
    func deleteIdeaFeedback(ideaId: String, feedbackId: String) async throws {
        let req = try await authorizedRequest("ideas/\(ideaId)/feedback/\(feedbackId)", method: "DELETE")
        try await sendNoContent(req)
    }

    #if canImport(UIKit)
    /// Mirrors uploadSceneImage exactly (same multipart shape, same "file"
    /// field name) — the one difference is the response: an idea can hold
    /// up to 10 images, so this returns just the new IdeaImage, not the
    /// whole parent Idea (caller re-fetches/patches its local Idea's
    /// `images` array, see ShotListViewModel.uploadIdeaImage).
    func uploadIdeaImage(ideaId: String, image: UIImage) async throws -> IdeaImage {
        guard let jpegData = image.jpegData(compressionQuality: 0.85) else {
            throw APIError.network(URLError(.cannotCreateFile))
        }
        var req = try await authorizedRequest("ideas/\(ideaId)/images", method: "POST")
        let boundary = "Boundary-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"idea.jpg\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
        body.append(jpegData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        return try await send(req)
    }

    /// 2026-07-22, web parity (#297) — idea images can now also be real
    /// video files (mp4/mov/webm) or GIFs, mirrors the backend's
    /// `_ALLOWED_IDEA_MEDIA_TYPES` whitelist (app/main.py, only used by
    /// this one endpoint — Scene/Shot cover photos stay photo-only). Same
    /// endpoint/multipart shape as uploadIdeaImage above, just reading raw
    /// file bytes off disk (via IdeaMediaSourceButton's picked MovieFile
    /// temp copy) instead of always re-encoding a UIImage to JPEG — a video
    /// obviously can't round-trip through UIImage/jpegData.
    func uploadIdeaImage(ideaId: String, fileURL: URL, filename: String, contentType: String) async throws -> IdeaImage {
        let fileData = try Data(contentsOf: fileURL)
        var req = try await authorizedRequest("ideas/\(ideaId)/images", method: "POST")
        let boundary = "Boundary-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(contentType)\r\n\r\n".data(using: .utf8)!)
        body.append(fileData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        return try await send(req)
    }
    #endif

    func deleteIdeaImage(ideaId: String, imageId: String) async throws {
        let req = try await authorizedRequest("ideas/\(ideaId)/images/\(imageId)", method: "DELETE")
        try await sendNoContent(req)
    }

    func reorderIdeaImages(ideaId: String, orderedImageIds: [String]) async throws -> Idea {
        var req = try await authorizedRequest("ideas/\(ideaId)/images/reorder", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let ordered_image_ids: [String] }
        req.httpBody = try encoder.encode(Body(ordered_image_ids: orderedImageIds))
        return try await send(req)
    }

    /// Fire-and-forget, same 202-immediately/poll-for-completion contract as
    /// generateSceneImage — reserves a slot (IdeaImage row, status
    /// "generating") and returns right away; ShotListView's existing 12s
    /// poll (via loadIdeas) picks up the finished image once the
    /// background job flips that row to status "ready" (or removes it on
    /// failure, refunding credits — see backend
    /// _generate_and_save_idea_image). `prompt` nil/empty falls back
    /// server-side to the idea's own text (tags stripped).
    struct GenerateIdeaImageAck: Decodable {
        let status: String
        let imageId: String
        enum CodingKeys: String, CodingKey { case status; case imageId = "image_id" }
    }

    func generateIdeaImage(_ ideaId: String, style: String, aspectRatio: String, prompt: String? = nil) async throws -> GenerateIdeaImageAck {
        var req = try await authorizedRequest("ideas/\(ideaId)/images/generate", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let style: String; let aspect_ratio: String; let prompt: String? }
        req.httpBody = try encoder.encode(Body(style: style, aspect_ratio: aspectRatio, prompt: prompt))
        return try await send(req)
    }

    // MARK: - Shots

    struct ShotCreateBody: Encodable {
        var scene_id: String?
        var description: String?
        var duration_seconds: Int?
        var camera_angle: String?
        var priority: String?
        var sort_order: Int = 0
        var lens: String?
        var f_stop: String?
        var frame_rate: String?
        var shutter_angle: Double?
        var iso: Int?
        var codec: String?
        var camera_id: String?
        var camera_support: String?
    }

    func createShot(projectId: String, body: ShotCreateBody) async throws -> Shot {
        var req = try await authorizedRequest("projects/\(projectId)/shots", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(body)
        return try await send(req)
    }

    struct ShotPatchBody: Encodable {
        var scene_id: String??
        var image_url: String??
        var description: String??
        var duration_seconds: Int??
        var camera_angle: String??
        var priority: String??
        var status: String?
        var sort_order: Int?
    }

    /// Partial update — only non-nil fields in `body` are sent, so e.g. patching
    /// just `status` never clobbers `description` etc. (mirrors the backend's
    /// ShotPatch, where every field is optional and omitted ones are untouched).
    func patchShot(_ id: String, status: String) async throws -> Shot {
        var req = try await authorizedRequest("shots/\(id)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(["status": status])
        return try await send(req)
    }

    /// Used by ShotDetailSheet, which always edits the full set of these fields
    /// at once — so unlike other patch calls, `nil` here means "clear this
    /// field to null" (sent explicitly as JSON null), not "leave untouched".
    /// A form that only ever changes one field at a time should NOT reuse this
    /// method as-is, or it'll wipe the others.
    func patchShotFull(
        _ id: String,
        description: String?,
        durationSeconds: Int?,
        cameraAngle: String?,
        priority: String?,
        goodTakeFilename: String?,
        lens: String? = nil,
        fStop: String? = nil,
        frameRate: String? = nil,
        shutterAngle: Double? = nil,
        iso: Int? = nil,
        codec: String? = nil,
        cameraId: String? = nil,
        cameraSupport: String? = nil,
        // "Foto entfernen" (2026-07-14) — a plain image_url:null in this
        // same dict WOULD already null the column (image_url is one of the
        // generic model_fields_set-driven fields on the backend), but that
        // alone leaves the uploaded file orphaned on disk. clear_image
        // additionally tells the backend to delete the file itself
        // (mirrors delete_shot's own _delete_shot_image_file cleanup).
        clearImage: Bool = false
    ) async throws -> Shot {
        var req = try await authorizedRequest("shots/\(id)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "description": description ?? NSNull(),
            "duration_seconds": durationSeconds ?? NSNull(),
            "camera_angle": cameraAngle ?? NSNull(),
            "priority": priority ?? NSNull(),
            "good_take_filename": goodTakeFilename ?? NSNull(),
            "lens": lens ?? NSNull(),
            "f_stop": fStop ?? NSNull(),
            "frame_rate": frameRate ?? NSNull(),
            "shutter_angle": shutterAngle ?? NSNull(),
            "iso": iso ?? NSNull(),
            "codec": codec ?? NSNull(),
            "camera_id": cameraId ?? NSNull(),
            "camera_support": cameraSupport ?? NSNull(),
            "clear_image": clearImage,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return try await send(req)
    }

    func patchShot(_ id: String, sceneId: String) async throws -> Shot {
        var req = try await authorizedRequest("shots/\(id)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(["scene_id": sceneId])
        return try await send(req)
    }

    /// Drag & drop: reassigns scene (nil = unassigned) and position in one
    /// call. Unlike `patchShot(_:sceneId:)` above, `sceneId` here can be
    /// explicitly null'd out (moving a shot back to "kein Szene"), so this
    /// builds the JSON body by hand like `patchShotFull` does.
    func moveShot(_ id: String, sceneId: String?, sortOrder: Int) async throws -> Shot {
        var req = try await authorizedRequest("shots/\(id)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "scene_id": sceneId ?? NSNull(),
            "sort_order": sortOrder,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return try await send(req)
    }

    func deleteShot(_ id: String) async throws {
        let req = try await authorizedRequest("shots/\(id)", method: "DELETE")
        try await sendNoContent(req)
    }

    #if canImport(UIKit)
    func uploadShotImage(shotId: String, image: UIImage) async throws -> Shot {
        guard let jpegData = image.jpegData(compressionQuality: 0.85) else {
            throw APIError.network(URLError(.cannotCreateFile))
        }
        var req = try await authorizedRequest("shots/\(shotId)/image", method: "POST")
        let boundary = "Boundary-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"shot.jpg\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
        body.append(jpegData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        return try await send(req)
    }

    /// 2026-08-31 — perf pass: `maxPixelSize` (when given) decodes the
    /// image DIRECTLY at that downsampled resolution via ImageIO
    /// (`CGImageSourceCreateThumbnailAtIndex`) instead of ever
    /// materializing the full-resolution bitmap. Callers only ever display
    /// this at thumbnail/card size (see AsyncShotThumbnail's own doc
    /// comment — a real camera photo can be 4000×3000+, decoding that in
    /// full for a 44×44pt tile is real, avoidable memory pressure AND a
    /// slower first-decode, and NSCache then holds that full bitmap in
    /// memory for as long as it isn't evicted). `nil` keeps the old
    /// full-resolution decode — no other call site needs it today, but
    /// this keeps the option open rather than baking downsampling in
    /// unconditionally.
    func fetchImage(path: String, maxPixelSize: CGFloat? = nil) async throws -> UIImage {
        // 2026-07-22 (#248) — Scene.imageUrl/Shot.imageUrl/Folder.
        // backgroundImageUrl/IdeaImage.imageUrl are now presigned R2 URLs
        // computed fresh per-response (see the backend's `_presign_image`
        // field_validator), NOT a relative "/scenes/{id}/image/{filename}"
        // path anymore — `authorizedRequest` below still assumes the latter
        // and would append the whole absolute URL as a path component onto
        // baseURL, producing garbage. A presigned URL carries its own auth
        // in the query string, so it needs no Bearer header either — fetch
        // it directly instead of routing through authorizedRequest at all.
        let req: URLRequest
        if let url = URL(string: path), path.hasPrefix("http") {
            req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        } else {
            req = try await authorizedRequest(path)
        }
        let (data, response) = try await perform(req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw APIError.server(status: (response as? HTTPURLResponse)?.statusCode ?? 0, message: "Image fetch failed")
        }
        if let maxPixelSize {
            // 2026-11-01: downsample + decode on a background thread (never on the main thread while scrolling)
            let thumb: UIImage? = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                ]
                let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
                guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
                      let cgThumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
                return UIImage(cgImage: cgThumbnail)
            }.value
            if let thumb { return thumb }
            // Falls through to a full-resolution decode below — a corrupt/
            // unsupported-by-ImageIO source is exceedingly rare, better to
            // still show SOMETHING than fail the whole fetch over a
            // downsampling-only code path.
        }
        guard let image = UIImage(data: data) else {
            throw APIError.decoding(URLError(.cannotDecodeContentData))
        }
        return image
    }

    /// 2026-07-22 — raw-bytes counterpart to fetchImage, for the defensive
    /// old-scheme fallback in AsyncIdeaVideoThumbnail (idea images that
    /// turned out to be real video files). Same dual-path handling as
    /// fetchImage's own #248 doc comment above; no UIImage decode at the
    /// end since the caller writes the bytes to a local temp file for
    /// AVPlayer instead.
    func fetchMediaData(path: String) async throws -> Data {
        let req: URLRequest
        if let url = URL(string: path), path.hasPrefix("http") {
            req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        } else {
            req = try await authorizedRequest(path)
        }
        let (data, response) = try await perform(req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw APIError.server(status: (response as? HTTPURLResponse)?.statusCode ?? 0, message: "Media fetch failed")
        }
        return data
    }
    #endif

    // MARK: - Push notifications

    /// Called once SubshotApp's AppDelegate gets a device token back from
    /// didRegisterForRemoteNotificationsWithDeviceToken — see app/push.py for
    /// what still needs setting up server-side (and the Xcode "Push
    /// Notifications" capability, without which registration itself never
    /// succeeds on-device) before APNs actually delivers anything.
    func registerDeviceToken(_ token: String) async throws {
        var req = try await authorizedRequest("me/device-token", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let token: String; let platform: String }
        req.httpBody = try encoder.encode(Body(token: token, platform: "ios"))
        try await sendNoContent(req)
    }

    // MARK: - Notion import

    func setNotionToken(_ token: String) async throws {
        var req = try await authorizedRequest("me/notion-token", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(["token": token])
        try await sendNoContent(req)
    }

    func notionDatabases() async throws -> [NotionDatabase] {
        let req = try await authorizedRequest("me/notion-databases")
        return try await send(req)
    }

    struct NotionImportResult: Decodable { let imported: Int }

    func importNotionScenes(projectId: String, databaseId: String) async throws -> Int {
        var req = try await authorizedRequest("projects/\(projectId)/import-notion", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(["database_id": databaseId])
        let result: NotionImportResult = try await send(req)
        return result.imported
    }

    // MARK: - Team

    /// 2026-09-20 — needed for RealtimeClient's team-<id>-projects
    /// subscription (see ProjectListView.swift): unlike `teamMembers`
    /// above, which needs a team id ALREADY known from an open project's
    /// detail, the project LIST screen itself needs "my own team id(s)"
    /// before any project is even open. Only `.id` is decoded — matches
    /// web's api.myTeams() (GET /teams/mine), same endpoint, just the
    /// minimal slice this call site actually needs.
    func myTeams() async throws -> [TeamSummary] {
        let req = try await authorizedRequest("teams/mine")
        return try await send(req)
    }

    func members(projectId: String) async throws -> [Member] {
        let req = try await authorizedRequest("projects/\(projectId)/members")
        return try await send(req)
    }

    /// 2026-09-08 (iOS parity pass) — TEAM-wide roster (see TeamMember's
    /// own doc comment for why this is a different axis from `members`
    /// above), used only to check whether the current user is a team
    /// admin. Same endpoint the web app's AppShell/isTeamAdmin fetch uses.
    func teamMembers(teamId: String) async throws -> [TeamMember] {
        let req = try await authorizedRequest("teams/\(teamId)/members")
        return try await send(req)
    }

    func invite(projectId: String, email: String, role: String) async throws -> Invite {
        var req = try await authorizedRequest("projects/\(projectId)/invite", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(["email": email, "role": role])
        return try await send(req)
    }

    func removeMember(projectId: String, userId: String) async throws {
        let req = try await authorizedRequest("projects/\(projectId)/members/\(userId)", method: "DELETE")
        try await sendNoContent(req)
    }

    // 2026-08-09 (#27) — separate roster from members() above, see
    // InfoMember's own doc comment in Models.swift.
    func infoMembers(projectId: String) async throws -> [InfoMember] {
        let req = try await authorizedRequest("projects/\(projectId)/info-members")
        return try await send(req)
    }

    func addInfoMember(projectId: String, userId: String) async throws -> InfoMember {
        var req = try await authorizedRequest("projects/\(projectId)/info-members", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(["user_id": userId])
        return try await send(req)
    }

    func removeInfoMember(projectId: String, userId: String) async throws {
        let req = try await authorizedRequest("projects/\(projectId)/info-members/\(userId)", method: "DELETE")
        try await sendNoContent(req)
    }

    // MARK: - Todo lists

    func createTodoList(projectId: String, name: String, sortOrder: Int) async throws -> TodoList {
        var req = try await authorizedRequest("projects/\(projectId)/todo-lists", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let name: String; let sort_order: Int }
        req.httpBody = try encoder.encode(Body(name: name, sort_order: sortOrder))
        return try await send(req)
    }

    /// Same shape as createTodoList above, but scoped to a section's own
    /// project-info box (multi-day shoots) instead of the project-level one
    /// — see POST /sections/{id}/todo-lists on the backend.
    func createSectionTodoList(sectionId: String, name: String, sortOrder: Int) async throws -> TodoList {
        var req = try await authorizedRequest("sections/\(sectionId)/todo-lists", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let name: String; let sort_order: Int }
        req.httpBody = try encoder.encode(Body(name: name, sort_order: sortOrder))
        return try await send(req)
    }

    /// Same shape as createTodoList/createSectionTodoList above, but scoped
    /// to a "Projektinfo" scene tile's own todo section — see
    /// POST /scenes/{id}/todo-lists on the backend.
    func createSceneTodoList(sceneId: String, name: String, sortOrder: Int) async throws -> TodoList {
        var req = try await authorizedRequest("scenes/\(sceneId)/todo-lists", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let name: String; let sort_order: Int }
        req.httpBody = try encoder.encode(Body(name: name, sort_order: sortOrder))
        return try await send(req)
    }

    func patchTodoList(_ id: String, name: String) async throws -> TodoList {
        var req = try await authorizedRequest("todo-lists/\(id)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(["name": name])
        return try await send(req)
    }

    func deleteTodoList(_ id: String) async throws {
        let req = try await authorizedRequest("todo-lists/\(id)", method: "DELETE")
        try await sendNoContent(req)
    }

    func createTodoItem(todoListId: String, text: String, assigneeId: String? = nil, sortOrder: Int) async throws -> TodoItem {
        var req = try await authorizedRequest("todo-lists/\(todoListId)/items", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let text: String; let assignee_id: String?; let sort_order: Int }
        req.httpBody = try encoder.encode(Body(text: text, assignee_id: assigneeId, sort_order: sortOrder))
        return try await send(req)
    }

    /// Partial update, same "only non-nil is sent" convention as patchScene —
    /// `clearAssignee` is the explicit escape hatch to unassign (mirrors the
    /// backend's ScenePatch.clear_assignee), since a plain nil assigneeId here
    /// means "don't touch it", not "remove it".
    func patchTodoItem(
        _ id: String, text: String? = nil, done: Bool? = nil,
        assigneeId: String? = nil, clearAssignee: Bool = false, sortOrder: Int? = nil
    ) async throws -> TodoItem {
        var req = try await authorizedRequest("todo-items/\(id)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable {
            let text: String?; let done: Bool?; let assignee_id: String?
            let clear_assignee: Bool; let sort_order: Int?
        }
        req.httpBody = try encoder.encode(Body(
            text: text, done: done, assignee_id: assigneeId,
            clear_assignee: clearAssignee, sort_order: sortOrder
        ))
        return try await send(req)
    }

    func deleteTodoItem(_ id: String) async throws {
        let req = try await authorizedRequest("todo-items/\(id)", method: "DELETE")
        try await sendNoContent(req)
    }

    // MARK: - Scene Markers

    /// "Mark Clip" (2026-08-29) — logs the current Time-of-Day timecode
    /// (formatted client-side, see ShotListView's timecode formatter)
    /// against a Section, no Scene attribution needed.
    func createSceneMarker(sectionId: String, timecode: String, fps: Double, label: String? = nil, color: String? = nil) async throws -> SceneMarker {
        var req = try await authorizedRequest("sections/\(sectionId)/markers", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let timecode: String; let fps: Double; let label: String?; let color: String? }
        req.httpBody = try encoder.encode(Body(timecode: timecode, fps: fps, label: label, color: color))
        return try await send(req)
    }

    func listSceneMarkers(sectionId: String) async throws -> [SceneMarker] {
        let req = try await authorizedRequest("sections/\(sectionId)/markers")
        return try await send(req)
    }

    func deleteSceneMarker(sectionId: String, markerId: String) async throws {
        let req = try await authorizedRequest("sections/\(sectionId)/markers/\(markerId)", method: "DELETE")
        try await sendNoContent(req)
    }

    /// "Reset" (2026-08-30) — deletes ALL markers for ONE Section (never
    /// project-wide, Lino was explicit about this scope). Bulk endpoint,
    /// not a client-side loop over `deleteSceneMarker`.
    func resetSceneMarkers(sectionId: String) async throws {
        let req = try await authorizedRequest("sections/\(sectionId)/markers", method: "DELETE")
        try await sendNoContent(req)
    }

    /// Raw CMX3600 EDL text (not JSON — mirrors `perform`'s status check
    /// instead of going through `send`'s JSON `decoder`), for AirDrop-
    /// sharing as a real `.edl` file — see `edlFile(sectionId:)` in
    /// ShotListView.swift, which writes this to a temp file before handing
    /// it to `ActivityView`.
    func downloadSceneMarkersEDL(sectionId: String) async throws -> String {
        let req = try await authorizedRequest("sections/\(sectionId)/edl")
        let (data, response) = try await perform(req)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.network(URLError(.badServerResponse))
        }
        guard (200..<300).contains(http.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? ""
            throw APIError.server(status: http.statusCode, message: message)
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - Sections

    /// `startInPostproduction` (2026-07-21, #284): mirrors the web app's
    /// "+ Video" unplanned-video flow (create_section's
    /// `start_in_postproduction` param in app/main.py) — the server
    /// itself sets `in_postproduction`/`postproduction_status="wartend"`/
    /// `is_unplanned=true` on the new Section, no separate flag needed on
    /// this request. Defaults to false so every existing call site
    /// (plain "Neuer Abschnitt" in the Scripting tool) is unaffected.
    func createSection(projectId: String, name: String, sortOrder: Int, startInPostproduction: Bool = false) async throws -> SceneSection {
        var req = try await authorizedRequest("projects/\(projectId)/sections", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let name: String; let sort_order: Int; let start_in_postproduction: Bool }
        req.httpBody = try encoder.encode(Body(name: name, sort_order: sortOrder, start_in_postproduction: startInPostproduction))
        return try await send(req)
    }

    func patchSection(
        _ id: String, name: String? = nil, sortOrder: Int? = nil,
        shootDate: Date? = nil, locationAddress: String? = nil, locationLat: Double? = nil, locationLng: Double? = nil,
        clearLocation: Bool = false,
        clientName: String? = nil,
        addProjectInfo: Bool = false, removeProjectInfo: Bool = false,
        clearThumbnail: Bool = false
    ) async throws -> SceneSection {
        var req = try await authorizedRequest("sections/\(id)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable {
            let name: String?; let sort_order: Int?
            let shoot_date: Date?; let location_address: String?; let location_lat: Double?; let location_lng: Double?
            let clear_location: Bool
            let client_name: String?
            let add_project_info: Bool; let remove_project_info: Bool
            let clear_thumbnail: Bool
        }
        req.httpBody = try encoder.encode(Body(
            name: name, sort_order: sortOrder,
            shoot_date: shootDate, location_address: locationAddress, location_lat: locationLat, location_lng: locationLng,
            clear_location: clearLocation,
            client_name: clientName,
            add_project_info: addProjectInfo, remove_project_info: removeProjectInfo,
            clear_thumbnail: clearThumbnail
        ))
        return try await send(req)
    }

    #if canImport(UIKit)
    /// 2026-09-11 — manual shotlist-tile cover (web-parity, see
    /// Section.thumbnail_url's own backend doc comment). Mirrors
    /// uploadSceneImage exactly (same multipart shape, same "file" field).
    func uploadSectionThumbnail(sectionId: String, image: UIImage) async throws -> SceneSection {
        guard let jpegData = image.jpegData(compressionQuality: 0.85) else {
            throw APIError.network(URLError(.cannotCreateFile))
        }
        var req = try await authorizedRequest("sections/\(sectionId)/thumbnail", method: "POST")
        let boundary = "Boundary-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"thumbnail.jpg\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
        body.append(jpegData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        return try await send(req)
    }
    #endif

    func deleteSection(_ id: String) async throws {
        let req = try await authorizedRequest("sections/\(id)", method: "DELETE")
        try await sendNoContent(req)
    }

    /// #11 Schritt 5 (Postproduction-Tracking) — die bestaetigte Aktion
    /// hinter dem "Alle Szenen im Kasten? Ab in die Postproduction?"-Dialog.
    func sendSectionToPostproduction(_ id: String) async throws -> SceneSection {
        let req = try await authorizedRequest("sections/\(id)/send-to-postproduction", method: "POST")
        return try await send(req)
    }

    /// #11 Schritt 6 — Status von jeder Rolle aenderbar, Deadline nur ab
    /// "projektleiter" (2026-07-19, Lino's finale Rollen-Spezifikation),
    /// serverseitig durchgesetzt (siehe Backend-Kommentar auf
    /// patch_section_postproduction). `clearDeadline` und
    /// `deadline` sind bewusst getrennt (nicht einfach `deadline: nil`),
    /// gleiches "clear-Flag"-Muster wie patchProject/patchSection sonst
    /// auch — sonst liesse sich "Feld nicht anfassen" nicht von "Feld
    /// leeren" unterscheiden.
    func patchSectionPostproduction(
        _ id: String, status: PostproductionStatus? = nil, deadline: Date? = nil, clearDeadline: Bool = false
    ) async throws -> SceneSection {
        var req = try await authorizedRequest("sections/\(id)/postproduction", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let status: PostproductionStatus?; let deadline: Date?; let clear_deadline: Bool }
        req.httpBody = try encoder.encode(Body(status: status, deadline: deadline, clear_deadline: clearDeadline))
        return try await send(req)
    }

    /// 2026-08-31 — shared Mark-Clip timecode session (fps + camera-sync
    /// offset), see SceneSection.timecodeFps's own doc comment. `fps: nil`
    /// clears it (stop/reset); `offsetSeconds` defaults to 0 for a plain
    /// framerate pick, a real calibrated value only ever comes from the
    /// camera-based "Start Rec-Markers" sync sheet.
    func patchSectionTimecode(_ id: String, fps: Double?, offsetSeconds: Double = 0) async throws -> SceneSection {
        var req = try await authorizedRequest("sections/\(id)/timecode", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let fps: Double?; let offset_seconds: Double }
        req.httpBody = try encoder.encode(Body(fps: fps, offset_seconds: offsetSeconds))
        return try await send(req)
    }

    // MARK: - Videos (#11 Schritt 7)

    func listVideos(sectionId: String) async throws -> [Video] {
        let req = try await authorizedRequest("sections/\(sectionId)/videos")
        return try await send(req)
    }

    func createVideo(sectionId: String, title: String = "Video", sortOrder: Int = 0) async throws -> Video {
        var req = try await authorizedRequest("sections/\(sectionId)/videos", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let title: String; let sort_order: Int }
        req.httpBody = try encoder.encode(Body(title: title, sort_order: sortOrder))
        return try await send(req)
    }

    func deleteVideo(_ id: String) async throws {
        let req = try await authorizedRequest("videos/\(id)", method: "DELETE")
        try await sendNoContent(req)
    }

    /// 2026-07-21, #284 — a Video's own title (distinct from its enclosing
    /// Section's name/postproduction status/deadline, which stay on
    /// patchSectionPostproduction above). Matches backend's
    /// `PATCH /videos/{id}` (VideoPatch: title, sort_order).
    /// 2026-08-08 — `assigneeId`/`clearAssignee` added (web's #427/#428,
    /// ported): same clear-vs-untouched escape hatch as
    /// TodoItemPatch/ScenePatch's own assignee fields — a plain nil
    /// `assigneeId` means "don't touch it", `clearAssignee: true` means
    /// "unassign", a non-nil `assigneeId` means "assign to this person".
    func patchVideo(
        _ id: String, title: String? = nil, sortOrder: Int? = nil,
        assigneeId: String? = nil, clearAssignee: Bool = false
    ) async throws -> Video {
        var req = try await authorizedRequest("videos/\(id)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let title: String?; let sort_order: Int?; let assignee_id: String?; let clear_assignee: Bool }
        req.httpBody = try encoder.encode(Body(title: title, sort_order: sortOrder, assignee_id: assigneeId, clear_assignee: clearAssignee))
        return try await send(req)
    }

    /// 2026-11-16 — `PATCH /videos/{id}` with `{"platforms": [...]}` (`[]` removes all; the
    /// backend keeps the old single `platform` field = the first one).
    func patchVideoPlatforms(_ id: String, platforms: [String]) async throws -> Video {
        var req = try await authorizedRequest("videos/\(id)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let platforms: [String] }
        req.httpBody = try encoder.encode(Body(platforms: platforms))
        return try await send(req)
    }

    /// 2026-11-24 (audit #5) — `sizeBytes`: the file's exact size; the server checks it against the limits
    /// (413 upload_too_large / storage_limit_reached) and signs the R2 PUT for exactly this Content-Length.
    func createVideoVersion(videoId: String, filename: String, contentType: String, sizeBytes: Int64? = nil) async throws -> VideoVersion {
        var req = try await authorizedRequest("videos/\(videoId)/versions", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let original_filename: String; let content_type: String; let size_bytes: Int64? }
        req.httpBody = try encoder.encode(Body(original_filename: filename, content_type: contentType, size_bytes: sizeBytes))
        return try await send(req)
    }

    /// Direct device -> R2 PUT (bypasses this API entirely, see
    /// create_video_version's presigned_upload_url) — plain URLRequest, no
    /// Authorization header (an external R2 URL neither needs nor accepts
    /// the Subshot Bearer token). `upload(for:fromFile:)` (not a body-Data
    /// request) so a large video file streams from disk instead of sitting
    /// fully loaded in memory.
    func uploadVideoFile(to presignedURL: URL, fileURL: URL, contentType: String) async throws {
        var req = URLRequest(url: presignedURL)
        req.httpMethod = "PUT"
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        // exactly the size announced with size_bytes (the presigned URL is signed for it)
        if let size = UploadLimitProblem.fileSize(fileURL) { req.setValue(String(size), forHTTPHeaderField: "Content-Length") }
        let (_, response) = try await URLSession.shared.upload(for: req, fromFile: fileURL)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw APIError.server(status: (response as? HTTPURLResponse)?.statusCode ?? 0, message: "R2 upload failed")
        }
    }

    func completeVideoVersion(_ id: String, fileSizeBytes: Int?, durationSeconds: Double?) async throws -> VideoVersion {
        var req = try await authorizedRequest("video-versions/\(id)/complete", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let file_size_bytes: Int?; let duration_seconds: Double? }
        req.httpBody = try encoder.encode(Body(file_size_bytes: fileSizeBytes, duration_seconds: durationSeconds))
        return try await send(req)
    }

    /// 2026-09-25 — PATCH /video-versions/{id}/stage (web: api.setVideoVersionStage).
    /// The response is NOT presigned (no playback/thumbnail URLs) — callers
    /// merge only `postStage` into their existing version, never replace it.
    func setVideoVersionStage(_ id: String, stage: String) async throws -> VideoVersion {
        var req = try await authorizedRequest("video-versions/\(id)/stage", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let stage: String }
        req.httpBody = try encoder.encode(Body(stage: stage))
        return try await send(req)
    }

    func deleteVideoVersion(_ id: String) async throws {
        let req = try await authorizedRequest("video-versions/\(id)", method: "DELETE")
        try await sendNoContent(req)
    }

    // MARK: - Referenz-/"Scribble"-Video (2026-09-08, moved to per-Section
    // 2026-09-10 — "jede shotlist hat aber ihr eigenes scribble video!", then
    // 2026-09-11 same day — multi-video, "man soll mehrere scribble videos
    // hochladen können" — several per Shotlist now (web-parity, see
    // ReferenceVideoBlock.tsx). Gleicher presign-then-complete Ablauf wie
    // Video-Versionen oben, ohne Versionierung; jeder Call adressiert jetzt
    // eine eigene Video-id statt die Section.

    func createReferenceVideo(sectionId: String, filename: String, contentType: String) async throws -> ReferenceVideoUpload {
        var req = try await authorizedRequest("sections/\(sectionId)/reference-videos", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let original_filename: String; let content_type: String }
        req.httpBody = try encoder.encode(Body(original_filename: filename, content_type: contentType))
        return try await send(req)
    }

    /// 2026-09-11 (same day, Lino: "man muss mit den 3 punkten auf dem
    /// scribble video ein video ersetzen können") — swaps an existing row's
    /// content in place (same id/sort_order/V-label) instead of delete +
    /// re-upload, which would land the replacement at the end of the grid.
    func replaceReferenceVideo(videoId: String, filename: String, contentType: String) async throws -> ReferenceVideoUpload {
        var req = try await authorizedRequest("reference-videos/\(videoId)/replace", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let original_filename: String; let content_type: String }
        req.httpBody = try encoder.encode(Body(original_filename: filename, content_type: contentType))
        return try await send(req)
    }

    func completeReferenceVideo(videoId: String, durationSeconds: Double?, aspectRatio: Double? = nil) async throws -> ReferenceVideo {
        var req = try await authorizedRequest("reference-videos/\(videoId)/complete", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let duration_seconds: Double?; let aspect_ratio: Double? }
        req.httpBody = try encoder.encode(Body(duration_seconds: durationSeconds, aspect_ratio: aspectRatio))
        return try await send(req)
    }

    func deleteReferenceVideo(videoId: String) async throws {
        let req = try await authorizedRequest("reference-videos/\(videoId)", method: "DELETE")
        try await sendNoContent(req)
    }

    /// 2026-09-11 (same day, Lino: "man muss aber die videos in der
    /// reihenfolge verschieben können wenn man in der web app oder ios app
    /// ist") — drag-to-reorder, same "send the whole final order at once"
    /// shape web's reorderReferenceVideos uses.
    func reorderReferenceVideos(sectionId: String, orderedVideoIds: [String]) async throws -> [ReferenceVideo] {
        var req = try await authorizedRequest("sections/\(sectionId)/reference-videos/reorder", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let ordered_video_ids: [String] }
        req.httpBody = try encoder.encode(Body(ordered_video_ids: orderedVideoIds))
        return try await send(req)
    }

    func createVideoComment(versionId: String, timestampSeconds: Double, authorName: String, comment: String) async throws -> VideoComment {
        var req = try await authorizedRequest("video-versions/\(versionId)/comments", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let timestamp_seconds: Double; let author_name: String; let comment: String }
        req.httpBody = try encoder.encode(Body(timestamp_seconds: timestampSeconds, author_name: authorName, comment: comment))
        return try await send(req)
    }

    func deleteVideoComment(_ id: String) async throws {
        let req = try await authorizedRequest("video-comments/\(id)", method: "DELETE")
        try await sendNoContent(req)
    }

    /// 2026-07-21, #284 — the resolved/open checkbox on a video comment
    /// (mirrors web's VideoReviewModal.toggleResolved, PATCH
    /// /video-comments/{id} with {status: "open"|"resolved"}). Any
    /// project member may toggle this (not gated to editor+/admin the
    /// way title/deadline are).
    func patchVideoCommentStatus(_ id: String, status: String) async throws -> VideoComment {
        var req = try await authorizedRequest("video-comments/\(id)", method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable { let status: String }
        req.httpBody = try encoder.encode(Body(status: status))
        return try await send(req)
    }

    // MARK: - Geocoding

    struct GeocodeSuggestion: Decodable {
        let display_name: String
        let lat: Double?
        let lng: Double?
        let place_id: String?
    }

    struct GeocodeResolved: Decodable {
        let display_name: String
        let lat: Double
        let lng: Double
    }

    /// Same Google-Places-backed (Nominatim-fallback) search the web app
    /// uses, see app/mapping.py's geocode_search doc comment — replaces the
    /// iOS app's old on-device MKLocalSearchCompleter (Apple Maps data has
    /// near-zero business/POI coverage, the actual "Adresssuche funktioniert
    /// nicht" complaint). `sessionToken` should be one UUID reused across
    /// every keystroke of a single search and passed again to
    /// geocodeResolve on pick, then replaced — see LocationSearchCompleter.
    func geocodeSearch(query: String, sessionToken: String) async throws -> [GeocodeSuggestion] {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        let token = sessionToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? sessionToken
        let req = try await authorizedRequest("geocode/search?q=\(q)&session_token=\(token)")
        return try await send(req)
    }

    /// Resolves a Google Autocomplete suggestion's place_id into an address +
    /// coordinates (the Nominatim path already carries coordinates inline,
    /// see LocationSearch.resolve — this is only called for a Google pick).
    func geocodeResolve(placeId: String, sessionToken: String) async throws -> GeocodeResolved {
        let id = placeId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? placeId
        let token = sessionToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? sessionToken
        let req = try await authorizedRequest("geocode/resolve?place_id=\(id)&session_token=\(token)")
        return try await send(req)
    }

    // MARK: - Notifications

    func notifications(unreadOnly: Bool = true) async throws -> [AppNotification] {
        let req = try await authorizedRequest("me/notifications?unread_only=\(unreadOnly)")
        return try await send(req)
    }

    func markNotificationRead(_ id: String) async throws -> AppNotification {
        let req = try await authorizedRequest("me/notifications/\(id)/read", method: "POST")
        return try await send(req)
    }

    func markAllNotificationsRead() async throws {
        let req = try await authorizedRequest("me/notifications/read-all", method: "POST")
        try await sendNoContent(req)
    }

    // MARK: - Todo Sidebar

    /// Powers TodoSidebarSheet (#412) — mirrors web's TodoSidebar.tsx /
    /// GET /me/todo-sidebar exactly: open TodoItems assigned to the current
    /// user plus postproduction video deadlines, both cross-project.
    func todoSidebar() async throws -> TodoSidebarData {
        let req = try await authorizedRequest("me/todo-sidebar")
        return try await send(req)
    }
}

private extension JSONDecoder.DateDecodingStrategy {
    /// The backend emits e.g. "2026-07-07T17:04:43.435429Z" — standard
    /// `.iso8601` can't parse the fractional seconds, so use a formatter that can.
    static var iso8601WithFractionalSeconds: JSONDecoder.DateDecodingStrategy {
        .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: string) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            if let date = formatter.date(from: string) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date: \(string)")
        }
    }
}
