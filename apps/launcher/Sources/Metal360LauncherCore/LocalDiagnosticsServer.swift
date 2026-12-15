// SPDX-License-Identifier: 0BSD

import Foundation
import Network
#if canImport(Darwin)
import Darwin
#endif

// MARK: - API Payloads

/// JSON-serializable snapshot of a single live headroom reading.
public struct LiveHeadroomSnapshot: Codable, Equatable, Sendable {
    public let totalCpuPct: Double
    public let hottestThreadCpuPct: Double
    public let vmHeadroomMultiplier: Double
    public let memoryFootprintMB: Double
    public let availableMemoryMB: Double
    public let thermalState: Int
    public let verdict: String

    public init(from sample: HeadroomSample) {
        self.totalCpuPct = sample.totalCpuPct
        self.hottestThreadCpuPct = sample.hottestThreadCpuPct
        self.vmHeadroomMultiplier = sample.vmHeadroomMultiplier
        self.memoryFootprintMB = sample.memoryFootprintMB
        self.availableMemoryMB = sample.availableMemoryMB
        self.thermalState = sample.thermalState
        self.verdict = sample.verdict.rawValue
    }
}

/// Live engine FPS (`rex_runtime_get_fps`) as served in `/api/headroom` (snake_case keys, as the engine names them).
public struct LiveFpsSnapshot: Codable, Equatable, Sendable {
    public let gameFps: Double
    public let displayFps: Double
    public let frameGenActive: Bool
    public let upscaleActive: Bool

    enum CodingKeys: String, CodingKey {
        case gameFps = "game_fps", displayFps = "display_fps"
        case frameGenActive = "frame_gen_active", upscaleActive = "upscale_active"
    }

    public init(from t: LiveFpsTelemetry) {
        gameFps = t.gameFps
        displayFps = t.displayFps
        frameGenActive = t.frameGenActive
        upscaleActive = t.upscaleActive
    }
}

/// JSON-serializable aggregated per-title headroom row parsed from `[headroom]` logs.
public struct TitleHeadroomSummary: Codable, Equatable, Sendable {
    public let titleID: String
    public let samples: Int
    public let avgHotThreadPct: Double
    public let p95HotThreadPct: Double
    public let medianVmHeadroom: Double
    public let peakMemoryMB: Double
    public let maxThermalState: Int
    public let verdict: String
}

/// Response payload for `GET /api/headroom`.
public struct HeadroomAPIResponse: Codable, Equatable, Sendable {
    public let timestamp: String
    public let live: LiveHeadroomSnapshot?
    /// Nil when no title is running or the engine does not export `rex_runtime_get_fps`.
    public let fps: LiveFpsSnapshot?
    public let titles: [TitleHeadroomSummary]
    public let summaryTableText: String?
    public let recentHeadroomLines: [String]
    public let recentShaderPrebuildLines: [String]
}

/// Response payload for `GET /api/health`.
public struct DiagnosticsHealthResponse: Codable, Equatable, Sendable {
    public let status: String
    public let version: String
}

/// Snapshot of the server's active connection details.
public struct LocalDiagnosticsServerStatus: Equatable, Sendable {
    public static let stopped = LocalDiagnosticsServerStatus(
        isRunning: false,
        port: 0,
        token: "",
        host: "127.0.0.1"
    )

    public let isRunning: Bool
    public let port: UInt16
    public let token: String
    public let host: String

    public init(isRunning: Bool, port: UInt16, token: String, host: String) {
        self.isRunning = isRunning
        self.port = port
        self.token = token
        self.host = host
    }

    public var urlString: String? {
        guard isRunning, port > 0, !token.isEmpty else { return nil }
        return "http://\(host):\(port)/?token=\(token)"
    }
}

/// Errors thrown when starting `LocalDiagnosticsServer`.
public enum LocalDiagnosticsServerError: Error, LocalizedError, Sendable {
    case failedToBind(String)
    case startTimedOut

    public var errorDescription: String? {
        switch self {
        case .failedToBind(let detail):
            return "Failed to bind diagnostics listener: \(detail)"
        case .startTimedOut:
            return "Timed out waiting for diagnostics listener to start."
        }
    }
}

// MARK: - LocalDiagnosticsServer

/// Progress of one `.m360` being pushed to this device over Wi-Fi.
public struct AssetTransferStatus: Equatable, Sendable {
    public enum Phase: Equatable, Sendable { case receiving, completed, failed(String) }
    public let filename: String
    public let bytesReceived: UInt64
    public let totalBytes: UInt64
    public let phase: Phase
}

/// Opt-in local Wi-Fi HTTP server built on `Network.framework` (`NWListener`).
///
/// Serves a live dark-mode headroom dashboard, JSON telemetry, and downloadable diagnostics
/// bundles, plus a streaming `.m360` upload receiver (`PUT /assets/<name>`, `GET /assets/list`) for
/// `metal360 push`. Every request is authenticated by a per-session 6-digit PIN
/// (`?token=` or `X-Metal360-Token`). Advertised over Bonjour as `_metal360-diag._tcp`.
/// Always OFF by default; callers must explicitly invoke `start(...)`.
public final class LocalDiagnosticsServer: @unchecked Sendable {
    public static let defaultPreferredPort: UInt16 = 8765
    public static let tokenHeaderName = "X-Metal360-Token"
    public static let bonjourServiceType = "_metal360-diag._tcp"

