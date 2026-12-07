#if !canImport(AppKit)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Control API used by the Windows desktop GUI (the embedded web UI). Everything that the SwiftUI
/// screens do on macOS - add/remove channels, settings, login, folders - is reachable here.
/// All routes live under `/api/admin/` and are only served on the loopback interface.
extension ChannelManager {

    static let desktopUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    func handleAdminRequest(_ request: WebRequest) async -> WebResponse? {
        switch (request.method, request.path) {

        case ("GET", "/api/admin/state"):
            return .json(adminStateObject())

        case ("GET", "/api/admin/channel"):
            guard let username = request.query["username"], let info = await adminChannelInfo(username) else {
                return .error("Unknown channel", status: 404)
            }
            return .json(info)

        case ("POST", "/api/admin/channel/add"):
            guard let body = request.jsonBody(), let raw = body["username"] as? String else {
                return .error("username is required")
            }
            let usernames = Self.parseUsernames(raw)
            guard !usernames.isEmpty else { return .error("Enter a channel name or a chaturbate.com link") }
            var added: [String] = []
            var failures: [String: String] = [:]
            for name in usernames {
                var config = ChannelConfig(username: name)
                config.resolution = Self.intValue(body["resolution"]) ?? appConfig.resolution
                config.framerate = Self.intValue(body["framerate"]) ?? appConfig.framerate
                config.maxDuration = Self.intValue(body["maxDuration"]) ?? 0
                config.maxFilesize = Self.intValue(body["maxFilesize"]) ?? 0
                if let auto = body["autoRecord"] as? Bool { config.isAutoRecordEnabled = auto }
                do { added.append(try await createChannel(config: config)) }
                catch { failures[name] = error.localizedDescription }
            }
            if added.isEmpty, let first = failures.first {
                return .error(first.value)
            }
            return .json(["ok": true, "added": added, "failed": failures])

        case ("POST", "/api/admin/channel/delete"):
            guard let username = request.jsonBody()?["username"] as? String else { return .error("username is required") }
            await deleteChannel(username: username)
            return .ok()

        case ("POST", "/api/admin/settings"):
            guard let body = request.jsonBody() else { return .error("Invalid settings") }
            applyAdminSettings(body)
            saveAppConfig()
            return .json(adminStateObject())

        case ("POST", "/api/admin/auth"):
            guard let body = request.jsonBody() else { return .error("Invalid request") }
            var cookies: [String: String] = [:]
            if let header = body["cookieHeader"] as? String, !header.trimmingCharacters(in: .whitespaces).isEmpty {
                cookies = Self.parseCookieHeader(header)
            }
            if let v = (body["sessionid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { cookies["sessionid"] = v }
            if let v = (body["csrftoken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { cookies["csrftoken"] = v }
            guard !(cookies["sessionid"] ?? "").isEmpty, !(cookies["csrftoken"] ?? "").isEmpty else {
                return .error("Both the sessionid and csrftoken cookies are required")
            }
            let agent = (body["userAgent"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? Self.desktopUserAgent
            let username = (body["username"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            setInAppSession(cookies: cookies, userAgent: agent, username: username)
            return .json(adminStateObject())

        case ("POST", "/api/admin/logout"):
            signOutInAppSession()
            return .json(adminStateObject())

        case ("POST", "/api/admin/open-folder"):
            let path = (request.jsonBody()?["username"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let path {
                await openRecordingFolder(username: path)
            } else {
                let root = appConfig.getOutputPath()
                try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
                PlatformServices.open(URL(fileURLWithPath: root))
            }
            return .ok()

        case ("POST", "/api/admin/open-channel-page"):
            guard let username = request.jsonBody()?["username"] as? String else { return .error("username is required") }
            openChannelPage(username: username)
            return .ok()

        case ("POST", "/api/admin/import-followed"):
            do {
                let result = try await importFollowedChannels()
                return .json(["ok": true, "imported": result.imported, "skipped": result.skipped])
            } catch {
                return .error(error.localizedDescription)
            }

        case ("POST", "/api/admin/quit"):
            Task {
                await shutdownForTermination()
                exit(0)
            }
            return .ok()

        default:
            return nil
        }
    }

    // MARK: - State

    private func adminStateObject() -> [String: Any] {
        let ffmpeg = ToolLocator.ffmpeg()
        let ffprobe = ToolLocator.ffprobe()
        return [
            "ok": true,
            "version": AppBuildInfo.label,
            "platform": {
                #if os(Windows)
                return "windows"
                #else
                return "linux"
                #endif
            }(),
            "tools": [
                "ffmpeg": (ffmpeg as Any?) ?? NSNull(),
                "ffprobe": (ffprobe as Any?) ?? NSNull(),
            ],
            "auth": [
                "authenticated": appConfig.isAuthenticated(),
                "username": appConfig.loggedInUsername,
            ],
            "settings": [
                "outputDirectory": appConfig.outputDirectory,
                "effectiveOutputDirectory": appConfig.getOutputPath(),
                "resolution": appConfig.resolution,
                "framerate": appConfig.framerate,
                "interval": appConfig.interval,
                "maxDuration": appConfig.maxDuration,
                "maxFilesize": appConfig.maxFilesize,
                "maxConcurrentRecordings": appConfig.maxConcurrentRecordings,
                "maxConcurrentRequests": appConfig.maxConcurrentRequests,
                "singlePassRecordingEnabled": appConfig.singlePassRecordingEnabled,
                "recordingEnabled": appConfig.recordingEnabled,
                "webServerPort": appConfig.webServerPort,
            ],
        ]
    }

    private func adminChannelInfo(_ username: String) async -> [String: Any]? {
        guard let channel = channels[username] ?? channels.first(where: { $0.key.lowercased() == username.lowercased() })?.value else {
            return nil
        }
        let info = await channel.getInfo()
        return [
            "username": info.username,
            "filename": (info.filename as Any?) ?? NSNull(),
            "recordingsDirectory": info.recordingsDirectory,
            "recordings": Array(info.recordings.suffix(50)),
            "logs": Array(info.logs.suffix(200)),
            "duration": info.duration,
            "filesize": info.filesize,
        ]
    }

    // MARK: - Settings

    private func applyAdminSettings(_ body: [String: Any]) {
        if let v = body["outputDirectory"] as? String { appConfig.outputDirectory = v.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let v = Self.intValue(body["resolution"]), [240, 480, 720, 1080, 1440, 2160].contains(v) { appConfig.resolution = v }
        if let v = Self.intValue(body["framerate"]), [24, 30, 60].contains(v) { appConfig.framerate = v }
        if let v = Self.intValue(body["interval"]) { appConfig.interval = max(1, min(120, v)) }
        if let v = Self.intValue(body["maxDuration"]) { appConfig.maxDuration = max(0, v) }
        if let v = Self.intValue(body["maxFilesize"]) { appConfig.maxFilesize = max(0, v) }
        if let v = Self.intValue(body["maxConcurrentRecordings"]) { appConfig.maxConcurrentRecordings = max(0, min(64, v)) }
        if let v = Self.intValue(body["maxConcurrentRequests"]) { appConfig.maxConcurrentRequests = max(1, min(16, v)) }
        if let v = body["singlePassRecordingEnabled"] as? Bool { appConfig.singlePassRecordingEnabled = v }
        if let v = body["recordingEnabled"] as? Bool { appConfig.recordingEnabled = v }
    }

    // MARK: - Parsing helpers

    static func intValue(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let d = any as? Double { return Int(d) }
        if let s = any as? String { return Int(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    /// Accepts "name", "name1, name2", "@name" or full chaturbate.com links.
    static func parseUsernames(_ raw: String) -> [String] {
        var result: [String] = []
        let separators = CharacterSet(charactersIn: ",; \n\r\t")
        for token in raw.components(separatedBy: separators) where !token.isEmpty {
            var name = token
            if let url = URL(string: token), let host = url.host?.lowercased(), host.hasSuffix("chaturbate.com") {
                name = url.pathComponents.dropFirst().first { $0 != "/" && !$0.isEmpty } ?? ""
            }
            name = name.trimmingCharacters(in: CharacterSet(charactersIn: "@/ "))
            let cleaned = name.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
            if !cleaned.isEmpty, !result.contains(where: { $0.lowercased() == cleaned.lowercased() }) { result.append(cleaned) }
        }
        return result
    }

    static func parseCookieHeader(_ header: String) -> [String: String] {
        var cookies: [String: String] = [:]
        for part in header.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard kv.count == 2 else { continue }
            let name = kv[0].trimmingCharacters(in: .whitespaces)
            let value = kv[1].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { cookies[name] = value }
        }
        return cookies
    }
}
#endif
