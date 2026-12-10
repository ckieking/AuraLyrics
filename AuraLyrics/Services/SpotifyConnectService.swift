import Foundation
import UIKit
import WebKit
import SwiftUI
import Combine

/// Event-driven Spotify Connect State observer service.
/// Bootstraps session credentials passively via WKWebView and maintains a native URLSessionWebSocketTask
/// connection to Spotify's Dealer push gateway without polling public REST endpoints.
@MainActor
public final class SpotifyConnectService: NSObject, ObservableObject {
    public static let shared = SpotifyConnectService()

    public static let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"
    nonisolated static let bootstrapMessageHandlerName = "spotifyBootstrapHandler"

    // MARK: - Published State
    @Published public private(set) var isLoggedIn: Bool = false
    @Published public private(set) var hasCompleteCredentials: Bool = false
    @Published public private(set) var connectionState: SpotifyConnectState = .disconnected
    @Published public private(set) var playerStatusText: String = String(localized: "尚未連線")
    @Published public private(set) var lastPushDate: Date? = nil
    @Published public private(set) var latestSnapshot: SpotifyTrackSnapshot? = nil
    @Published public private(set) var isLogoutCleanupPending: Bool = false
    @Published public private(set) var credentialDiagnosticSummary: String = ""
    @Published public private(set) var lastClusterDiagnostic: String = ""
    public var isInteractiveLoginPresented: Bool = false {
        didSet {
            if isInteractiveLoginPresented {
                connectTask?.cancel()
                connectTask = nil
                connectTaskID = nil
                refreshTask?.cancel()
                refreshTask = nil
                refreshTaskID = nil
                reconnectTask?.cancel()
                reconnectTask = nil
                if let cont = bootstrapContinuation {
                    bootstrapContinuation = nil
                    cont.resume(throwing: SpotifyConnectError.interactiveLoginInProgress)
                }
                cleanupBackgroundWebView()
            }
        }
    }

    /// Optional callback invoked whenever a new track or playback state snapshot is parsed.
    public var onSnapshotReceived: ((SpotifyTrackSnapshot?) -> Void)?

    /// Optional callback invoked when album artwork bytes finish downloading for a track.
    public var onArtworkDownloaded: ((String, String, Data) -> Void)?

    // MARK: - Private State
    private var credentials: SpotifyBootstrapCredentials?
    private var isServiceActive: Bool = false
    private var isInBackground: Bool = false

    private var urlSession: URLSession?
    private var webSocketTask: URLSessionWebSocketTask?
    private var connectTask: Task<Void, Never>?
    private var connectTaskID: UUID?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt: Int = 0
    private var transientBootstrapRetryCount: Int = 0
    private var authRetryCount: Int = 0
    private var refreshGeneration: UInt64 = 0
    private var logoutCleanupGeneration: UInt64 = 0
    private var captureSequence: UInt64 = 0
    private var minValidCaptureSequence: UInt64 = 0
    private var latestAppliedCaptureSequence: UInt64 = 0
    private var hasReceivedMessageOnCurrentSocket: Bool = false
    private var lastPongOrMessageAt: Date = Date()
    private var activeConnectionId: String?

    private var backgroundWebView: WKWebView?
    private var refreshTask: Task<SpotifyBootstrapCredentials, Error>?
    private var refreshTaskID: UUID?
    private var bootstrapContinuation: CheckedContinuation<SpotifyBootstrapCredentials, Error>?
    private var refreshTimeoutItem: DispatchWorkItem?
    private var cookieDebounceTask: Task<Void, Never>?
    private var startCookieCheckTask: Task<Void, Never>?
    private var logoutCleanupTask: Task<Void, Never>?
    private var apresolveTask: Task<Void, Never>?
    private var apresolveTaskID: UUID?
    private var inFlightArtworkURLs: Set<String> = []
    private var activeUnresolvedTrackState: (uri: String, isPlaying: Bool, progressMs: Int, capturedAt: CFTimeInterval)?
    private var trackMetadataResolveTask: Task<Void, Never>?
    private var trackMetadataResolveTaskID: UUID?
    private var resolvedTrackCache: [String: (track: TrackInfo, artworkURL: String?)] = [:]
    private var failedTrackResolutionTimes: [String: Date] = [:]