    /// Called (on the server queue) as an upload starts, advances, completes or fails.
    public var onTransferUpdate: (@Sendable (AssetTransferStatus) -> Void)?

    private let assetsDirectoryProvider: @Sendable () -> URL
    private var activeUploads: Set<String> = []
    private let diagnosticsProvider: @Sendable () -> DiagnosticLogStore?
    private let sampleProvider: @Sendable () -> HeadroomSample?
    private let fpsProvider: @Sendable () -> LiveFpsTelemetry?
    private let versionProvider: @Sendable () -> String
    private let queue = DispatchQueue(label: "metal360.local-diagnostics-server", qos: .userInitiated)
    private let stateLock = NSLock()

    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var running = false
    private var boundPort: UInt16 = 0
    private var sessionToken: String = ""
    private var boundHost: String = "127.0.0.1"

    public init(
        diagnosticsProvider: @escaping @Sendable () -> DiagnosticLogStore? = { DiagnosticLogStore.shared },
        sampleProvider: @escaping @Sendable () -> HeadroomSample? = { DeviceHeadroomMonitor.sampleNow() },
        fpsProvider: @escaping @Sendable () -> LiveFpsTelemetry? = { Metal360RuntimeBridge.shared.liveFpsTelemetry() },
        versionProvider: @escaping @Sendable () -> String = {
            (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0"
        },
        assetsDirectoryProvider: @escaping @Sendable () -> URL = { LocalDiagnosticsServer.defaultAssetsDirectory() }
    ) {
        self.assetsDirectoryProvider = assetsDirectoryProvider
        self.diagnosticsProvider = diagnosticsProvider
        self.sampleProvider = sampleProvider
        self.fpsProvider = fpsProvider
        self.versionProvider = versionProvider
    }

    deinit {
        stop()
    }

    /// `Documents/Metal360/Assets`, where the library scanner looks for `.m360` archives.
    public static func defaultAssetsDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("Metal360/Assets", isDirectory: true)
    }

    /// Current server status snapshot.
    public var status: LocalDiagnosticsServerStatus {
        stateLock.lock(); defer { stateLock.unlock() }
        return LocalDiagnosticsServerStatus(
            isRunning: running,
            port: boundPort,
            token: sessionToken,
            host: boundHost
        )
    }

