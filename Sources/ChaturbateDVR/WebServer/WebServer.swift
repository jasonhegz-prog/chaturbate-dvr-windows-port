import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Network)
import Network
#endif

/// A minimal embedded HTTP server that exposes a read/control interface
/// for monitoring channels and toggling pause/resume from a remote device.
struct WebRequest: Sendable {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]   // lower-cased names
    let body: Data

    func jsonBody() -> [String: Any]? {
        guard !body.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }
}

struct WebResponse: Sendable {
    var status: Int = 200
    var contentType: String = "application/json"
    var body: Data

    static func json(_ object: Any, status: Int = 200) -> WebResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return WebResponse(status: status, contentType: "application/json", body: data)
    }
    static func ok() -> WebResponse { .json(["ok": true]) }
    static func error(_ message: String, status: Int = 400) -> WebResponse {
        .json(["ok": false, "error": message], status: status)
    }
}

#if canImport(Network)
typealias WebConnection = NWConnection
extension NWConnection {
    func sendFinal(_ data: Data) {
        send(content: data, contentContext: .finalMessage, isComplete: true,
             completion: .contentProcessed { [self] _ in cancel() })
    }
}
#else
typealias WebConnection = PortableConnection
#endif

final class WebServer {

    // MARK: - Action hooks (wired up by ChannelManager)

    var getChannelInfos: (() async -> [ChannelInfo])?
    var pauseAction:     ((String) async -> Void)?
    var resumeAction:    ((String) async -> Void)?
    var getThumbnailPath: ((String) async -> String?)?
    var getRecordingEnabled: (() async -> Bool)?
    var setRecordingEnabled: ((Bool) async -> Void)?
    var requestManualRecordingAction: ((String) async -> Void)?
    var stopRecordingAction: ((String) async -> Void)?
    var toggleAutoRecordAction: ((String) async -> Void)?
    var getRecordingQueueSnapshot: (() async -> RecordingCoordinator.QueueSnapshot)?
    var applyManualRecordingQueueAction: ((ManualRecordingQueuePlan) async -> Void)?
    var updateMaxConcurrentRecordingsAction: ((Int) async -> Void)?
    /// Desktop (Windows/Linux) builds: custom landing page and admin API (channels, settings, login).
    var rootHTMLProvider: (() -> String)?
    var adminHandler: ((WebRequest) async -> WebResponse?)?

    // MARK: - Private state

#if canImport(Network)
    private var listener: NWListener?
    private let serverQueue = DispatchQueue(label: "com.chaturbatedvr.webserver", qos: .utility)

    // MARK: - Lifecycle

    func start(port: UInt16) throws {
        stop()
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw WebServerError.invalidPort
        }
        let l = try NWListener(using: params, on: nwPort)
        l.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        l.stateUpdateHandler = { state in
            switch state {
            case .failed(let err):
                Task { await FileLogger.shared.log("[webserver] listener error: \(err)", level: "WARN") }
            case .ready:
                Task { await FileLogger.shared.log("[webserver] listening on port \(port)") }
            default:
                break
            }
        }
        l.start(queue: serverQueue)
        listener = l
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: - Connection handling

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: serverQueue)
        receive(from: connection)
    }

    private func receive(from connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let data, !data.isEmpty else { connection.cancel(); return }
            self?.dispatch(data: data, connection: connection)
        }
    }
#else
    private let portableServer = PortableTCPServer()
    private var activePort: UInt16 = 0

    // MARK: - Lifecycle

    func start(port: UInt16) throws {
        stop()
        portableServer.onConnection = { [weak self] connection in
            guard var data = connection.receive(maximumLength: 65_536), !data.isEmpty else { connection.close(); return }
            // Read the rest of a request body (settings / login posts) when it did not arrive in one packet.
            if let total = Self.expectedTotalLength(of: data), total <= 2_000_000 {
                while data.count < total, let more = connection.receive(maximumLength: 65_536), !more.isEmpty {
                    data.append(more)
                }
            }
            self?.dispatch(data: data, connection: connection)
        }
        activePort = port
        // Desktop build: loopback only. Other devices on the network cannot reach the control API.
        try portableServer.start(port: port, loopbackOnly: true)
        Task { await FileLogger.shared.log("[webserver] listening on port \(port)") }
    }

    func stop() {
        portableServer.stop()
    }