    private let artworkCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 80
        cache.totalCostLimit = 20 * 1024 * 1024
        return cache
    }()

    private let deviceIdKey = "spotify_hobs_device_id"

    private override init() {
        super.init()
        self.isInBackground = (UIApplication.shared.applicationState == .background)
        if let stored = KeychainTokenStore.load() {
            self.credentials = stored
            self.hasCompleteCredentials = stored.isReadyForConnect
            self.isLoggedIn = !stored.accessToken.isEmpty
            self.updateCredentialDiagnosticSummary(with: stored)
        }
        WKWebsiteDataStore.default().httpCookieStore.add(self)
        setupLifecycleObservers()
    }

    private var persistentDeviceId: String {
        if let existing = UserDefaults.standard.string(forKey: deviceIdKey), !existing.isEmpty {
            return existing
        }
        let generated = (UUID().uuidString + UUID().uuidString)
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        let fortyHex = String(generated.prefix(40))
        UserDefaults.standard.set(fortyHex, forKey: deviceIdKey)
        return fortyHex
    }

    // MARK: - Lifecycle Observers
    private func setupLifecycleObservers() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isInBackground = false
                self.authRetryCount = 0
                self.reconnectAttempt = 0
                self.transientBootstrapRetryCount = 0
                guard self.isServiceActive, self.isLoggedIn, !self.isLogoutCleanupPending else { return }
                if let task = self.webSocketTask, self.connectionState == .connected {
                    self.lastPongOrMessageAt = Date()
                    _ = await self.sendPingOrDisconnect(on: task)
                } else {
                    if self.webSocketTask != nil {
                        self.disconnectDealer(resetState: false)
                    }
                    self.connectDealerIfPossible()
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isInBackground = true
            }
        }
    }

    // MARK: - Service Lifecycle
    public func start() {
        isServiceActive = true
        authRetryCount = 0
        reconnectAttempt = 0
        transientBootstrapRetryCount = 0
        startCookieCheckTask?.cancel()
        startCookieCheckTask = nil
        guard !isLogoutCleanupPending else { return }
        if isLoggedIn {
            connectDealerIfPossible()
        } else {
            let expectedCleanupGen = logoutCleanupGeneration
            startCookieCheckTask = Task { @MainActor [weak self] in
                guard let self = self, !Task.isCancelled, !self.isLogoutCleanupPending else { return }
                defer { self.startCookieCheckTask = nil }
                let hasSPDC = await self.checkHasSPDC()
                guard !Task.isCancelled,
                      hasSPDC,
                      self.isServiceActive,
                      !self.isLogoutCleanupPending,
                      self.logoutCleanupGeneration == expectedCleanupGen else {
                    return
                }
                self.isLoggedIn = true
                self.connectDealerIfPossible()
            }
        }
    }

    public func stop() {
        isServiceActive = false
        startCookieCheckTask?.cancel()
        startCookieCheckTask = nil
        apresolveTask?.cancel()
        apresolveTask = nil
        apresolveTaskID = nil
        trackMetadataResolveTask?.cancel()
        trackMetadataResolveTask = nil
        trackMetadataResolveTaskID = nil
        activeUnresolvedTrackState = nil
        connectTask?.cancel()
        connectTask = nil
        connectTaskID = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskID = nil
        if let cont = bootstrapContinuation {
            bootstrapContinuation = nil
            cont.resume(throwing: CancellationError())
        }
        cleanupBackgroundWebView()
        disconnectDealer()
    }

    // MARK: - Passive Credential Ingestion
    fileprivate func handleCapturedBootstrapPayload(_ payload: BootstrapPayloadTransfer) {
        guard !isLogoutCleanupPending else { return }
        captureSequence &+= 1
        let seq = captureSequence

        Task { @MainActor [weak self] in
            guard let self = self,
                  !self.isLogoutCleanupPending,
                  seq > self.minValidCaptureSequence,
                  seq >= self.latestAppliedCaptureSequence else {
                return
            }
            let hasSPDC = await self.checkHasSPDC()
            guard hasSPDC,
                  !self.isLogoutCleanupPending,
                  seq > self.minValidCaptureSequence,
                  seq >= self.latestAppliedCaptureSequence else {
                return
            }
            self.latestAppliedCaptureSequence = seq

            var updated = self.credentials ?? SpotifyBootstrapCredentials(accessToken: "")
            var capturedNewAccessToken = false

            if !payload.accessToken.isEmpty {
                let isNewToken = (updated.accessToken != payload.accessToken)
                if isNewToken { capturedNewAccessToken = true }
                updated.accessToken = payload.accessToken
                if payload.accessTokenExpirationMs > 0 {
                    updated.accessTokenExpirationMs = payload.accessTokenExpirationMs
                } else if isNewToken {
                    updated.accessTokenExpirationMs = 0
                }
            }
            if !payload.clientToken.isEmpty {
                let isNewClientToken = (updated.clientToken != payload.clientToken)
                updated.clientToken = payload.clientToken
                if payload.clientTokenExpirationMs > 0 {
                    updated.clientTokenExpirationMs = payload.clientTokenExpirationMs
                } else if isNewClientToken {
                    updated.clientTokenExpirationMs = 0
                }
            }
            if !payload.dealerHost.isEmpty {
                let normalized = self.normalizeHost(payload.dealerHost)
                if SpotifyBootstrapCredentials.isAllowedDealerHost(normalized) {
                    updated.dealerHost = normalized
                }
            }
            if !payload.spclientHost.isEmpty {
                let normalized = self.normalizeHost(payload.spclientHost)
                if SpotifyBootstrapCredentials.isAllowedSpclientHost(normalized) {
                    updated.spclientHost = normalized
                }
            }
            if !payload.appVersion.isEmpty {
                updated.appVersion = payload.appVersion
            }

            self.applyCredentialUpdateAndNotify(updated, capturedNewAccessToken: capturedNewAccessToken)

            if !self.hasCompleteCredentials,
               !updated.accessToken.isEmpty,
               !updated.clientToken.isEmpty,
               updated.dealerHost.isEmpty {
                self.resolveHostsFromApresolveIfNeeded()
            }
        }
    }

    private func applyCredentialUpdateAndNotify(_ updated: SpotifyBootstrapCredentials, capturedNewAccessToken: Bool = false) {
        if self.credentials != updated {
            self.credentials = updated
            KeychainTokenStore.save(updated)
        }

        if capturedNewAccessToken && self.webSocketTask != nil {
            self.disconnectDealer(resetState: false)
        }

        if !updated.accessToken.isEmpty && !self.isLoggedIn {
            self.isLoggedIn = true
        }
        let ready = updated.isReadyForConnect
        if self.hasCompleteCredentials != ready {
            self.hasCompleteCredentials = ready
        }
        self.updateCredentialDiagnosticSummary(with: updated)

        guard ready else { return }

        if self.isInteractiveLoginPresented {
            self.authRetryCount = 0
            self.transientBootstrapRetryCount = 0
        }
        self.refreshTimeoutItem?.cancel()
        self.refreshTimeoutItem = nil

        if let cont = self.bootstrapContinuation {
            self.bootstrapContinuation = nil
            self.cleanupBackgroundWebView()
            cont.resume(returning: updated)
        }

        if self.isServiceActive && !self.isInteractiveLoginPresented && self.webSocketTask == nil && self.connectTask == nil {
            self.connectDealerIfPossible()
        }
    }

    private func normalizeHost(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: host), let parsedHost = url.host {
            host = parsedHost
        } else if let colonIdx = host.firstIndex(of: ":") {
            host = String(host[..<colonIdx])
        }
        return host.lowercased()
    }

    private func updateCredentialDiagnosticSummary(with creds: SpotifyBootstrapCredentials?) {
        guard let creds = creds else {
            credentialDiagnosticSummary = ""
            return
        }
        let atMark = creds.accessToken.isEmpty ? "…" : "✓"
        let ctMark = creds.clientToken.isEmpty ? "…" : "✓"
        let hostMark = creds.dealerHost.isEmpty ? "…" : "✓"
        credentialDiagnosticSummary = "AT \(atMark) · CT \(ctMark) · Host \(hostMark)"
    }

    private func resolveHostsFromApresolveIfNeeded() {
        guard apresolveTask == nil else { return }
        let taskID = UUID()
        apresolveTaskID = taskID
        apresolveTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer {
                if self.apresolveTaskID == taskID {
                    self.apresolveTask = nil
                    self.apresolveTaskID = nil
                }
            }

            guard let url = URL(string: "https://apresolve.spotify.com/?type=dealer&type=spclient") else { return }
            var request = URLRequest(url: url)
            request.timeoutInterval = 10.0

            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  !Task.isCancelled,
                  !self.isLogoutCleanupPending,
                  self.apresolveTaskID == taskID,
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return
            }

            let dealerList = (json["dealer"] as? [String]) ?? []
            let spclientList = (json["spclient"] as? [String]) ?? []
            let resolvedDealer = dealerList.map { self.normalizeHost($0) }.first { SpotifyBootstrapCredentials.isAllowedDealerHost($0) } ?? ""
            let resolvedSpclient = spclientList.map { self.normalizeHost($0) }.first { SpotifyBootstrapCredentials.isAllowedSpclientHost($0) } ?? ""

            guard !resolvedDealer.isEmpty,
                  var updated = self.credentials,
                  !updated.accessToken.isEmpty,
                  !updated.clientToken.isEmpty else {
                return
            }
            if updated.dealerHost.isEmpty {
                updated.dealerHost = resolvedDealer
            }
            if updated.spclientHost.isEmpty && !resolvedSpclient.isEmpty {
                updated.spclientHost = resolvedSpclient
            }

            self.applyCredentialUpdateAndNotify(updated)
        }
    }

    // MARK: - Dealer WebSocket Connection & Reconnection
    private func connectDealerIfPossible() {
        guard isServiceActive, !isLogoutCleanupPending else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        if webSocketTask != nil || connectTask != nil {
            return
        }

        let taskID = UUID()
        connectTaskID = taskID
        connectTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer {
                if self.connectTaskID == taskID {
                    self.connectTask = nil
                    self.connectTaskID = nil
                }
            }
            do {
                let creds = try await self.ensureValidCredentials()
                guard !Task.isCancelled, self.isServiceActive, self.connectTaskID == taskID else { return }
                self.openDealerWebSocket(with: creds)
            } catch is CancellationError {
                return
            } catch SpotifyConnectError.notAuthenticated {
                guard !Task.isCancelled, self.isServiceActive, self.connectTaskID == taskID else { return }
                self.connectionState = .disconnected
                self.playerStatusText = String(localized: "未登入")
            } catch SpotifyConnectError.interactiveLoginInProgress {
                return
            } catch SpotifyConnectError.bootstrapTimeout, is URLError {
                guard !Task.isCancelled, self.isServiceActive, self.connectTaskID == taskID else { return }
                self.scheduleTransientReconnect(reason: String(localized: "憑證同步逾時，正在重試..."))
            } catch {
                guard !Task.isCancelled, self.isServiceActive, self.connectTaskID == taskID else { return }
                self.connectionState = .tokenExpired
                self.playerStatusText = String(localized: "授權已過期，請回到 App 重新同步")
            }
        }
    }

    private func scheduleReconnect(after delay: TimeInterval) {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self = self, self.isServiceActive else { return }
            self.reconnectTask = nil
            self.connectDealerIfPossible()
        }
    }

    private func scheduleTransientReconnect(reason: String) {
        guard isServiceActive, isLoggedIn, !isLogoutCleanupPending else { return }
        transientBootstrapRetryCount += 1
        guard transientBootstrapRetryCount <= 4 else {
            connectionState = .tokenExpired
            playerStatusText = String(localized: "授權已過期，請回到 App 重新同步")
            return
        }
        let delays: [TimeInterval] = [3.0, 6.0, 12.0, 24.0]
        let delay = delays[min(transientBootstrapRetryCount - 1, delays.count - 1)]
        connectionState = .connecting
        playerStatusText = reason
        scheduleReconnect(after: delay)
    }

    private func ensureValidCredentials() async throws -> SpotifyBootstrapCredentials {
        if let creds = credentials, creds.isReadyForConnect {
            return creds
        }

        if isInteractiveLoginPresented {
            throw SpotifyConnectError.interactiveLoginInProgress
        }

        if isInBackground {
            throw SpotifyConnectError.backgroundRefreshBlocked
        }

        if let existingTask = refreshTask {
            return try await existingTask.value
        }

        let taskID = UUID()
        let task = Task<SpotifyBootstrapCredentials, Error> { @MainActor in
            defer {
                if self.refreshTaskID == taskID {
                    self.refreshTask = nil
                    self.refreshTaskID = nil
                }
            }
            return try await self.refreshCredentialsSilently()
        }
        self.refreshTaskID = taskID
        self.refreshTask = task
        return try await task.value
    }

    public func resumeConnectionAfterLoginIfNeeded() {
        if isServiceActive && isLoggedIn && !isLogoutCleanupPending && webSocketTask == nil && connectTask == nil {
            connectDealerIfPossible()
        }
    }

    private func openDealerWebSocket(with creds: SpotifyBootstrapCredentials) {
        guard SpotifyBootstrapCredentials.isAllowedDealerHost(creds.dealerHost) else {
            connectionState = .error("Invalid dealer host")
            return
        }
        disconnectDealer(resetState: false)
        hasReceivedMessageOnCurrentSocket = false
        lastPongOrMessageAt = Date()
        connectionState = .connecting
        playerStatusText = String(localized: "正在連線至 Spotify Connect...")

        var components = URLComponents()
        components.scheme = "wss"
        components.host = creds.dealerHost
        components.path = "/"
        components.queryItems = [URLQueryItem(name: "access_token", value: creds.accessToken)]

        guard let wsURL = components.url else {
            connectionState = .error("Invalid dealer URL")
            return
        }

        var request = URLRequest(url: wsURL)
        request.setValue("https://open.spotify.com", forHTTPHeaderField: "Origin")
        request.setValue(Self.desktopUserAgent, forHTTPHeaderField: "User-Agent")

        let session = URLSession(configuration: .default)
        self.urlSession = session
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 4 * 1024 * 1024
        self.webSocketTask = task
        task.resume()

        startPingLoop(for: task)
        startReceiveLoop(for: task, creds: creds)
    }

    private func disconnectDealer(resetState: Bool = true) {
        reconnectTask?.cancel()
        reconnectTask = nil
        pingTask?.cancel()
        pingTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        trackMetadataResolveTask?.cancel()
        trackMetadataResolveTask = nil
        trackMetadataResolveTaskID = nil
        activeUnresolvedTrackState = nil
        activeConnectionId = nil

        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil

        if resetState {
            connectionState = .disconnected
        }
    }

    private func startPingLoop(for task: URLSessionWebSocketTask) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                guard !Task.isCancelled,
                      let self = self,
                      self.webSocketTask === task else {
                    break
                }
                let ok = await self.sendPingOrDisconnect(on: task)
                if !ok { break }
            }
        }
    }

    @discardableResult
    private func sendPingOrDisconnect(on task: URLSessionWebSocketTask) async -> Bool {
        guard !Task.isCancelled, webSocketTask === task else { return false }
        if Date().timeIntervalSince(lastPongOrMessageAt) > 55.0 {
            task.cancel(with: .goingAway, reason: nil)
            handleDealerDisconnected(error: URLError(.timedOut))
            return false
        }
        do {
            try await task.send(.string("{\"type\":\"ping\"}"))
            return true
        } catch {
            guard !Task.isCancelled, webSocketTask === task else { return false }
            task.cancel(with: .abnormalClosure, reason: nil)
            handleDealerDisconnected(error: error)
            return false
        }
    }

    private func startReceiveLoop(for task: URLSessionWebSocketTask, creds: SpotifyBootstrapCredentials) {
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard !Task.isCancelled, let self = self, self.webSocketTask === task else { break }
                    await self.handleWebSocketMessage(message, creds: creds)
                } catch {
                    guard !Task.isCancelled, let self = self, self.webSocketTask === task else { break }
                    self.handleDealerDisconnected(error: error)
                    break
                }
            }
        }
    }

    private func handleWebSocketMessage(_ message: URLSessionWebSocketTask.Message, creds: SpotifyBootstrapCredentials) async {
        let receivedAt = CACurrentMediaTime()

        let textPayload: String?
        switch message {
        case .string(let str):
            textPayload = str
        case .data(let data):
            textPayload = String(data: data, encoding: .utf8)
        @unknown default:
            textPayload = nil
        }

        guard let text = textPayload, !text.isEmpty else { return }
        hasReceivedMessageOnCurrentSocket = true
        lastPongOrMessageAt = Date()
        transientBootstrapRetryCount = 0

        if let data = text.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (root["type"] as? String) == "pong" {
            return
        }

        if let data = text.data(using: .utf8),
           let connId = SpotifyClusterParser.parseConnectionId(fromDealerJSON: data) {
            self.activeConnectionId = connId
            await registerPassiveObserverDevice(connectionId: connId, creds: creds)
            return
        }

        let parsed = SpotifyClusterParser.parseDealerMessageWithDiagnostic(text, receivedAtCFTime: receivedAt)
        if let diag = parsed.diagnostic {
            self.lastClusterDiagnostic = diag
        }

        if let result = parsed.result {
            self.reconnectAttempt = 0
            self.connectionState = .connected
            self.lastPushDate = Date()
            applyClusterResult(result)
        }
    }

    private func handleDealerDisconnected(error: Error, statusReason: String? = nil) {
        let receivedAnyMessage = hasReceivedMessageOnCurrentSocket
        disconnectDealer(resetState: false)
        guard isServiceActive, isLoggedIn else {
            connectionState = .disconnected
            if let statusReason = statusReason {
                playerStatusText = statusReason
            }
            return
        }

        reconnectAttempt += 1
        let isNetworkReachabilityError: Bool
        if let urlErr = error as? URLError {
            switch urlErr.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed:
                isNetworkReachabilityError = true
            default:
                isNetworkReachabilityError = false
            }
        } else {
            isNetworkReachabilityError = false
        }

        if !receivedAnyMessage && !isNetworkReachabilityError && reconnectAttempt >= 3 {
            reconnectAttempt = 0
            invalidateAccessTokenAndRefresh()
            return
        }

        let delays: [TimeInterval] = [2.0, 5.0, 10.0, 30.0]
        let delay = delays[min(reconnectAttempt - 1, delays.count - 1)]
        connectionState = .connecting
        if let statusReason = statusReason {
            playerStatusText = String(localized: "\(statusReason)，\(Int(delay)) 秒後重新連線...")
        } else {
            playerStatusText = String(localized: "連線中斷，\(Int(delay)) 秒後重新連線...")
        }

        scheduleReconnect(after: delay)
    }

    // MARK: - Passive Connect-State Registration (Zero REST Polling)
    private func registerPassiveObserverDevice(connectionId: String, creds: SpotifyBootstrapCredentials) async {
        let host = creds.resolvedSpclientHost
        let deviceId = "hobs_\(persistentDeviceId)"
        guard let url = URL(string: "https://\(host)/connect-state/v1/devices/\(deviceId)") else {
            return
        }

        let body: [String: Any] = [
            "device": [
                "device_info": [
                    "can_play": false,
                    "volume": 65535,
                    "name": "AuraLyrics Observer",
                    "device_id": deviceId,
                    "device_type": "COMPUTER",
                    "spirc_version": "3.2.6",
                    "capabilities": [
                        "can_be_player": false,
                        "hidden": true,
                        "is_observable": true,
                        "is_controllable": false,
                        "supports_gzip_pushes": false,
                        "supports_transfer_command": false,
                        "supports_command_request": false
                    ]
                ]
            ],
            "member_type": "CONNECT_STATE",
            "put_state_reason": "NEW_DEVICE",
            "is_active": false,
            "client_side_timestamp": Int64(Date().timeIntervalSince1970 * 1000)
        ]

        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.timeoutInterval = 18.0
        request.httpBody = bodyData
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(creds.clientToken, forHTTPHeaderField: "client-token")
        request.setValue(connectionId, forHTTPHeaderField: "X-Spotify-Connection-Id")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("https://open.spotify.com", forHTTPHeaderField: "Origin")
        request.setValue("https://open.spotify.com/", forHTTPHeaderField: "Referer")
        request.setValue(Self.desktopUserAgent, forHTTPHeaderField: "User-Agent")
        if !creds.appVersion.isEmpty {
            request.setValue(creds.appVersion, forHTTPHeaderField: "spotify-app-version")
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !Task.isCancelled,
                  isServiceActive,
                  activeConnectionId == connectionId,
                  let http = response as? HTTPURLResponse else {
                return
            }

            if http.statusCode == 401 || http.statusCode == 403 {
                disconnectDealer(resetState: false)
                if !isInteractiveLoginPresented && self.credentials?.accessToken == creds.accessToken {
                    invalidateAccessTokenAndRefresh()
                } else if isServiceActive && !isInteractiveLoginPresented && (self.credentials?.isReadyForConnect == true) {
                    connectDealerIfPossible()
                }
                return
            }

            if (200...299).contains(http.statusCode) {
                reconnectAttempt = 0
                transientBootstrapRetryCount = 0
                authRetryCount = 0
                connectionState = .connected
                lastPushDate = Date()
                let parsedInitial = SpotifyClusterParser.parseClusterJSONDataWithDiagnostic(
                    data,
                    source: "PUT",
                    receivedAtCFTime: CACurrentMediaTime()
                )
                lastClusterDiagnostic = parsedInitial.diagnostic

                if let initialResult = parsedInitial.result {
                    applyClusterResult(initialResult)
                } else {
                    playerStatusText = String(localized: "已連線（等待 Spotify 播放）")
                }
            } else {
                handleDealerDisconnected(
                    error: URLError(.badServerResponse),
                    statusReason: String(localized: "註冊觀察者失敗 (HTTP \(http.statusCode))")
                )
            }
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                return
            }
            guard isServiceActive, activeConnectionId == connectionId else { return }
            handleDealerDisconnected(
                error: error,
                statusReason: String(localized: "連線異常：\(error.localizedDescription)")
            )
        }
    }

    private func clearVolatileCredentials(persistToKeychain: Bool) {
        if var creds = credentials {
            creds.accessToken = ""
            creds.accessTokenExpirationMs = 0
            creds.clientToken = ""
            creds.clientTokenExpirationMs = 0
            credentials = creds
            if persistToKeychain {
                KeychainTokenStore.save(creds)
            }
        }
        hasCompleteCredentials = false
        updateCredentialDiagnosticSummary(with: credentials)
    }

    private func invalidateAccessTokenAndRefresh() {
        guard !isInteractiveLoginPresented else { return }
        clearVolatileCredentials(persistToKeychain: true)
        disconnectDealer(resetState: false)

        authRetryCount += 1
        guard authRetryCount <= 3 else {
            connectionState = .tokenExpired
            playerStatusText = String(localized: "授權重新驗證失敗，請重新登入 Spotify")
            return
        }

        let delay = TimeInterval(authRetryCount * 2)
        connectionState = .bootstrapping
        scheduleReconnect(after: delay)
    }

    private func applyClusterResult(_ result: SpotifyClusterParseResult) {
        switch result {
        case .idle:
            activeUnresolvedTrackState = nil
            trackMetadataResolveTask?.cancel()
            trackMetadataResolveTask = nil
            trackMetadataResolveTaskID = nil
            playerStatusText = String(localized: "目前未在任何裝置播放音樂")
            latestSnapshot = nil
            onSnapshotReceived?(nil)
        case .snapshot(let snapshot):
            activeUnresolvedTrackState = nil
            trackMetadataResolveTask?.cancel()
            trackMetadataResolveTask = nil
            trackMetadataResolveTaskID = nil
            applySnapshot(snapshot)
        case .unresolvedTrack(let uri, let isPlaying, let progressMs, let capturedAt):
            resolveUnresolvedTrack(uri: uri, isPlaying: isPlaying, progressMs: progressMs, capturedAt: capturedAt)
        }
    }

    private func resolveUnresolvedTrack(uri: String, isPlaying: Bool, progressMs: Int, capturedAt: CFTimeInterval) {
        if let cached = resolvedTrackCache[uri] {
            activeUnresolvedTrackState = nil
            trackMetadataResolveTask?.cancel()
            trackMetadataResolveTask = nil
            trackMetadataResolveTaskID = nil
            appendClusterDiagnosticTag("api=cache")
            applySnapshot(SpotifyTrackSnapshot(
                track: cached.track,
                trackURI: uri,
                artworkURL: cached.artworkURL,
                isPlaying: isPlaying,
                progressMs: progressMs,
                capturedAt: capturedAt,
                isAdvertisement: false
            ))
            return
        }

        guard uri.hasPrefix("spotify:track:") else {
            return
        }

        if let lastFailed = failedTrackResolutionTimes[uri],
           Date().timeIntervalSince(lastFailed) < 30.0 {
            appendClusterDiagnosticTag("api=cooldown")
            if latestSnapshot != nil && latestSnapshot?.trackURI != uri {
                latestSnapshot = nil
                onSnapshotReceived?(nil)
            }
            return
        }

        let trackId = String(uri.dropFirst("spotify:track:".count))
        guard !trackId.isEmpty,
              trackId.count <= 64,
              trackId.range(of: #"\A[A-Za-z0-9]+\z"#, options: .regularExpression) != nil,
              let creds = self.credentials,
              !creds.accessToken.isEmpty else {
            return
        }

        let previousURI = activeUnresolvedTrackState?.uri
        activeUnresolvedTrackState = (uri: uri, isPlaying: isPlaying, progressMs: progressMs, capturedAt: capturedAt)
        if previousURI == uri && trackMetadataResolveTask != nil {
            return
        }

        trackMetadataResolveTask?.cancel()
        trackMetadataResolveTask = nil
        let taskID = UUID()
        trackMetadataResolveTaskID = taskID

        let accessToken = creds.accessToken
        trackMetadataResolveTask = Task { @MainActor [weak self] in
            defer {
                if self?.trackMetadataResolveTaskID == taskID {
                    self?.trackMetadataResolveTask = nil
                    self?.trackMetadataResolveTaskID = nil
                }
            }

            let embedOutcome = await Self.fetchEmbedTrackMetadata(trackId: trackId)
            guard !Task.isCancelled,
                  let self = self,
                  self.trackMetadataResolveTaskID == taskID else {
                return
            }

            let resolved: (track: TrackInfo, durationMs: Int, artworkURL: String?)
            let resolvedTag: String
            if let hit = embedOutcome.result {
                resolved = hit
                resolvedTag = "embed=200"
            } else {
                let webOutcome = await Self.fetchWebAPITrackMetadata(trackId: trackId, accessToken: accessToken)
                guard !Task.isCancelled,
                      self.trackMetadataResolveTaskID == taskID else {
                    return
                }
                if let hit = webOutcome.result {
                    resolved = hit
                    resolvedTag = "\(embedOutcome.tag),api=200"
                } else {
                    self.handleUnresolvedTrackFailure(uri: uri, tag: "\(embedOutcome.tag),\(webOutcome.tag)")
                    return
                }
            }

            self.appendClusterDiagnosticTag(resolvedTag)
            self.failedTrackResolutionTimes.removeValue(forKey: uri)

            let trackInfo = resolved.track
            let durationMs = resolved.durationMs
            let artworkURL = resolved.artworkURL

            if self.resolvedTrackCache.count >= 100 && self.resolvedTrackCache[uri] == nil {
                if let firstKey = self.resolvedTrackCache.keys.first {
                    self.resolvedTrackCache.removeValue(forKey: firstKey)
                }
            }
            self.resolvedTrackCache[uri] = (track: trackInfo, artworkURL: artworkURL)

            guard self.isServiceActive,
                  self.isLoggedIn,
                  let latestState = self.activeUnresolvedTrackState,
                  latestState.uri == uri else {
                return
            }
            self.activeUnresolvedTrackState = nil

            let now = CACurrentMediaTime()
            let elapsedSec = max(0.0, now - latestState.capturedAt)
            let elapsedMs = latestState.isPlaying && elapsedSec.isFinite
                ? Int64(min(elapsedSec * 1000.0, 86_400_000.0))
                : 0
            let (sum, overflow) = Int64(max(0, latestState.progressMs)).addingReportingOverflow(elapsedMs)
            let rawProgressMs = overflow ? Int64.max : max(0, sum)
            let clampedProgressMs = durationMs > 0 ? min(rawProgressMs, Int64(durationMs)) : rawProgressMs
            let effectiveProgress = Int(min(clampedProgressMs, Int64(Int.max)))

            self.applySnapshot(SpotifyTrackSnapshot(
                track: trackInfo,
                trackURI: uri,
                artworkURL: artworkURL,
                isPlaying: latestState.isPlaying,
                progressMs: effectiveProgress,
                capturedAt: now,
                isAdvertisement: false
            ))
        }
    }

    private func handleUnresolvedTrackFailure(uri: String, tag: String) {
        appendClusterDiagnosticTag(tag)
        failedTrackResolutionTimes[uri] = Date()
        if activeUnresolvedTrackState?.uri == uri {
            activeUnresolvedTrackState = nil
        }
        if latestSnapshot != nil && latestSnapshot?.trackURI != uri {
            latestSnapshot = nil
            onSnapshotReceived?(nil)
        }
    }

    private static func validatedArtworkURL(_ raw: String?) -> String? {
        guard let raw = raw, !raw.isEmpty else { return nil }
        if raw.hasPrefix("https://"), let parsed = URL(string: raw), parsed.host != nil {
            return raw
        }
        if raw.hasPrefix("http://") {
            let upgraded = "https://" + String(raw.dropFirst("http://".count))
            if let parsed = URL(string: upgraded), parsed.host != nil {
                return upgraded
            }
        }
        return nil
    }

    private static func fetchEmbedTrackMetadata(
        trackId: String
    ) async -> (result: (track: TrackInfo, durationMs: Int, artworkURL: String?)?, tag: String) {
        guard let url = URL(string: "https://open.spotify.com/embed/track/\(trackId)") else {
            return (nil, "embed=badurl")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12.0
        request.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            return (nil, "embed=err")
        }

        guard let http = response as? HTTPURLResponse else {
            return (nil, "embed=nohttp")
        }
        guard (200...299).contains(http.statusCode) else {
            return (nil, "embed=\(http.statusCode)")
        }
        guard let html = String(data: data, encoding: .utf8),
              let parsed = parseEmbedTrackHTML(html) else {
            return (nil, "embed=parse_fail")
        }
        return (parsed, "embed=200")
    }

    private static func parseEmbedTrackHTML(
        _ html: String
    ) -> (track: TrackInfo, durationMs: Int, artworkURL: String?)? {
        guard let scriptStart = html.range(of: "<script id=\"__NEXT_DATA__\""),
              let openEnd = html[scriptStart.upperBound...].range(of: ">"),
              let scriptEnd = html[openEnd.upperBound...].range(of: "</script>") else {
            return nil
        }

        let jsonSlice = html[openEnd.upperBound..<scriptEnd.lowerBound]
        guard let jsonData = jsonSlice.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let props = root["props"] as? [String: Any],
              let pageProps = props["pageProps"] as? [String: Any],
              let state = pageProps["state"] as? [String: Any],
              let dataObj = state["data"] as? [String: Any],
              let entity = dataObj["entity"] as? [String: Any] else {
            return nil
        }

        let nameCandidate = (entity["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let titleCandidate = (entity["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = nameCandidate.isEmpty ? titleCandidate : nameCandidate
        guard !title.isEmpty else { return nil }

        let artistList: [String]
        if let artistsRaw = entity["artists"] as? [Any] {
            artistList = artistsRaw.compactMap { ($0 as? [String: Any])?["name"] as? String }
                .filter { !$0.isEmpty }
        } else {
            artistList = []
        }
        let artist = artistList.joined(separator: ", ")

        let durationMs = (entity["duration"] as? NSNumber)?.intValue ?? 0

        var artworkURL: String? = nil
        if let visual = entity["visualIdentity"] as? [String: Any],
           let imagesRaw = visual["image"] as? [Any] {
            var bestWidth = -1
            for case let img as [String: Any] in imagesRaw {
                if let valid = validatedArtworkURL(img["url"] as? String) {
                    let width = (img["maxWidth"] as? NSNumber)?.intValue ?? 0
                    if width > bestWidth {
                        bestWidth = width
                        artworkURL = valid
                    }
                }
            }
        }

        let trackInfo = TrackInfo(
            title: title,
            artist: artist,
            album: "",
            duration: max(0, Double(durationMs) / 1000.0),
            artworkData: nil,
            genre: ""
        )
        return (track: trackInfo, durationMs: durationMs, artworkURL: artworkURL)
    }

    private static func fetchWebAPITrackMetadata(
        trackId: String,
        accessToken: String
    ) async -> (result: (track: TrackInfo, durationMs: Int, artworkURL: String?)?, tag: String) {
        guard let url = URL(string: "https://api.spotify.com/v1/tracks/\(trackId)") else {
            return (nil, "api=badurl")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12.0
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let fetchedData: Data
        let fetchedResponse: URLResponse
        do {
            (fetchedData, fetchedResponse) = try await URLSession.shared.data(for: request)
        } catch {
            return (nil, "api=err")
        }

        guard let http = fetchedResponse as? HTTPURLResponse else {
            return (nil, "api=nohttp")
        }
        guard (200...299).contains(http.statusCode) else {
            return (nil, "api=\(http.statusCode)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: fetchedData) as? [String: Any],
              let name = (json["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            return (nil, "api=200_empty")
        }

        let artistList: [String]
        if let artistsRaw = json["artists"] as? [Any] {
            artistList = artistsRaw.compactMap { ($0 as? [String: Any])?["name"] as? String }
                .filter { !$0.isEmpty }
        } else {
            artistList = []
        }
        let artist = artistList.joined(separator: ", ")

        let albumDict = json["album"] as? [String: Any]
        let albumTitle = (albumDict?["name"] as? String) ?? ""
        var artworkURL: String? = nil
        if let imagesRaw = albumDict?["images"] as? [Any],
           let firstImage = imagesRaw.first as? [String: Any] {
            artworkURL = validatedArtworkURL(firstImage["url"] as? String)
        }

        let durationMs = (json["duration_ms"] as? NSNumber)?.intValue ?? 0
        let trackInfo = TrackInfo(
            title: name,
            artist: artist,
            album: albumTitle,
            duration: max(0, Double(durationMs) / 1000.0),
            artworkData: nil,
            genre: ""
        )
        return ((track: trackInfo, durationMs: durationMs, artworkURL: artworkURL), "api=200")
    }

    private func appendClusterDiagnosticTag(_ tag: String) {
        let base: String
        if let range = lastClusterDiagnostic.range(of: " | ") {
            base = String(lastClusterDiagnostic[..<range.lowerBound])
        } else {
            base = lastClusterDiagnostic
        }
        lastClusterDiagnostic = base.isEmpty ? tag : "\(base) | \(tag)"
    }

    private func applySnapshot(_ snapshot: SpotifyTrackSnapshot) {
        if snapshot.isAdvertisement {
            playerStatusText = String(localized: "正在播放廣告")
            latestSnapshot = nil
            onSnapshotReceived?(nil)
            return
        }

        let title = snapshot.track.title
        let artist = snapshot.track.artist
        let displayTrack = artist.isEmpty ? title : "\(title) - \(artist)"
        playerStatusText = snapshot.isPlaying
            ? String(localized: "正在播放：\(displayTrack)")
            : String(localized: "已暫停：\(displayTrack)")

        var enrichedTrack = snapshot.track
        if let artworkURL = snapshot.artworkURL {
            let cacheKey = artworkURL as NSString
            if let cached = artworkCache.object(forKey: cacheKey) {
                enrichedTrack.artworkData = cached as Data
            } else if !inFlightArtworkURLs.contains(artworkURL), let url = URL(string: artworkURL) {
                inFlightArtworkURLs.insert(artworkURL)
                Task { [weak self] in
                    guard let self = self else { return }
                    defer { self.inFlightArtworkURLs.remove(artworkURL) }
                    if let (bytes, response) = try? await URLSession.shared.data(from: url),
                       let http = response as? HTTPURLResponse,
                       (200...299).contains(http.statusCode),
                       !bytes.isEmpty,
                       self.isLoggedIn,
                       self.isServiceActive {
                        self.artworkCache.setObject(bytes as NSData, forKey: cacheKey, cost: bytes.count)
                        if let current = self.latestSnapshot, current.artworkURL == artworkURL {
                            var updatedTrack = current.track
                            updatedTrack.artworkData = bytes
                            self.latestSnapshot = SpotifyTrackSnapshot(
                                track: updatedTrack,
                                trackURI: current.trackURI,
                                artworkURL: current.artworkURL,
                                isPlaying: current.isPlaying,
                                progressMs: current.progressMs,
                                capturedAt: current.capturedAt,
                                isAdvertisement: current.isAdvertisement
                            )
                            self.onArtworkDownloaded?(current.track.title, current.track.artist, bytes)
                        } else {
                            self.onArtworkDownloaded?(title, artist, bytes)
                        }
                    }
                }
            }
        }

        let enrichedSnapshot = SpotifyTrackSnapshot(
            track: enrichedTrack,
            trackURI: snapshot.trackURI,
            artworkURL: snapshot.artworkURL,
            isPlaying: snapshot.isPlaying,
            progressMs: snapshot.progressMs,
            capturedAt: snapshot.capturedAt,
            isAdvertisement: false
        )

        self.latestSnapshot = enrichedSnapshot
        self.onSnapshotReceived?(enrichedSnapshot)
    }

    // MARK: - Silent Background Credential Refresh
    public func checkHasSPDC() async -> Bool {
        let now = Date()
        return await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                let hasSPDC = cookies.contains { cookie in
                    let cleanDomain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                    let isNotExpired = cookie.expiresDate.map { $0 > now } ?? true
                    return cookie.name == "sp_dc"
                        && !cookie.value.isEmpty
                        && isNotExpired
                        && SpotifyBootstrapCredentials.isAllowedSpotifyDomain(cleanDomain)
                }
                continuation.resume(returning: hasSPDC)
            }
        }
    }

    private func refreshCredentialsSilently() async throws -> SpotifyBootstrapCredentials {
        let hasSPDC = await checkHasSPDC()
        try Task.checkCancellation()
        guard hasSPDC else {
            logout()
            throw SpotifyConnectError.notAuthenticated
        }

        clearVolatileCredentials(persistToKeychain: false)

        if let existingCont = bootstrapContinuation {
            bootstrapContinuation = nil
            existingCont.resume(throwing: CancellationError())
        }
        cleanupBackgroundWebView()

        refreshGeneration &+= 1
        let generation = refreshGeneration

        connectionState = .bootstrapping
        playerStatusText = String(localized: "正在更新 Spotify 連線授權...")

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.bootstrapContinuation = continuation

                let timeoutItem = DispatchWorkItem { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self = self,
                              self.refreshGeneration == generation,
                              let cont = self.bootstrapContinuation else { return }
                        self.bootstrapContinuation = nil
                        self.cleanupBackgroundWebView()
                        cont.resume(throwing: SpotifyConnectError.bootstrapTimeout)
                    }
                }
                self.refreshTimeoutItem = timeoutItem
                DispatchQueue.main.asyncAfter(deadline: .now() + 18.0, execute: timeoutItem)

                let config = Self.createWebViewConfiguration(scriptHandler: self)
                let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 2, height: 2), configuration: config)
                webView.alpha = 0.01
                webView.isUserInteractionEnabled = false
                webView.accessibilityElementsHidden = true
                webView.customUserAgent = Self.desktopUserAgent
                webView.navigationDelegate = self
                self.backgroundWebView = webView

                let candidateWindow = UIApplication.shared.connectedScenes
                    .compactMap({ $0 as? UIWindowScene })
                    .flatMap({ $0.windows })
                    .first(where: { $0.isKeyWindow })
                    ?? UIApplication.shared.connectedScenes
                        .compactMap({ $0 as? UIWindowScene })
                        .flatMap({ $0.windows })
                        .first
                if let window = candidateWindow {
                    window.insertSubview(webView, at: 0)
                }

                if let url = URL(string: "https://open.spotify.com/") {
                    webView.load(URLRequest(url: url))
                } else {
                    self.refreshTimeoutItem?.cancel()
                    self.refreshTimeoutItem = nil
                    self.bootstrapContinuation = nil
                    self.cleanupBackgroundWebView()
                    continuation.resume(throwing: SpotifyConnectError.bootstrapFailed)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self = self, self.refreshGeneration == generation else { return }
                self.cleanupBackgroundWebView()
                if let cont = self.bootstrapContinuation {
                    self.bootstrapContinuation = nil
                    cont.resume(throwing: CancellationError())
                }
            }
        }
    }

    private func cleanupBackgroundWebView() {
        refreshTimeoutItem?.cancel()
        refreshTimeoutItem = nil
        backgroundWebView?.stopLoading()
        backgroundWebView?.navigationDelegate = nil
        backgroundWebView?.configuration.userContentController.removeScriptMessageHandler(forName: Self.bootstrapMessageHandlerName)
        backgroundWebView?.removeFromSuperview()
        backgroundWebView = nil
    }

    // MARK: - Logout & Cleanup
    public func logout() {
        startCookieCheckTask?.cancel()
        startCookieCheckTask = nil
        apresolveTask?.cancel()
        apresolveTask = nil
        apresolveTaskID = nil
        trackMetadataResolveTask?.cancel()
        trackMetadataResolveTask = nil
        trackMetadataResolveTaskID = nil
        activeUnresolvedTrackState = nil
        connectTask?.cancel()
        connectTask = nil
        connectTaskID = nil
        reconnectAttempt = 0
        transientBootstrapRetryCount = 0
        authRetryCount = 0
        hasReceivedMessageOnCurrentSocket = false
        inFlightArtworkURLs.removeAll()
        resolvedTrackCache.removeAll()
        failedTrackResolutionTimes.removeAll()

        disconnectDealer()
        credentials = nil
        KeychainTokenStore.clear()
        isLoggedIn = false
        hasCompleteCredentials = false
        credentialDiagnosticSummary = ""
        lastClusterDiagnostic = ""
        latestSnapshot = nil
        lastPushDate = nil
        playerStatusText = String(localized: "未登入")
        artworkCache.removeAllObjects()
        onSnapshotReceived?(nil)

        cookieDebounceTask?.cancel()
        cookieDebounceTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskID = nil
        minValidCaptureSequence = captureSequence
        latestAppliedCaptureSequence = captureSequence

        if let cont = bootstrapContinuation {
            bootstrapContinuation = nil
            cont.resume(throwing: SpotifyConnectError.notAuthenticated)
        }
        cleanupBackgroundWebView()

        logoutCleanupTask?.cancel()
        logoutCleanupGeneration &+= 1
        let cleanupGen = logoutCleanupGeneration
        isLogoutCleanupPending = true
        logoutCleanupTask = Task { @MainActor [weak self] in
            defer {
                if let self = self, self.logoutCleanupGeneration == cleanupGen {
                    self.isLogoutCleanupPending = false
                    self.logoutCleanupTask = nil
                }
            }
            let cookieStore = WKWebsiteDataStore.default().httpCookieStore
            let cookies = await withCheckedContinuation { continuation in
                cookieStore.getAllCookies { continuation.resume(returning: $0) }
            }
            guard !Task.isCancelled, self?.logoutCleanupGeneration == cleanupGen else { return }
            for cookie in cookies {
                guard !Task.isCancelled, self?.logoutCleanupGeneration == cleanupGen else { return }
                let cleanDomain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                if SpotifyBootstrapCredentials.isAllowedSpotifyDomain(cleanDomain) {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        cookieStore.delete(cookie) { continuation.resume() }
                    }
                }
            }

            guard !Task.isCancelled, self?.logoutCleanupGeneration == cleanupGen else { return }
            let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
            let records = await withCheckedContinuation { continuation in
                WKWebsiteDataStore.default().fetchDataRecords(ofTypes: dataTypes) { continuation.resume(returning: $0) }
            }
            guard !Task.isCancelled, self?.logoutCleanupGeneration == cleanupGen else { return }
            let spotifyRecords = records.filter { $0.displayName.localizedCaseInsensitiveContains("spotify") }
            if !spotifyRecords.isEmpty {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    WKWebsiteDataStore.default().removeData(ofTypes: dataTypes, for: spotifyRecords) {
                        continuation.resume()
                    }
                }
            }
        }
    }

    // MARK: - Passive WebKit Bootstrap Script
    public static let bootstrapInterceptorScript = #"""
    (function() {
        if (window !== window.top) return;
        var pageHost = (location && location.hostname ? location.hostname : '').toLowerCase();
        if (pageHost !== 'spotify.com' && !pageHost.endsWith('.spotify.com')) return;
        if (window.__auraConnectInjected) return;
        window.__auraConnectInjected = true;

        var anonymousTokens = new Set();
        var collected = {
            accessToken: '',
            accessTokenExpirationMs: 0,
            clientToken: '',
            clientTokenExpirationMs: 0,
            dealerHost: '',
            spclientHost: '',
            appVersion: ''
        };

        function isAllowedHostSuffix(hostname, suffix) {
            if (!hostname) return false;
            var lower = hostname.toLowerCase();
            return lower === suffix || lower.endsWith('.' + suffix);
        }

        function isAllowedDealerHost(hostname) {
            if (!hostname) return false;
            var lower = hostname.toLowerCase();
            return lower === 'dealer.spotify.com' || /^[a-z0-9]([a-z0-9-]*[a-z0-9])?(-|\.)dealer\.spotify\.com$/.test(lower);
        }

        function isAllowedSpclientHost(hostname) {
            if (!hostname) return false;
            var lower = hostname.toLowerCase();
            return lower === 'spclient.spotify.com' || lower === 'spclient.wg.spotify.com' || /^[a-z0-9]([a-z0-9-]*[a-z0-9])?(-|\.)spclient\.spotify\.com$/.test(lower);
        }

        function emitUpdate() {
            if (!collected.accessToken && !collected.clientToken && !collected.dealerHost) return;
            try {
                window.webkit.messageHandlers.spotifyBootstrapHandler.postMessage(Object.assign({}, collected));
            } catch(e) {}
        }

        function setAccessToken(token, expMs, isAnon) {
            if (!token || typeof token !== 'string') return;
            if (isAnon === true) {
                anonymousTokens.add(token);
                if (collected.accessToken === token) {
                    collected.accessToken = '';
                    collected.accessTokenExpirationMs = 0;
                }
                return;
            }
            if (anonymousTokens.has(token)) return;
            var isNew = (collected.accessToken !== token);
            var changed = isNew || (expMs > 0 && collected.accessTokenExpirationMs !== expMs);
            collected.accessToken = token;
            if (expMs && expMs > 0) {
                collected.accessTokenExpirationMs = expMs;
            } else if (isNew) {
                collected.accessTokenExpirationMs = 0;
            }
            if (changed) emitUpdate();
        }

        function setClientToken(token, expMs) {
            if (!token || typeof token !== 'string') return;
            var isNew = (collected.clientToken !== token);
            var changed = isNew || (expMs > 0 && collected.clientTokenExpirationMs !== expMs);
            collected.clientToken = token;
            if (expMs && expMs > 0) {
                collected.clientTokenExpirationMs = expMs;
            } else if (isNew) {
                collected.clientTokenExpirationMs = 0;
            }
            if (changed) emitUpdate();
        }

        function inspectRequestHost(rawUrl) {
            if (!rawUrl || typeof rawUrl !== 'string') return;
            try {
                var u = new URL(rawUrl, location.origin);
                if (isAllowedSpclientHost(u.hostname)) {
                    if (collected.spclientHost !== u.hostname) {
                        collected.spclientHost = u.hostname;
                        emitUpdate();
                    }
                }
            } catch(e) {}
        }

        function inspectHeaders(headers, requestUrl) {
            if (!headers) return;
            try {
                var u = new URL(requestUrl || location.href, location.origin);
                if (!isAllowedHostSuffix(u.hostname, 'spotify.com')) return;
                var getHeader = function(name) {
                    var target = name.toLowerCase();
                    if (typeof headers.get === 'function') return headers.get(name);
                    if (Array.isArray(headers)) {
                        for (var idx = 0; idx < headers.length; idx++) {
                            var pair = headers[idx];
                            if (Array.isArray(pair) && pair.length >= 2 && String(pair[0]).toLowerCase() === target) {
                                return pair[1];
                            }
                        }
                        return null;
                    }
                    for (var k in headers) {
                        if (k.toLowerCase() === target) return headers[k];
                    }
                    return null;
                };
                var auth = getHeader('authorization');
                if (auth && auth.toLowerCase().startsWith('bearer ')) {
                    setAccessToken(auth.substring(7).trim(), 0, false);
                }
                var ct = getHeader('client-token');
                if (ct) setClientToken(ct.trim(), 0);
                var ver = getHeader('spotify-app-version');
                if (ver && collected.appVersion !== ver) {
                    collected.appVersion = ver;
                    emitUpdate();
                }
            } catch(e) {}
        }

        function inspectJSONResponse(rawUrl, text) {
            if (!text || typeof text !== 'string') return;
            try {
                var data = JSON.parse(text);
                var tokenObj = (data.token && data.token.accessToken) ? data.token : ((data.session && data.session.accessToken) ? data.session : data);
                var token = tokenObj.accessToken || tokenObj.access_token || data.accessToken || data.access_token;
                var exp = tokenObj.accessTokenExpirationTimestampMs
                    || (tokenObj.expires_in ? Date.now() + tokenObj.expires_in * 1000 : 0)
                    || data.accessTokenExpirationTimestampMs
                    || (data.expires_in ? Date.now() + data.expires_in * 1000 : 0);
                var isAnon = (tokenObj.isAnonymous === true) || (tokenObj.is_anonymous === true) || (data.isAnonymous === true) || (data.is_anonymous === true);
                if (token) {
                    setAccessToken(token, exp, isAnon);
                }
                if (data.granted_token && data.granted_token.token) {
                    var cExp = data.granted_token.expires_after_seconds ? (Date.now() + data.granted_token.expires_after_seconds * 1000) : 0;
                    setClientToken(data.granted_token.token, cExp);
                }
                if (Array.isArray(data.dealer) && data.dealer.length > 0 && !collected.dealerHost) {
                    var dHost = String(data.dealer[0]).split(':')[0];
                    if (isAllowedDealerHost(dHost)) {
                        collected.dealerHost = dHost;
                        emitUpdate();
                    }
                }
                if (Array.isArray(data.spclient) && data.spclient.length > 0 && !collected.spclientHost) {
                    var sHost = String(data.spclient[0]).split(':')[0];
                    if (isAllowedSpclientHost(sHost)) {
                        collected.spclientHost = sHost;
                        emitUpdate();
                    }
                }
            } catch(e) {}
        }

        // Hook WebSocket to capture regional dealer host and access_token
        var OrigWebSocket = window.WebSocket;
        if (OrigWebSocket) {
            window.WebSocket = function(url, protocols) {
                try {
                    var rawUrl = (typeof url === 'string') ? url : (url && url.href ? url.href : String(url || ''));
                    if (rawUrl) {
                        var u = new URL(rawUrl);
                        if (isAllowedDealerHost(u.hostname)) {
                            if (collected.dealerHost !== u.hostname) {
                                collected.dealerHost = u.hostname;
                                emitUpdate();
                            }
                            var tok = u.searchParams.get('access_token');
                            if (tok) setAccessToken(tok, 0, false);
                        }
                    }
                } catch(e) {}
                return protocols !== undefined ? new OrigWebSocket(url, protocols) : new OrigWebSocket(url);
            };
            window.WebSocket.prototype = OrigWebSocket.prototype;
            window.WebSocket.CONNECTING = OrigWebSocket.CONNECTING;
            window.WebSocket.OPEN = OrigWebSocket.OPEN;
            window.WebSocket.CLOSING = OrigWebSocket.CLOSING;
            window.WebSocket.CLOSED = OrigWebSocket.CLOSED;
        }

        // Hook fetch passively
        var origFetch = window.fetch;
        if (origFetch) {
            window.fetch = async function(...args) {
                var reqUrl = '';
                try {
                    var arg0 = args[0];
                    reqUrl = (typeof arg0 === 'string') ? arg0 : (arg0 && (arg0.url || arg0.href) ? (arg0.url || arg0.href) : '');
                    inspectRequestHost(reqUrl);
                    if (arg0 && arg0.headers) inspectHeaders(arg0.headers, reqUrl);
                    if (args[1] && args[1].headers) inspectHeaders(args[1].headers, reqUrl);
                } catch(e) {}
                var response = await origFetch.apply(this, args);
                try {
                    var rawRespUrl = response.url || reqUrl;
                    var u = new URL(rawRespUrl, location.origin);
                    var lower = rawRespUrl.toLowerCase();
                    if (isAllowedHostSuffix(u.hostname, 'spotify.com') && (lower.indexOf('token') !== -1 || lower.indexOf('session') !== -1 || lower.indexOf('apresolve') !== -1)) {
                        var clone = response.clone();
                        clone.text().then(function(t) { inspectJSONResponse(rawRespUrl, t); }).catch(function() {});
                    }
                } catch(e) {}
                return response;
            };
        }

        // Hook XMLHttpRequest passively
        var origOpen = XMLHttpRequest.prototype.open;
        var origSend = XMLHttpRequest.prototype.send;
        var origSetHeader = XMLHttpRequest.prototype.setRequestHeader;

        XMLHttpRequest.prototype.open = function(method, url) {
            this._auraUrl = (typeof url === 'string') ? url : (url && url.href ? url.href : String(url || ''));
            inspectRequestHost(this._auraUrl);
            return origOpen.apply(this, arguments);
        };

        XMLHttpRequest.prototype.setRequestHeader = function(header, value) {
            try {
                var u = new URL(this._auraUrl || location.href, location.origin);
                if (isAllowedHostSuffix(u.hostname, 'spotify.com')) {
                    var lower = (header || '').toLowerCase();
                    if (lower === 'authorization' && typeof value === 'string' && value.toLowerCase().startsWith('bearer ')) {
                        setAccessToken(value.substring(7).trim(), 0, false);
                    } else if (lower === 'client-token' && typeof value === 'string') {
                        setClientToken(value.trim(), 0);
                    } else if (lower === 'spotify-app-version' && typeof value === 'string') {
                        if (collected.appVersion !== value) {
                            collected.appVersion = value;
                            emitUpdate();
                        }
                    }
                }
            } catch(e) {}
            return origSetHeader.apply(this, arguments);
        };

        XMLHttpRequest.prototype.send = function() {
            if (!this._auraLoadBound) {
                this._auraLoadBound = true;
                this.addEventListener('load', function() {
                    try {
                        var rawUrl = this.responseURL || this._auraUrl || '';
                        var u = new URL(rawUrl, location.origin);
                        var resolvedUrl = rawUrl.toLowerCase();
                        if (isAllowedHostSuffix(u.hostname, 'spotify.com') && (resolvedUrl.indexOf('token') !== -1 || resolvedUrl.indexOf('session') !== -1 || resolvedUrl.indexOf('apresolve') !== -1)) {
                            var payloadText = null;
                            if (!this.responseType || this.responseType === 'text') {
                                payloadText = this.responseText;
                            } else if (this.responseType === 'json' && this.response) {
                                payloadText = JSON.stringify(this.response);
                            }
                            if (payloadText) inspectJSONResponse(resolvedUrl, payloadText);
                        }
                    } catch(e) {}
                });
            }
            return origSend.apply(this, arguments);
        };

        function scanDOM() {
            try {
                var ids = ['session', 'config', 'initial-state', 'appServerConfig'];
                for (var i = 0; i < ids.length; i++) {
                    var el = document.getElementById(ids[i]);
                    if (el && el.textContent) {
                        inspectJSONResponse('dom://' + ids[i], el.textContent);
                    }
                }
            } catch(e) {}
        }

        if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', scanDOM);
        } else {
            scanDOM();
        }
        setTimeout(scanDOM, 800);
        setTimeout(scanDOM, 2000);
    })();
    """#

    public static func createWebViewConfiguration(scriptHandler: WKScriptMessageHandler) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()

        let userScript = WKUserScript(
            source: bootstrapInterceptorScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )

        let contentController = WKUserContentController()
        contentController.addUserScript(userScript)
        contentController.add(WeakScriptMessageHandler(delegate: scriptHandler), name: bootstrapMessageHandlerName)
        config.userContentController = contentController
        return config
    }
}

private struct BootstrapPayloadTransfer: Sendable {
    let accessToken: String
    let accessTokenExpirationMs: Double
    let clientToken: String
    let clientTokenExpirationMs: Double
    let dealerHost: String
    let spclientHost: String
    let appVersion: String

    init(from body: [String: Any]) {
        self.accessToken = (body["accessToken"] as? String) ?? ""
        self.accessTokenExpirationMs = Self.parseDouble(body["accessTokenExpirationMs"])
        self.clientToken = (body["clientToken"] as? String) ?? ""
        self.clientTokenExpirationMs = Self.parseDouble(body["clientTokenExpirationMs"])
        self.dealerHost = (body["dealerHost"] as? String) ?? ""
        self.spclientHost = (body["spclientHost"] as? String) ?? ""
        self.appVersion = (body["appVersion"] as? String) ?? ""
    }

    private static func parseDouble(_ value: Any?) -> Double {
        if let d = value as? Double, d.isFinite, d >= 0 { return d }
        if let i = value as? Int, i >= 0 { return Double(i) }
        if let s = value as? String, let d = Double(s), d.isFinite, d >= 0 { return d }
        return 0
    }
}

// MARK: - WKScriptMessageHandler
extension SpotifyConnectService: WKScriptMessageHandler {
    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.`protocol`.lowercased() == "https" else {
            return
        }
        let originHost = message.frameInfo.securityOrigin.host
        guard SpotifyBootstrapCredentials.isAllowedSpotifyDomain(originHost) else {
            return
        }
        guard message.name == Self.bootstrapMessageHandlerName,
              let body = message.body as? [String: Any] else {
            return
        }

        let transfer = BootstrapPayloadTransfer(from: body)
        self.handleCapturedBootstrapPayload(transfer)
    }
}

// MARK: - WKHTTPCookieStoreObserver
extension SpotifyConnectService: WKHTTPCookieStoreObserver {
    nonisolated public func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.cookieDebounceTask?.cancel()
            self.cookieDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled, let self = self else { return }
                await self.handleCookiesDidChange()
            }
        }
    }

    private func handleCookiesDidChange() async {
        guard !Task.isCancelled, !isLogoutCleanupPending else { return }
        let expectedCleanupGen = logoutCleanupGeneration
        let hasSPDC = await checkHasSPDC()
        guard !Task.isCancelled,
              !isLogoutCleanupPending,
              logoutCleanupGeneration == expectedCleanupGen else {
            return
        }
        if hasSPDC {
            if !isLoggedIn {
                isLoggedIn = true
                if isServiceActive && !isInteractiveLoginPresented {
                    connectDealerIfPossible()
                }
            }
        } else if isLoggedIn && !isInteractiveLoginPresented && ((credentials?.accessToken.isEmpty ?? true) || (credentials?.isAccessTokenExpiring(marginSeconds: 0) ?? true)) {
            logout()
        }
    }
}

// MARK: - WKNavigationDelegate
extension SpotifyConnectService: WKNavigationDelegate {
    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if webView == backgroundWebView,
           navigationAction.targetFrame?.isMainFrame == true,
           let url = navigationAction.request.url {
            if url.path.contains("/login") || url.host?.lowercased() == "accounts.spotify.com" {
                decisionHandler(.cancel)
                if isInteractiveLoginPresented {
                    cleanupBackgroundWebView()
                    if let cont = bootstrapContinuation {
                        bootstrapContinuation = nil
                        cont.resume(throwing: SpotifyConnectError.interactiveLoginInProgress)
                    }
                } else {
                    logout()
                }
                return
            }
        }
        decisionHandler(.allow)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if webView == backgroundWebView {
            handleBackgroundWebViewFailure(error: error)
        }
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if webView == backgroundWebView {
            handleBackgroundWebViewFailure(error: error)
        }
    }

    private func handleBackgroundWebViewFailure(error: Error) {
        if (error as? URLError)?.code == .cancelled || (error as NSError).code == NSURLErrorCancelled {
            return
        }
        refreshTimeoutItem?.cancel()
        refreshTimeoutItem = nil
        cleanupBackgroundWebView()
        if let cont = bootstrapContinuation {
            bootstrapContinuation = nil
            cont.resume(throwing: error)
        }
    }
}

// MARK: - Weak Script Message Handler
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var delegate: WKScriptMessageHandler?

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
        super.init()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - SwiftUI Login Sheet
public struct SpotifyWebLoginSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var spotifyService = SpotifyConnectService.shared
    @State private var isLoading: Bool = true
    @State private var estimatedProgress: Double = 0.0
    @State private var reloadTrigger: Bool = false

    public init() {}

    public var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                if spotifyService.isLogoutCleanupPending {
                    VStack(spacing: 12) {
                        ProgressView()
                            .scaleEffect(1.2)
                        Text("正在清理先前登入工作階段...")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    SpotifyWebViewRepresentable(
                        isLoading: $isLoading,
                        progress: $estimatedProgress,
                        reloadTrigger: $reloadTrigger
                    )
                    .edgesIgnoringSafeArea(.bottom)
                }

                if isLoading {
                    ProgressView(value: estimatedProgress)
                        .progressViewStyle(LinearProgressViewStyle(tint: .pink))
                        .frame(height: 2)
                }

                if spotifyService.isLoggedIn && !spotifyService.hasCompleteCredentials && !spotifyService.isLogoutCleanupPending {
                    HStack(spacing: 10) {
                        ProgressView()
                        VStack(alignment: .leading, spacing: 2) {
                            Text("正在同步 Connect 授權...")
                                .font(.subheadline)
                                .fontWeight(.medium)
                            if !spotifyService.credentialDiagnosticSummary.isEmpty {
                                Text(spotifyService.credentialDiagnosticSummary)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .shadow(radius: 6)
                    .padding(.top, 16)
                    .allowsHitTesting(false)
                }
            }
            .navigationTitle("登入 Spotify")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        reloadTrigger.toggle()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("重新載入")
                }
            }
            .onAppear {
                spotifyService.isInteractiveLoginPresented = true
            }
            .onDisappear {
                spotifyService.isInteractiveLoginPresented = false
                spotifyService.resumeConnectionAfterLoginIfNeeded()
            }
            .onChange(of: spotifyService.hasCompleteCredentials) { _, ready in
                if ready {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    dismiss()
                }
            }
        }
    }
}

public struct SpotifyWebViewRepresentable: UIViewRepresentable {
    @Binding var isLoading: Bool
    @Binding var progress: Double
    @Binding var reloadTrigger: Bool

    @MainActor
    public class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: SpotifyWebViewRepresentable
        var progressObservation: NSKeyValueObservation?
        var loadingObservation: NSKeyValueObservation?
        var lastReloadTrigger: Bool = false

        init(parent: SpotifyWebViewRepresentable) {
            self.parent = parent
            self.lastReloadTrigger = parent.reloadTrigger
        }

        public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
            }
            return nil
        }

        public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeUIView(context: Context) -> WKWebView {
        let config = SpotifyConnectService.createWebViewConfiguration(scriptHandler: SpotifyConnectService.shared)
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = SpotifyConnectService.desktopUserAgent
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator

        context.coordinator.progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak coordinator = context.coordinator] _, change in
            guard let progressValue = change.newValue else { return }
            Task { @MainActor in
                coordinator?.parent.progress = progressValue
            }
        }

        context.coordinator.loadingObservation = webView.observe(\.isLoading, options: [.new]) { [weak coordinator = context.coordinator] _, change in
            guard let loadingValue = change.newValue else { return }
            Task { @MainActor in
                coordinator?.parent.isLoading = loadingValue
            }
        }

        if let url = URL(string: "https://accounts.spotify.com/login?continue=https%3A%2F%2Fopen.spotify.com%2F") {
            webView.load(URLRequest(url: url))
        }

        return webView
    }

    public func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.lastReloadTrigger != reloadTrigger {
            context.coordinator.lastReloadTrigger = reloadTrigger
            if uiView.url == nil,
               let loginURL = URL(string: "https://accounts.spotify.com/login?continue=https%3A%2F%2Fopen.spotify.com%2F") {
                uiView.load(URLRequest(url: loginURL))
            } else {
                uiView.reload()
            }
        }
    }

    public static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.stopLoading()
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
        coordinator.progressObservation?.invalidate()
        coordinator.progressObservation = nil
        coordinator.loadingObservation?.invalidate()
        coordinator.loadingObservation = nil
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: SpotifyConnectService.bootstrapMessageHandlerName)
    }
}

// MARK: - Errors
public enum SpotifyConnectError: LocalizedError {
    case notAuthenticated
    case bootstrapFailed
    case bootstrapTimeout
    case backgroundRefreshBlocked
    case interactiveLoginInProgress

    public var errorDescription: String? {
        switch self {
        case .notAuthenticated:
            return String(localized: "尚未登入 Spotify 帳號")
        case .bootstrapFailed:
            return String(localized: "建立 Spotify 連線授權失敗，請重新登入")
        case .bootstrapTimeout:
            return String(localized: "Spotify 憑證同步逾時，請重新登入")
        case .backgroundRefreshBlocked:
            return String(localized: "背景模式下無法自動續期授權，請切回 App 重新同步")
        case .interactiveLoginInProgress:
            return String(localized: "正在進行 Spotify 互動登入")
        }
    }
}