    public var isRunning: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return running
    }

    /// Starts the HTTP listener on `preferredPort` (falling back to an ephemeral port if busy),
    /// generating a fresh 6-digit session PIN on every start.
    ///
    /// - Parameters:
    ///   - preferredPort: Port to attempt first (`0` for ephemeral, default `8765` with ephemeral fallback).
    ///   - loopbackOnly: When `true`, binds strictly to `127.0.0.1` (intended for local tests).
    @discardableResult
    public func start(
        preferredPort: UInt16 = defaultPreferredPort,
        loopbackOnly: Bool = false
    ) throws -> LocalDiagnosticsServerStatus {
        stop()

        let token = Self.generateSessionPIN()
        let attemptPorts: [UInt16] = preferredPort == 0 ? [0] : [preferredPort, 0]
        var lastError: Error = LocalDiagnosticsServerError.failedToBind("unknown error")

        for candidatePort in attemptPorts {
            do {
                let (startedListener, actualPort) = try startListener(
                    port: candidatePort,
                    loopbackOnly: loopbackOnly,
                    token: token
                )
                let host = loopbackOnly ? "127.0.0.1" : (Self.localWiFiIPv4Address() ?? "127.0.0.1")
                stateLock.lock()
                self.listener = startedListener
                self.boundPort = actualPort
                self.sessionToken = token
                self.boundHost = host
                self.running = true
                stateLock.unlock()
                diagnosticsProvider()?.log(
                    "local diagnostics server started on \(host):\(actualPort)",
                    category: "wifi-diag"
                )
                return status
            } catch {
                lastError = error
            }
        }

        throw lastError
    }

    /// Stops the listener, closes all active client connections, and releases the bound port.
    public func stop() {
        stateLock.lock()
        let oldListener = listener
        let connections = Array(activeConnections.values)
        let wasRunning = running
        listener = nil
        activeConnections.removeAll()
        running = false
        boundPort = 0
        sessionToken = ""
        stateLock.unlock()

        for conn in connections {
            conn.cancel()
        }

        if let oldListener {
            let cancelled = DispatchSemaphore(value: 0)
            let gate = OneShotSignal(cancelled)
            oldListener.stateUpdateHandler = { state in
                if case .cancelled = state {
                    gate.signalOnce()
                }
            }
            oldListener.cancel()
            _ = cancelled.wait(timeout: .now() + .seconds(1))
            oldListener.stateUpdateHandler = nil
            oldListener.newConnectionHandler = nil
        }

        if wasRunning {
            diagnosticsProvider()?.log("local diagnostics server stopped", category: "wifi-diag")
        }
    }

    // MARK: - Listener Setup

    private func startListener(
        port: UInt16,
        loopbackOnly: Bool,
        token: String
    ) throws -> (NWListener, UInt16) {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true

        let nwListener: NWListener
        if loopbackOnly {
            let nwPort: NWEndpoint.Port = (port == 0) ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
            nwListener = try NWListener(using: params)
        } else if port != 0, let nwPort = NWEndpoint.Port(rawValue: port) {
            nwListener = try NWListener(using: params, on: nwPort)
        } else {
            nwListener = try NWListener(using: params)
        }

        let readySem = DispatchSemaphore(value: 0)
        let gate = OneShotSignal(readySem)
        let resultBox = StartResultBox()

        nwListener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let resolvedPort = nwListener.port?.rawValue ?? 0
                if resolvedPort > 0 {
                    resultBox.set(.success(resolvedPort))
                } else {
                    resultBox.set(.failure(LocalDiagnosticsServerError.failedToBind("port resolved to 0")))
                }
                gate.signalOnce()
            case .failed(let error):
                resultBox.set(.failure(LocalDiagnosticsServerError.failedToBind(error.localizedDescription)))
                gate.signalOnce()
            case .waiting(let error):
                // If a requested port is already in use, fail promptly so we can fall back to ephemeral.
                if port != 0 {
                    resultBox.set(.failure(LocalDiagnosticsServerError.failedToBind(error.localizedDescription)))
                    gate.signalOnce()
                }
            case .cancelled:
                resultBox.set(.failure(LocalDiagnosticsServerError.failedToBind("listener cancelled")))
                gate.signalOnce()
            default:
                break
            }
        }

        if !loopbackOnly {
            let host = ProcessInfo.processInfo.hostName
            let name = host.hasSuffix(".local") ? String(host.dropLast(6)) : host
            nwListener.service = NWListener.Service(name: "Metal360-\(name)", type: Self.bonjourServiceType)
        }

        nwListener.newConnectionHandler = { [weak self] connection in
            self?.handleNewConnection(connection, expectedToken: token)
        }

        nwListener.start(queue: queue)

        if readySem.wait(timeout: .now() + .seconds(5)) == .timedOut {
            nwListener.cancel()
            throw LocalDiagnosticsServerError.startTimedOut
        }

        switch resultBox.get() {
        case .success(let actualPort):
            return (nwListener, actualPort)
        case .failure(let error):
            nwListener.cancel()
            throw error
        case .none:
            nwListener.cancel()
            throw LocalDiagnosticsServerError.startTimedOut
        }
    }

    // MARK: - Connection & HTTP Handling

    private func handleNewConnection(_ connection: NWConnection, expectedToken: String) {
        let id = ObjectIdentifier(connection)
        stateLock.lock()
        activeConnections[id] = connection
        stateLock.unlock()

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.removeConnection(id)
            default:
                break
            }
        }

        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data(), expectedToken: expectedToken)
    }

    private func removeConnection(_ id: ObjectIdentifier) {
        stateLock.lock()
        activeConnections.removeValue(forKey: id)
        stateLock.unlock()
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data, expectedToken: String) {
        let maxHeaderBytes = 32 * 1024
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }

            if accumulated.count > maxHeaderBytes {
                let response = Self.httpResponse(
                    statusCode: 431,
                    reason: "Request Header Fields Too Large",
                    contentType: "text/plain; charset=utf-8",
                    body: Data("Request header too large.\n".utf8)
                )
                self.sendAndClose(response, on: connection)
                return
            }

            let terminator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
            if let end = accumulated.range(of: terminator),
               let request = Self.parseRequest(Data(accumulated[..<end.lowerBound])),
               Self.isUploadRequest(request) {
                self.handleUpload(request, bodyPrefix: Data(accumulated[end.upperBound...]), on: connection, expectedToken: expectedToken)
            } else if accumulated.range(of: terminator) != nil || isComplete {
                let response = self.routeRequest(rawData: accumulated, expectedToken: expectedToken)
                self.sendAndClose(response, on: connection)
            } else {
                self.receiveRequest(on: connection, buffer: accumulated, expectedToken: expectedToken)
            }
        }
    }

    private func sendAndClose(_ data: Data, on connection: NWConnection) {
        connection.send(content: data, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Routing & Auth

    struct ParsedHTTPRequest {
        let method: String
        let path: String
        let queryItems: [String: String]
        let headers: [String: String]
    }

    static func parseRequest(_ data: Data) -> ParsedHTTPRequest? {
        guard let raw = String(data: data, encoding: .utf8), !raw.isEmpty else { return nil }
        let lines = raw.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[name] = value
            }
        }

        var path = rawTarget
        var queryItems: [String: String] = [:]
        if let components = URLComponents(string: "http://localhost" + rawTarget) {
            path = components.path.isEmpty ? "/" : components.path
            for item in components.queryItems ?? [] {
                if let value = item.value {
                    queryItems[item.name] = value
                }
            }
        } else if let qIndex = rawTarget.firstIndex(of: "?") {
            path = String(rawTarget[..<qIndex])
        }

        return ParsedHTTPRequest(method: method, path: path, queryItems: queryItems, headers: headers)
    }

    func routeRequest(rawData: Data, expectedToken: String) -> Data {
        guard let request = Self.parseRequest(rawData) else {
            return Self.httpResponse(
                statusCode: 400,
                reason: "Bad Request",
                contentType: "text/plain; charset=utf-8",
                body: Data("Malformed HTTP request.\n".utf8)
            )
        }

        // Authenticate every request before inspecting routes (constant-time compare).
        let candidateToken = request.queryItems["token"] ?? request.headers[Self.tokenHeaderName.lowercased()] ?? ""
        guard Self.constantTimeEquals(candidateToken, expectedToken) else {
            return Self.httpResponse(
                statusCode: 401,
                reason: "Unauthorized",
                contentType: "application/json; charset=utf-8",
                body: Data(#"{"error":"unauthorized"}"#.utf8)
            )
        }

        // Only GET is routed here; uploads (PUT/POST /assets/...) are streamed by `handleUpload`.
        guard request.method == "GET" else {
            return Self.httpResponse(
                statusCode: 405,
                reason: "Method Not Allowed",
                contentType: "application/json; charset=utf-8",
                extraHeaders: ["Allow": "GET, PUT, POST"],
                body: Data(#"{"error":"method_not_allowed"}"#.utf8)
            )
        }

        switch request.path {
        case "/":
            let html = buildDashboardHTML(token: expectedToken)
            return Self.httpResponse(
                statusCode: 200,
                reason: "OK",
                contentType: "text/html; charset=utf-8",
                body: Data(html.utf8)
            )

        case "/assets/list":
            return Self.jsonResponse(buildAssetList())

        case "/api/health":
            let payload = DiagnosticsHealthResponse(status: "ok", version: versionProvider())
            return Self.jsonResponse(payload)

        case "/api/headroom":
            let payload = buildHeadroomResponse()
            return Self.jsonResponse(payload)

        case "/api/diagnostics":
            let text = buildDiagnosticsBundleText()
            return Self.httpResponse(
                statusCode: 200,
                reason: "OK",
                contentType: "text/plain; charset=utf-8",
                extraHeaders: ["Content-Disposition": "attachment; filename=\"metal360-diagnostics.txt\""],
                body: Data(text.utf8)
            )

        default:
            return Self.httpResponse(
                statusCode: 404,
                reason: "Not Found",
                contentType: "application/json; charset=utf-8",
                body: Data(#"{"error":"not_found"}"#.utf8)
            )
        }
    }

    // MARK: - Asset Upload (streaming)

    struct AssetListEntry: Codable, Equatable { let name: String; let bytes: UInt64 }
    struct AssetListResponse: Codable, Equatable { let ok: Bool; let files: [AssetListEntry] }

    static func isUploadRequest(_ r: ParsedHTTPRequest) -> Bool {
        (r.method == "PUT" || r.method == "POST") && r.path.hasPrefix("/assets/")
    }

    func buildAssetList() -> AssetListResponse {
        let dir = assetsDirectoryProvider()
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let files = urls.filter { AssetUploadWriter.isValidFilename($0.lastPathComponent) }
            .map { AssetListEntry(name: $0.lastPathComponent, bytes: GameStorageManager.fileSize(at: $0)) }
            .sorted { $0.name < $1.name }
        return AssetListResponse(ok: true, files: files)
    }

    private final class UploadSession {
        let writer: AssetUploadWriter
        let total: UInt64
        var received: UInt64 = 0
        var lastReported: UInt64 = 0
        var finished = false
        init(writer: AssetUploadWriter, total: UInt64) { self.writer = writer; self.total = total }
    }

    private func jsonError(_ code: Int, _ reason: String, _ error: String) -> Data {
        Self.httpResponse(
            statusCode: code,
            reason: reason,
            contentType: "application/json; charset=utf-8",
            body: Data(#"{"ok":false,"error":"\#(error)"}"#.utf8)
        )
    }

    /// Authenticates, validates the name, then streams the body to `<name>.part` one chunk at a time.
    private func handleUpload(_ request: ParsedHTTPRequest, bodyPrefix: Data, on connection: NWConnection, expectedToken: String) {
        let candidate = request.queryItems["token"] ?? request.headers[Self.tokenHeaderName.lowercased()] ?? ""
        guard Self.constantTimeEquals(candidate, expectedToken) else {
            return sendAndClose(jsonError(401, "Unauthorized", "unauthorized"), on: connection)
        }
        let name = request.method == "PUT"
            ? String(request.path.dropFirst("/assets/".count))
            : (request.path == "/assets/upload" ? request.queryItems["name"] ?? "" : "")
        guard AssetUploadWriter.isValidFilename(name) else {
            return sendAndClose(jsonError(400, "Bad Request", "invalid_filename"), on: connection)
        }
        // Chunked bodies are not supported: the sender must declare the size up front.
        guard let total = request.headers["content-length"].flatMap({ UInt64($0) }) else {
            return sendAndClose(jsonError(411, "Length Required", "length_required"), on: connection)
        }
        stateLock.lock()
        let isNew = activeUploads.insert(name).inserted
        stateLock.unlock()
        guard isNew else {
            return sendAndClose(jsonError(409, "Conflict", "upload_in_progress"), on: connection)
        }
        let dir = assetsDirectoryProvider()
        let session: UploadSession
        do {
            session = UploadSession(writer: try AssetUploadWriter(directory: dir, filename: name), total: total)
        } catch {
            endUpload(name)
            return sendAndClose(jsonError(500, "Internal Server Error", "cannot_write"), on: connection)
        }
        let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        if let free, free < Int64(clamping: total) {
            session.writer.abort()
            endUpload(name)
            return sendAndClose(jsonError(507, "Insufficient Storage", "insufficient_storage"), on: connection)
        }
        if request.headers["expect"]?.lowercased() == "100-continue" {
            connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { _ in })
        }
        diagnosticsProvider()?.log("wireless push started: \(name) (\(total) bytes)", category: "wifi-diag")
        report(session, name, .receiving)
        watchForStall(session, name, connection, lastSeen: 0)
        ingest(bodyPrefix.prefix(Int(clamping: total)), session, name, connection)
    }

    private func endUpload(_ name: String) {
        stateLock.lock(); activeUploads.remove(name); stateLock.unlock()
    }

    private func report(_ s: UploadSession, _ name: String, _ phase: AssetTransferStatus.Phase) {
        s.lastReported = s.received
        onTransferUpdate?(AssetTransferStatus(filename: name, bytesReceived: s.received, totalBytes: s.total, phase: phase))
    }

    private func fail(_ s: UploadSession, _ name: String, _ connection: NWConnection, code: Int, reason: String, error: String?) {
        guard !s.finished else { return }
        s.finished = true
        s.writer.abort()
        endUpload(name)
        report(s, name, .failed(error ?? "connection_lost"))
        if let error {
            sendAndClose(jsonError(code, reason, error), on: connection)
        } else {
            connection.cancel()
        }
    }

    /// A sender that goes silent for 30 s is dropped so its `.part` and name lock are released.
    private func watchForStall(_ s: UploadSession, _ name: String, _ connection: NWConnection, lastSeen: UInt64) {
        queue.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, !s.finished else { return }
            if s.received == lastSeen {
                self.fail(s, name, connection, code: 408, reason: "Request Timeout", error: "stalled")
            } else {
                self.watchForStall(s, name, connection, lastSeen: s.received)
            }
        }
    }

    private func ingest(_ chunk: Data, _ s: UploadSession, _ name: String, _ connection: NWConnection) {
        guard !s.finished else { return }
        do {
            if !chunk.isEmpty { try s.writer.append(chunk) }
        } catch AssetUploadWriter.UploadError.badMagic {
            return fail(s, name, connection, code: 400, reason: "Bad Request", error: "invalid_m360")
        } catch {
            return fail(s, name, connection, code: 500, reason: "Internal Server Error", error: "write_failed")
        }
        s.received += UInt64(chunk.count)
        if s.received - s.lastReported >= 4 << 20 { report(s, name, .receiving) }

        if s.received >= s.total {
            do {
                let result = try s.writer.finish()
                s.finished = true
                endUpload(name)
                report(s, name, .completed)
                diagnosticsProvider()?.log("wireless push complete: \(name) (\(result.bytes) bytes)", category: "wifi-diag")
                NotificationCenter.default.post(name: AssetUploadWriter.notificationName, object: nil, userInfo: ["filename": name])
                let body = #"{"ok":true,"filename":"\#(result.filename)","bytes":\#(result.bytes),"sha256":"\#(result.sha256)"}"#
                sendAndClose(Self.httpResponse(
                    statusCode: 200, reason: "OK", contentType: "application/json; charset=utf-8", body: Data(body.utf8)
                ), on: connection)
            } catch AssetUploadWriter.UploadError.io {
                fail(s, name, connection, code: 500, reason: "Internal Server Error", error: "write_failed")
            } catch {
                fail(s, name, connection, code: 400, reason: "Bad Request", error: "invalid_m360")
            }
            return
        }
        // Ask for the next chunk only now: the socket buffer applies backpressure, so RAM stays at one chunk.
        let want = Int(min(1 << 20, s.total - s.received))
        connection.receive(minimumIncompleteLength: 1, maximumLength: want) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            if let data, !data.isEmpty, error == nil {
                self.ingest(data, s, name, connection)
            } else if error != nil || isComplete {
                self.fail(s, name, connection, code: 400, reason: "Bad Request", error: nil)
            }
        }
    }

    // MARK: - Data Builders

    func buildHeadroomResponse() -> HeadroomAPIResponse {
        let live = sampleProvider().map(LiveHeadroomSnapshot.init(from:))
        let recentLogs = loadRecentLogTexts()
        let titles = Self.parseTitleSummaries(logTexts: recentLogs)
        let summaryTable = HeadroomReport.summaryTable(logTexts: recentLogs)
        let headroomLines = Self.extractMatchingLines(from: recentLogs, containing: "[headroom]", limit: 40)
        let shaderLines = Self.extractMatchingLines(from: recentLogs, containing: "[shader-prebuild]", limit: 40)

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        return HeadroomAPIResponse(
            timestamp: iso.string(from: Date()),
            live: live,
            fps: fpsProvider().map(LiveFpsSnapshot.init(from:)),
            titles: titles,
            summaryTableText: summaryTable,
            recentHeadroomLines: headroomLines,
            recentShaderPrebuildLines: shaderLines
        )
    }

    private func loadRecentLogTexts() -> [String] {
        guard let store = diagnosticsProvider() else { return [] }
        return store.sessionLogs().suffix(5).compactMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    private func buildDiagnosticsBundleText() -> String {
        guard let store = diagnosticsProvider() else {
            return "Metal360 Diagnostics\n(No active diagnostic log store)\n"
        }
        if let url = try? store.makeExportBundle(),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        return "Metal360 Diagnostics\n(Unable to generate export bundle)\n"
    }

    static func parseTitleSummaries(logTexts: [String]) -> [TitleHeadroomSummary] {
        struct Acc {
            var hot: [Double] = []
            var headroom: [Double] = []
            var mem: Double = 0
            var thermal: Int = 0
        }
        var byTitle: [String: Acc] = [:]

        for text in logTexts {
            for line in text.split(separator: "\n") where line.contains("[headroom] ") {
                guard let title = HeadroomReport.title(in: line),
                      let hot = HeadroomReport.value("hot_thread", in: line),
                      let vm = HeadroomReport.value("vm_headroom", in: line) else {
                    continue
                }
                var acc = byTitle[title, default: Acc()]
                acc.hot.append(hot)
                acc.headroom.append(vm)
                acc.mem = max(acc.mem, HeadroomReport.value("mem", in: line) ?? 0)
                acc.thermal = max(acc.thermal, Int(HeadroomReport.value("thermal", in: line) ?? 0))
                byTitle[title] = acc
            }
        }

        return byTitle.keys.sorted().compactMap { title in
            guard let acc = byTitle[title], !acc.hot.isEmpty else { return nil }
            let avg = acc.hot.reduce(0, +) / Double(acc.hot.count)
            let p95 = HeadroomSessionStats.percentile(acc.hot, 0.95)
            let med = HeadroomSessionStats.percentile(acc.headroom, 0.5)
            return TitleHeadroomSummary(
                titleID: title,
                samples: acc.hot.count,
                avgHotThreadPct: avg,
                p95HotThreadPct: p95,
                medianVmHeadroom: med,
                peakMemoryMB: acc.mem,
                maxThermalState: acc.thermal,
                verdict: HeadroomVerdict(multiplier: med).rawValue
            )
        }
    }

    static func extractMatchingLines(from logTexts: [String], containing needle: String, limit: Int) -> [String] {
        var matches: [String] = []
        for text in logTexts {
            for line in text.split(separator: "\n") where line.contains(needle) {
                matches.append(String(line))
            }
        }
        return Array(matches.suffix(limit))
    }

    // MARK: - HTML Dashboard

    private func buildDashboardHTML(token: String) -> String {
        let snapshot = buildHeadroomResponse()
        let escapedToken = Self.escapeHTML(token)
        let live = snapshot.live

        let cpuText = live.map { String(format: "%.1f%%", $0.totalCpuPct) } ?? "—"
        let hotText = live.map { String(format: "%.1f%%", $0.hottestThreadCpuPct) } ?? "—"
        let vmText = live.map { String(format: "%.1fx", $0.vmHeadroomMultiplier) } ?? "—"
        let fpsText = snapshot.fps.map { Self.fpsLabel($0) } ?? "—"
        let memText = live.map { "\(Int($0.memoryFootprintMB)) MB" } ?? "—"
        let availText = live.map { $0.availableMemoryMB > 0 ? "\(Int($0.availableMemoryMB)) MB" : "—" } ?? "—"
        let thermalText = live.map { Self.thermalLabel($0.thermalState) } ?? "—"
        let verdictText = live.map { Self.escapeHTML($0.verdict) } ?? "Unavailable"

        let titleRowsHTML: String
        if snapshot.titles.isEmpty {
            titleRowsHTML = #"<tr><td colspan="7" class="muted">No [headroom] session samples recorded yet.</td></tr>"#
        } else {
            titleRowsHTML = snapshot.titles.map { row in
                """
                <tr>
                  <td class="mono">\(Self.escapeHTML(row.titleID))</td>
                  <td>\(row.samples)</td>
                  <td>\(String(format: "%.1f%%", row.avgHotThreadPct))</td>
                  <td>\(String(format: "%.1f%%", row.p95HotThreadPct))</td>
                  <td class="accent">\(String(format: "%.1fx", row.medianVmHeadroom))</td>
                  <td>\(Int(row.peakMemoryMB)) MB</td>
                  <td>\(Self.escapeHTML(row.verdict))</td>
                </tr>
                """
            }.joined(separator: "\n")
        }

        let recentLogsText = (snapshot.recentHeadroomLines + snapshot.recentShaderPrebuildLines)
            .suffix(40)
            .map(Self.escapeHTML)
            .joined(separator: "\n")

        return """
        <!doctype html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>Metal360 Live Diagnostics</title>
          <style>
            :root {
              --bg: #0f1217;
              --panel: #171c24;
              --card: #1e2530;
              --border: rgba(255,255,255,0.10);
              --text: #f3f6fa;
              --muted: #9aa6b8;
              --accent: #36d47a;
              --purple: #9e7af5;
              --warn: #f59e0b;
            }
            * { box-sizing: border-box; }
            body {
              margin: 0;
              padding: 24px;
              font-family: -apple-system, BlinkMacSystemFont, "SF Pro Rounded", "Segoe UI", sans-serif;
              background: var(--bg);
              color: var(--text);
              line-height: 1.45;
            }
            .wrap { max-width: 980px; margin: 0 auto; }
            header {
              display: flex;
              flex-wrap: wrap;
              justify-content: space-between;
              align-items: center;
              gap: 12px;
              margin-bottom: 20px;
            }
            h1 { margin: 0; font-size: 22px; letter-spacing: -0.02em; }
            .badge {
              display: inline-flex;
              align-items: center;
              gap: 8px;
              font-size: 12px;
              color: var(--muted);
            }
            .dot {
              width: 9px;
              height: 9px;
              border-radius: 50%;
              background: var(--accent);
              box-shadow: 0 0 8px var(--accent);
            }
            .btn {
              display: inline-block;
              padding: 10px 16px;
              border-radius: 999px;
              background: var(--accent);
              color: #08120c;
              font-weight: 700;
              font-size: 13px;
              text-decoration: none;
            }
            .btn:hover { opacity: 0.92; }
            .grid {
              display: grid;
              grid-template-columns: repeat(auto-fit, minmax(150px, 1fr));
              gap: 12px;
              margin-bottom: 20px;
            }
            .card {
              background: var(--card);
              border: 1px solid var(--border);
              border-radius: 14px;
              padding: 14px 16px;
            }
            .label { font-size: 11px; text-transform: uppercase; letter-spacing: 0.06em; color: var(--muted); }
            .value { font-size: 22px; font-weight: 700; margin-top: 4px; }
            .accent { color: var(--accent); }
            .section {
              background: var(--panel);
              border: 1px solid var(--border);
              border-radius: 16px;
              padding: 16px 18px;
              margin-bottom: 18px;
            }
            .section h2 { margin: 0 0 12px; font-size: 15px; color: var(--text); }
            table { width: 100%; border-collapse: collapse; font-size: 13px; }
            th, td { text-align: left; padding: 8px 10px; border-bottom: 1px solid var(--border); }
            th { color: var(--muted); font-weight: 600; font-size: 12px; }
            .mono { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
            .muted { color: var(--muted); }
            pre {
              margin: 0;
              padding: 12px;
              border-radius: 10px;
              background: #0a0d11;
              color: #c8d2e0;
              font-size: 11px;
              max-height: 280px;
              overflow: auto;
              white-space: pre-wrap;
              word-break: break-word;
            }
          </style>
        </head>
        <body>
          <div class="wrap">
            <header>
              <div>
                <h1>Metal360 Live Diagnostics</h1>
                <div class="badge"><span class="dot"></span><span id="status-text">Auto-refreshing every 2s</span></div>
              </div>
              <a class="btn" href="/api/diagnostics?token=\(escapedToken)" download="metal360-diagnostics.txt">Download metal360-diagnostics.txt</a>
            </header>

            <div class="grid">
              <div class="card"><div class="label">Total CPU</div><div class="value" id="v-cpu">\(cpuText)</div></div>
              <div class="card"><div class="label">Hottest Thread</div><div class="value" id="v-hot">\(hotText)</div></div>
              <div class="card"><div class="label">Live FPS</div><div class="value accent" id="v-fps">\(fpsText)</div></div>
              <div class="card"><div class="label">VM Headroom</div><div class="value accent" id="v-vm">\(vmText)</div></div>
              <div class="card"><div class="label">Memory Footprint</div><div class="value" id="v-mem">\(memText)</div></div>
              <div class="card"><div class="label">Available Memory</div><div class="value" id="v-avail">\(availText)</div></div>
              <div class="card"><div class="label">Thermal State</div><div class="value" id="v-thermal">\(thermalText)</div></div>
            </div>

            <div class="section">
              <h2>Verdict: <span id="v-verdict" class="accent">\(verdictText)</span></h2>
              <table>
                <thead>
                  <tr>
                    <th>Title</th>
                    <th>Samples</th>
                    <th>Avg Hot %</th>
                    <th>P95 Hot %</th>
                    <th>Median VM</th>
                    <th>Peak Mem</th>
                    <th>Verdict</th>
                  </tr>
                </thead>
                <tbody id="titles-body">
                  \(titleRowsHTML)
                </tbody>
              </table>
            </div>

            <div class="section">
              <h2>Recent [headroom] &amp; [shader-prebuild] Logs</h2>
              <pre id="logs-pre" class="mono">\(recentLogsText.isEmpty ? "(No headroom or shader-prebuild log lines yet.)" : recentLogsText)</pre>
            </div>
          </div>

          <script>
            const TOKEN = "\(escapedToken)";
            const THERMAL = ["Nominal", "Fair", "Serious", "Critical"];
            function fpsLabel(f) {
              const g = Math.round(f.game_fps), d = Math.round(f.display_fps);
              return (f.frame_gen_active && g > 0 ? g + '→' + d : String(d)) + ' FPS' + (f.upscale_active ? ' · MFX' : '');
            }
            function esc(s) {
              return String(s).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
            }
            async function refresh() {
              try {
                const res = await fetch('/api/headroom', { headers: { 'X-Metal360-Token': TOKEN } });
                if (!res.ok) throw new Error('HTTP ' + res.status);
                const data = await res.json();
                if (data.live) {
                  document.getElementById('v-cpu').textContent = data.live.totalCpuPct.toFixed(1) + '%';
                  document.getElementById('v-hot').textContent = data.live.hottestThreadCpuPct.toFixed(1) + '%';
                  document.getElementById('v-vm').textContent = data.live.vmHeadroomMultiplier.toFixed(1) + 'x';
                  document.getElementById('v-mem').textContent = Math.round(data.live.memoryFootprintMB) + ' MB';
                  document.getElementById('v-avail').textContent = data.live.availableMemoryMB > 0 ? Math.round(data.live.availableMemoryMB) + ' MB' : '—';
                  document.getElementById('v-thermal').textContent = THERMAL[data.live.thermalState] || String(data.live.thermalState);
                  document.getElementById('v-verdict').textContent = data.live.verdict;
                }
                document.getElementById('v-fps').textContent = data.fps ? fpsLabel(data.fps) : '—';
                const tbody = document.getElementById('titles-body');
                if (data.titles && data.titles.length > 0) {
                  tbody.innerHTML = data.titles.map(r =>
                    '<tr><td class="mono">' + esc(r.titleID) + '</td>' +
                    '<td>' + r.samples + '</td>' +
                    '<td>' + r.avgHotThreadPct.toFixed(1) + '%</td>' +
                    '<td>' + r.p95HotThreadPct.toFixed(1) + '%</td>' +
                    '<td class="accent">' + r.medianVmHeadroom.toFixed(1) + 'x</td>' +
                    '<td>' + Math.round(r.peakMemoryMB) + ' MB</td>' +
                    '<td>' + esc(r.verdict) + '</td></tr>'
                  ).join('');
                }
                const lines = (data.recentHeadroomLines || []).concat(data.recentShaderPrebuildLines || []).slice(-40);
                if (lines.length > 0) {
                  document.getElementById('logs-pre').textContent = lines.join('\\n');
                }
                document.getElementById('status-text').textContent = 'Updated ' + new Date().toLocaleTimeString();
              } catch (e) {
                document.getElementById('status-text').textContent = 'Disconnected (' + e.message + ')';
              }
            }
            setInterval(refresh, 2000);
          </script>
        </body>
        </html>
        """
    }

    // MARK: - Helpers

    /// `"30→60 FPS"` / `"60 FPS"`, with `" · MFX"` when MetalFX upscaling is active (mirrors the dashboard script).
    static func fpsLabel(_ f: LiveFpsSnapshot) -> String {
        let shown = Int(f.displayFps.rounded())
        let base = f.frameGenActive && f.gameFps >= 0.5 ? "\(Int(f.gameFps.rounded()))→\(shown) FPS" : "\(shown) FPS"
        return f.upscaleActive ? base + " · MFX" : base
    }

    static func generateSessionPIN() -> String {
        var rng = SystemRandomNumberGenerator()
        let value = Int.random(in: 0...999_999, using: &rng)
        return String(format: "%06d", value)
    }

    /// Constant-time UTF-8 string comparison for session PIN verification.
    public static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        let maxLen = max(a.count, b.count)
        var diff: UInt8 = a.count == b.count ? 0 : 1
        for i in 0..<maxLen {
            let ca: UInt8 = i < a.count ? a[i] : 0
            let cb: UInt8 = i < b.count ? b[i] : 0
            diff |= ca ^ cb
        }
        return diff == 0 && !a.isEmpty
    }

    /// Resolves the device's local Wi-Fi IPv4 address (`en0` preferred, falling back to any active `en*` interface).
    public static func localWiFiIPv4Address() -> String? {
        #if canImport(Darwin)
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var preferredEn0: String?
        var fallbackEn: String?

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            guard let namePtr = current.pointee.ifa_name else { continue }
            let name = String(cString: namePtr)
            guard name.hasPrefix("en") else { continue }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ip = String(cString: hostBuffer)
            if name == "en0" {
                preferredEn0 = ip
                break
            } else if fallbackEn == nil {
                fallbackEn = ip
            }
        }
        return preferredEn0 ?? fallbackEn
        #else
        return nil
        #endif
    }

    private static func thermalLabel(_ state: Int) -> String {
        switch state {
        case 0: return "Nominal"
        case 1: return "Fair"
        case 2: return "Serious"
        case 3: return "Critical"
        default: return "\(state)"
        }
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private static func jsonResponse<T: Encodable>(_ payload: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = (try? encoder.encode(payload)) ?? Data("{}".utf8)
        return httpResponse(
            statusCode: 200,
            reason: "OK",
            contentType: "application/json; charset=utf-8",
            body: body
        )
    }

    private static func httpResponse(
        statusCode: Int,
        reason: String,
        contentType: String,
        extraHeaders: [String: String] = [:],
        body: Data
    ) -> Data {
        var header = "HTTP/1.1 \(statusCode) \(reason)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "X-Content-Type-Options: nosniff\r\n"
        header += "Connection: close\r\n"
        for (key, value) in extraHeaders.sorted(by: { $0.key < $1.key }) {
            header += "\(key): \(value)\r\n"
        }
        header += "\r\n"
        var data = Data(header.utf8)
        data.append(body)
        return data
    }
}

// MARK: - Internal Synchronization Primitives

private final class OneShotSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private let semaphore: DispatchSemaphore

    init(_ semaphore: DispatchSemaphore) {
        self.semaphore = semaphore
    }

    func signalOnce() {
        lock.lock()
        let shouldSignal = !signaled
        signaled = true
        lock.unlock()
        if shouldSignal {
            semaphore.signal()
        }
    }
}

private final class StartResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<UInt16, Error>?

    func set(_ newValue: Result<UInt16, Error>) {
        lock.lock()
        if value == nil {
            value = newValue
        }
        lock.unlock()
    }

    func get() -> Result<UInt16, Error>? {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}