#endif

    private func dispatch(data: Data, connection: WebConnection) {
        guard let request = Self.parseRequest(data) else {
            send404(connection: connection); return
        }

        #if !canImport(Network)
        // Desktop build: the server only listens on the loopback interface. Still guard against
        // DNS-rebinding (unexpected Host) and cross-site requests (browser Origin / missing marker header).
        if let rejection = Self.securityRejection(for: request, port: activePort) {
            sendResponse(status: 403, contentType: "text/plain", body: Data(rejection.utf8), connection: connection)
            return
        }
        #endif

        Task { [weak self] in
            await self?.route(request: request, connection: connection)
        }
    }

    static func parseRequest(_ data: Data) -> WebRequest? {
        let separator = Data("\r\n\r\n".utf8)
        let headEnd = data.range(of: separator)
        let headData = headEnd.map { data.subdata(in: data.startIndex..<$0.lowerBound) } ?? data
        let body = headEnd.map { data.subdata(in: $0.upperBound..<data.endIndex) } ?? Data()
        guard let head = String(data: headData, encoding: .utf8) else { return nil }

        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let requestLine = lines.removeFirst()
        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let pathAndQuery = rawPath.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(pathAndQuery.first ?? "")
        var query: [String: String] = [:]
        if pathAndQuery.count > 1 {
            for pair in pathAndQuery[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                let value = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
                query[key] = value
            }
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        return WebRequest(method: method, path: path, query: query, headers: headers, body: body)
    }

    /// Declared body length of a request whose head has been received (for multi-read request bodies).
    static func expectedTotalLength(of data: Data) -> Int? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headEnd = data.range(of: separator),
              let head = String(data: data.subdata(in: data.startIndex..<headEnd.lowerBound), encoding: .utf8) else { return nil }
        var contentLength = 0
        for line in head.components(separatedBy: "\r\n").dropFirst() {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                contentLength = Int(lower.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        return headEnd.upperBound - data.startIndex + contentLength
    }

    static func securityRejection(for request: WebRequest, port: UInt16) -> String? {
        let allowedHosts: Set<String> = ["127.0.0.1:\(port)", "localhost:\(port)", "[::1]:\(port)"]
        guard let host = request.headers["host"]?.lowercased(), allowedHosts.contains(host) else {
            return "Forbidden: unexpected Host header"
        }
        if let origin = request.headers["origin"], !origin.isEmpty {
            let originHost = origin.replacingOccurrences(of: "http://", with: "").lowercased()
            guard allowedHosts.contains(originHost) else { return "Forbidden: cross-origin request" }
        }
        if request.method != "GET" && request.method != "HEAD" {
            guard request.headers["x-dvr-client"] == "1" else { return "Forbidden: missing client header" }
        }
        return nil
    }

    // MARK: - Routing

    private func route(request: WebRequest, connection: WebConnection) async {
        let method = request.method
        let path = request.path
        switch (method, path) {

        case ("GET", "/"):
            sendHTML(rootHTMLProvider?() ?? Self.dashboardHTML, connection: connection)

        case ("GET", "/manifest.json"):
            sendJSON(Self.manifestJSON, connection: connection)

        case ("GET", "/api/channels"):
            let infos = (await getChannelInfos?()) ?? []
            let recEnabled = (await getRecordingEnabled?()) ?? true
            sendChannelsJSON(infos, recordingEnabled: recEnabled, connection: connection)

        case ("POST", "/api/recording/enable"):
            await setRecordingEnabled?(true)
            sendJSON(#"{"ok":true,"recordingEnabled":true}"#, connection: connection)

        case ("POST", "/api/recording/disable"):
            await setRecordingEnabled?(false)
            sendJSON(#"{"ok":true,"recordingEnabled":false}"#, connection: connection)

        case ("POST", _) where path.hasPrefix("/api/channels/"):
            let rest = String(path.dropFirst("/api/channels/".count))
            if rest.hasSuffix("/pause") {
                let username = decoded(String(rest.dropLast(6)))
                await pauseAction?(username)
                sendJSON(#"{"ok":true}"#, connection: connection)
            } else if rest.hasSuffix("/resume") {
                let username = decoded(String(rest.dropLast(7)))
                await resumeAction?(username)
                sendJSON(#"{"ok":true}"#, connection: connection)
            } else if rest.hasSuffix("/manual-record") {
                let username = decoded(String(rest.dropLast(14)))
                await requestManualRecordingAction?(username)
                sendJSON(#"{"ok":true}"#, connection: connection)
            } else if rest.hasSuffix("/stop") {
                let username = decoded(String(rest.dropLast(5)))
                await stopRecordingAction?(username)
                sendJSON(#"{"ok":true}"#, connection: connection)
            } else if rest.hasSuffix("/toggle-auto-record") {
                let username = decoded(String(rest.dropLast(19)))
                await toggleAutoRecordAction?(username)
                sendJSON(#"{"ok":true}"#, connection: connection)
            } else {
                send404(connection: connection)
            }

        case ("GET", _) where path.hasPrefix("/thumbnails/"):
            let username = decoded(String(path.dropFirst("/thumbnails/".count)))
            if let thumbPath = await getThumbnailPath?(username),
               let imgData = try? Data(contentsOf: URL(fileURLWithPath: thumbPath)) {
                sendResponse(status: 200, contentType: "image/jpeg",
                             cacheControl: "max-age=30", body: imgData, connection: connection)
            } else {
                send404(connection: connection)
            }

        case ("GET", "/api/recording-queue/snapshot"):
            if let snapshot = await getRecordingQueueSnapshot?() {
                sendJSON(encodeJSON(snapshot), connection: connection)
            } else {
                sendJSON(#"{"recordingEnabled":true,"maxConcurrent":1,"activeUsernames":[],"waitingUsernames":[]}"#, connection: connection)
            }

        case ("POST", "/api/recording-queue/apply"):
            // Parse request body for queue plan
            if let plan = parseQueuePlanFromRequest(connection) {
                await applyManualRecordingQueueAction?(plan)
                sendJSON(#"{"ok":true}"#, connection: connection)
            } else {
                sendJSON(#"{"ok":false,"error":"Invalid request body"}"#, connection: connection)
            }

        case ("POST", _) where path.hasPrefix("/api/recording-queue/max-concurrent/"):
            let maxStr = String(path.dropFirst("/api/recording-queue/max-concurrent/".count))
            if let max = Int(maxStr), max >= 1 && max <= 12 {
                await updateMaxConcurrentRecordingsAction?(max)
                sendJSON(#"{"ok":true}"#, connection: connection)
            } else {
                sendJSON(#"{"ok":false,"error":"Invalid max concurrent value"}"#, connection: connection)
            }

        default:
            if let admin = adminHandler, let response = await admin(request) {
                sendResponse(status: response.status, contentType: response.contentType, body: response.body, connection: connection)
            } else {
                send404(connection: connection)
            }
        }
    }

    // MARK: - JSON serialisation

    private func sendChannelsJSON(_ infos: [ChannelInfo], recordingEnabled: Bool, connection: WebConnection) {
        struct Row: Encodable {
            let username: String
            let isOnline: Bool
            let isAutoRecordEnabled: Bool
            let isRecording: Bool
            let isActivelyRecording: Bool
            let isManualRecording: Bool
            let isWaiting: Bool
            let duration: String
            let filesize: String
            let streamedAt: String?
            let lastOnlineAt: String?
            let hasThumbnail: Bool
            let isNoPersonDetected: Bool
            let noPersonDurationSeconds: Int
        }
        struct Response: Encodable {
            let recordingEnabled: Bool
            let channels: [Row]
        }
        let rows = infos.map { i in
            Row(
                username: i.username,
                isOnline: i.isOnline,
                isAutoRecordEnabled: i.isAutoRecordEnabled,
                isRecording: (i.isOnline && i.isAutoRecordEnabled && !i.isWaitingForRecordingSlot) && recordingEnabled,
                isActivelyRecording: i.isActivelyRecording && recordingEnabled,
                isManualRecording: i.isManualRecording,
                isWaiting: i.isWaitingForRecordingSlot,
                duration: i.duration,
                filesize: i.filesize,
                streamedAt: i.streamedAt,
                lastOnlineAt: i.lastOnlineAt,
                hasThumbnail: i.thumbnailPath != nil,
                isNoPersonDetected: i.isNoPersonDetected,
                noPersonDurationSeconds: i.noPersonDurationSeconds
            )
        }
        let response = Response(recordingEnabled: recordingEnabled, channels: rows)
        let body = (try? JSONEncoder().encode(response)) ?? Data(#"{"recordingEnabled":true,"channels":[]}"#.utf8)
        sendResponse(status: 200, contentType: "application/json", body: body, connection: connection)
    }

    private func encodeJSON<T: Encodable>(_ value: T) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json
    }

    private func parseQueuePlanFromRequest(_ connection: WebConnection) -> ManualRecordingQueuePlan? {
        // For now, this is a placeholder. In a full implementation, we'd parse the request body.
        // Since we're using a simple raw socket approach, this would need the connection data.
        return nil
    }

    // MARK: - Response helpers

    private func sendHTML(_ html: String, connection: WebConnection) {
        sendResponse(status: 200, contentType: "text/html; charset=utf-8",
                     body: Data(html.utf8), connection: connection)
    }

    private func sendJSON(_ json: String, connection: WebConnection) {
        sendResponse(status: 200, contentType: "application/json",
                     body: Data(json.utf8), connection: connection)
    }

    private func send404(connection: WebConnection) {
        sendResponse(status: 404, contentType: "text/plain",
                     body: Data("Not Found".utf8), connection: connection)
    }

    private func sendResponse(
        status: Int,
        contentType: String,
        cacheControl: String = "no-store",
        body: Data,
        connection: WebConnection
    ) {
        let statusText: String
        switch status {
        case 200: statusText = "OK"
        case 403: statusText = "Forbidden"
        case 400: statusText = "Bad Request"
        case 404: statusText = "Not Found"
        default:  statusText = "Error"
        }
        let header =
            "HTTP/1.1 \(status) \(statusText)\r\n" +
            "Content-Type: \(contentType)\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "Cache-Control: \(cacheControl)\r\n" +
            "Connection: close\r\n" +
            "Access-Control-Allow-Origin: *\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        // Close per-request sockets so they do not linger under frequent polling.
        connection.sendFinal(response)
    }

    private func decoded(_ s: String) -> String {
        s.removingPercentEncoding ?? s
    }

    // MARK: - Error

    enum WebServerError: Error {
        case invalidPort
    }
}

// MARK: - Dashboard HTML

extension WebServer {
    // swiftlint:disable line_length
    
    static var dashboardHTML: String {
        loadDashboardHTML()
    }

    private static func loadDashboardHTML() -> String {
        // Try to load from bundle (when running as built app)
        // First try the standard resource path
        if let bundlePath = Bundle.main.path(forResource: "dashboard", ofType: "html"),
           let content = try? String(contentsOfFile: bundlePath, encoding: .utf8) {
            return content
        }
        
        // Try from WebServer subdirectory if it exists within bundle resources
        if let bundleResourcePath = Bundle.main.resourcePath {
            let webServerPath = bundleResourcePath + "/WebServer/dashboard.html"
            if let content = try? String(contentsOfFile: webServerPath, encoding: .utf8) {
                return content
            }
        }
        
        // Fallback: try to load from source directory (during development)
        let fileManager = FileManager.default
        
        var possiblePaths: [String] = []
        
        // Get the executable path and work backwards
        if let execPath = CommandLine.arguments.first {
            let execURL = URL(fileURLWithPath: execPath)
            
            // Try parent directories up to 8 levels (for packaged apps in dist/)
            var current = execURL
            for _ in 0..<8 {
                let sourcePath = current.appendingPathComponent("Sources/ChaturbateDVR/WebServer/dashboard.html").path
                possiblePaths.append(sourcePath)
                current = current.deletingLastPathComponent()
            }
        }
        
        // Try from current working directory
        let cwd = fileManager.currentDirectoryPath
        possiblePaths.append(cwd + "/Sources/ChaturbateDVR/WebServer/dashboard.html")
        possiblePaths.append(cwd + "/dashboard.html")
        
        // Try from known development paths
        if let home = ProcessInfo.processInfo.environment["HOME"] {
            let devPath = home + "/Developer/chaturbate-dvr/Sources/ChaturbateDVR/WebServer/dashboard.html"
            possiblePaths.append(devPath)
        }
        
        // Check each path
        for path in possiblePaths {
            if fileManager.fileExists(atPath: path),
               let content = try? String(contentsOfFile: path, encoding: .utf8) {
                return content
            }
        }
        
        // Final fallback: minimal inline version if file not found
        let msg = "Dashboard file not found. Tried:\n" + possiblePaths.map { "  • \($0)" }.joined(separator: "\n")
        Task { await FileLogger.shared.log(msg, level: "WARN") }
        
        return """
<!DOCTYPE html>
<html>
<head><meta charset="UTF-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>ChaturbateDVR</title>
<style>body{font-family:sans-serif;background:#0f0f0f;color:#e5e5e5;margin:0}
header{background:#1a1a1a;padding:20px;border-bottom:1px solid #333}h1{margin:0;font-size:24px}
.note{margin:20px;padding:20px;background:#1a1a1a;border-radius:8px}
</style></head>
<body>
<header><h1>ChaturbateDVR</h1></header>
<div class="note">
<h2>Dashboard file not found</h2>
<p>Check the app logs for paths that were tried.</p>
<p>The file should be at: Sources/ChaturbateDVR/WebServer/dashboard.html</p>
</div>
</body></html>
"""
    }
    // swiftlint:enable line_length

    static let manifestJSON: String = """
{
  "name": "ChaturbateDVR",
  "short_name": "DVR",
  "description": "Monitor and control Chaturbate stream recordings",
  "start_url": "/",
  "scope": "/",
  "display": "standalone",
  "theme_color": "#0f0f0f",
  "background_color": "#1a1a1a",
  "icons": [
    {
      "src": "data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 192 192'><rect fill='%230f0f0f' width='192' height='192'/><circle cx='96' cy='96' r='72' fill='%23a78bfa'/><polygon points='80,64 128,96 80,128' fill='%230f0f0f'/></svg>",
      "sizes": "192x192",
      "type": "image/svg+xml"
    },
    {
      "src": "data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 512 512'><rect fill='%230f0f0f' width='512' height='512'/><circle cx='256' cy='256' r='192' fill='%23a78bfa'/><polygon points='213,170 341,256 213,342' fill='%230f0f0f'/></svg>",
      "sizes": "512x512",
      "type": "image/svg+xml"
    }
  ]
}
"""
}

// MARK: - ManualRecordingQueuePlan

struct ManualRecordingQueuePlan: Decodable {
    let waitingOrder: [String]
    let rotateOutRecordings: [String]
    let releaseHoldAfterApply: Bool
}
