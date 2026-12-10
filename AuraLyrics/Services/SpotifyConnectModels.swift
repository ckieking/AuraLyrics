import Foundation
import Compression

/// Music playback source selection persisted across app launches.
public enum PlaybackSource: String, CaseIterable, Identifiable, Codable, Sendable {
    case appleMusic = "appleMusic"
    case spotify = "spotify"

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .appleMusic:
            return String(localized: "Apple Music")
        case .spotify:
            return String(localized: "Spotify")
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if raw == "spotifyWebAPI" || raw == "spotifyAppRemote" {
            self = .spotify
        } else {
            self = PlaybackSource(rawValue: raw) ?? .appleMusic
        }
    }
}

/// Session credentials and regional routing hosts captured passively from the web player.
public struct SpotifyBootstrapCredentials: Codable, Equatable, Sendable {
    public var accessToken: String
    public var accessTokenExpirationMs: Double
    public var clientToken: String
    public var clientTokenExpirationMs: Double
    public var dealerHost: String
    public var spclientHost: String
    public var appVersion: String

    public init(
        accessToken: String,
        accessTokenExpirationMs: Double = 0,
        clientToken: String = "",
        clientTokenExpirationMs: Double = 0,
        dealerHost: String = "",
        spclientHost: String = "",
        appVersion: String = ""
    ) {
        self.accessToken = accessToken
        self.accessTokenExpirationMs = accessTokenExpirationMs
        self.clientToken = clientToken
        self.clientTokenExpirationMs = clientTokenExpirationMs
        self.dealerHost = dealerHost
        self.spclientHost = spclientHost
        self.appVersion = appVersion
    }

    /// Indicates whether the minimum credentials required to open a Dealer socket and register state are present.
    public var isCompleteForConnect: Bool {
        !accessToken.isEmpty && !clientToken.isEmpty && !dealerHost.isEmpty
    }

    /// Indicates whether credentials are complete and neither access token nor client token is near expiration.
    public var isReadyForConnect: Bool {
        isCompleteForConnect
            && !isAccessTokenExpiring(marginSeconds: 120)
            && !isClientTokenExpiring(marginSeconds: 300)
    }

    /// Returns true if the access token is expired or within the given safety margin (in seconds).
    public func isAccessTokenExpiring(marginSeconds: TimeInterval = 120, now: Date = Date()) -> Bool {
        guard accessTokenExpirationMs > 0 else { return false }
        let expirySec = accessTokenExpirationMs / 1000.0
        return now.timeIntervalSince1970 >= (expirySec - marginSeconds)
    }

    /// Returns true if the client token is expired or within the given safety margin (in seconds).
    public func isClientTokenExpiring(marginSeconds: TimeInterval = 300, now: Date = Date()) -> Bool {
        guard clientTokenExpirationMs > 0 else { return false }
        let expirySec = clientTokenExpirationMs / 1000.0
        return now.timeIntervalSince1970 >= (expirySec - marginSeconds)
    }

    /// Validates whether a hostname belongs to `spotify.com` or one of its subdomains.
    public static func isAllowedSpotifyDomain(_ host: String) -> Bool {
        let lower = host.lowercased()
        guard !lower.isEmpty, !lower.hasPrefix(".") else { return false }
        return lower == "spotify.com" || lower.hasSuffix(".spotify.com")
    }

    /// Validates whether a hostname is a legitimate Spotify Dealer WebSocket host.
    public static func isAllowedDealerHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "dealer.spotify.com"
            || lower.range(of: #"\A[a-z0-9]([a-z0-9-]*[a-z0-9])?(-|\.)dealer\.spotify\.com\z"#, options: .regularExpression) != nil
    }

    /// Validates whether a hostname is a legitimate Spotify spclient host.
    public static func isAllowedSpclientHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "spclient.spotify.com"
            || lower == "spclient.wg.spotify.com"
            || lower.range(of: #"\A[a-z0-9]([a-z0-9-]*[a-z0-9])?(-|\.)spclient\.spotify\.com\z"#, options: .regularExpression) != nil
    }

    /// Derives the spclient host from the regional dealer host when spclientHost was not directly observed.
    public var resolvedSpclientHost: String {
        if !spclientHost.isEmpty && Self.isAllowedSpclientHost(spclientHost) {
            return spclientHost
        }
        if dealerHost.contains("-dealer.spotify.com") && Self.isAllowedDealerHost(dealerHost) {
            return dealerHost.replacingOccurrences(of: "-dealer.spotify.com", with: "-spclient.spotify.com")
        }
        return "spclient.wg.spotify.com"
    }
}

/// Real-time playback snapshot produced by Spotify Connect State pushes.
public struct SpotifyTrackSnapshot: Equatable, Sendable {
    public let track: TrackInfo
    public let trackURI: String
    public let artworkURL: String?
    public let isPlaying: Bool
    public let progressMs: Int
    public let capturedAt: CFTimeInterval
    public let isAdvertisement: Bool

    public init(
        track: TrackInfo,
        trackURI: String = "",
        artworkURL: String? = nil,
        isPlaying: Bool,
        progressMs: Int,
        capturedAt: CFTimeInterval,
        isAdvertisement: Bool = false
    ) {
        self.track = track
        self.trackURI = trackURI
        self.artworkURL = artworkURL
        self.isPlaying = isPlaying
        self.progressMs = progressMs
        self.capturedAt = capturedAt
        self.isAdvertisement = isAdvertisement
    }
}

/// Connection lifecycle state for diagnostic reporting and UI indicators.
public enum SpotifyConnectState: Equatable, Sendable {
    case disconnected
    case bootstrapping
    case connecting
    case connected
    case tokenExpired
    case error(String)
}

/// Result of parsing a Spotify Connect cluster payload.
public enum SpotifyClusterParseResult: Equatable, Sendable {
    case snapshot(SpotifyTrackSnapshot)
    case unresolvedTrack(uri: String, isPlaying: Bool, progressMs: Int, capturedAt: CFTimeInterval)
    case idle
}

/// Stateless parser for Spotify Dealer WebSocket frames and Connect State cluster JSON payloads.
public enum SpotifyClusterParser {
    /// Extracts `Spotify-Connection-Id` from a Dealer pusher connection message.
    public static func parseConnectionId(fromDealerJSON jsonData: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return nil
        }
        guard let uri = root["uri"] as? String,
              uri.hasPrefix("hm://pusher/v1/connections/") else {
            return nil
        }
        if let headers = root["headers"] as? [String: Any] {
            if let connId = headers["Spotify-Connection-Id"] as? String, !connId.isEmpty {
                return connId
            }
            for (key, value) in headers where key.lowercased() == "spotify-connection-id" {
                if let str = value as? String, !str.isEmpty {
                    return str
                }
            }
        }
        let suffix = String(uri.dropFirst("hm://pusher/v1/connections/".count))
        return suffix.isEmpty ? nil : suffix
    }

    private enum ClusterPayloadDecodeOutcome {
        case dictionary([String: Any], te: String, payloadCount: Int)
        case failure(String)
    }

    private static func sanitizedTransferEncoding(from root: [String: Any]) -> (safe: String, isGzipped: Bool) {
        let headers = (root["headers"] as? [String: Any]) ?? [:]
        let rawTE = headers.first(where: { $0.key.lowercased() == "transfer-encoding" })?.value as? String
        let lower = (rawTE ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let isGzipped = lower.contains("gzip")
        let filteredScalars = lower.unicodeScalars.filter {
            ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "," || $0 == "_" || $0 == "-"
        }.prefix(20)
        let filtered = String(String.UnicodeScalarView(filteredScalars))
        return (filtered.isEmpty ? "none" : filtered, isGzipped)
    }

    private static func decodeBase64JoinedOrChunked(_ chunks: [String]) -> Data? {
        let joined = chunks.count == 1 ? chunks[0] : chunks.joined()
        if let direct = Data(base64Encoded: joined, options: .ignoreUnknownCharacters), !direct.isEmpty {
            return direct
        }
        guard chunks.count > 1 else { return nil }
        var combined = Data()
        for chunk in chunks where !chunk.isEmpty {
            guard let part = Data(base64Encoded: chunk, options: .ignoreUnknownCharacters) else {
                return nil
            }
            combined.append(part)
        }
        return combined.isEmpty ? nil : combined
    }

    private static func decodeClusterPayload(from root: [String: Any]) -> ClusterPayloadDecodeOutcome {
        let teInfo = sanitizedTransferEncoding(from: root)

        guard let payloads = root["payloads"] as? [Any], let firstPayload = payloads.first else {
            return .failure("no_payloads te=\(teInfo.safe)")
        }

        if let dictPayload = firstPayload as? [String: Any] {
            return .dictionary(dictPayload, te: teInfo.safe, payloadCount: payloads.count)
        }

        let strChunks: [String]
        if let typed = payloads as? [String], !typed.isEmpty {
            strChunks = typed
        } else if let firstStr = firstPayload as? String {
            strChunks = [firstStr]
        } else {
            return .failure("te=\(teInfo.safe) n=\(payloads.count) ptype=other")
        }

        let joined = strChunks.count == 1 ? strChunks[0] : strChunks.joined()
        guard !joined.isEmpty else {
            return .failure("te=\(teInfo.safe) n=\(payloads.count) ptype=empty")
        }

        if teInfo.isGzipped {
            guard let rawBytes = decodeBase64JoinedOrChunked(strChunks) else {
                return .failure("te=\(teInfo.safe) n=\(payloads.count) ptype=str b64=fail")
            }
            guard let gunzipped = decompressGzip(rawBytes) else {
                return .failure("te=\(teInfo.safe) n=\(payloads.count) ptype=str gz=fail")
            }
            if let dict = (try? JSONSerialization.jsonObject(with: gunzipped)) as? [String: Any] {
                return .dictionary(dict, te: teInfo.safe, payloadCount: payloads.count)
            }
            return .failure("te=\(teInfo.safe) n=\(payloads.count) ptype=str gz_json=fail")
        }

        if let directData = joined.data(using: .utf8),
           let dict = (try? JSONSerialization.jsonObject(with: directData)) as? [String: Any] {
            return .dictionary(dict, te: teInfo.safe, payloadCount: payloads.count)
        }

        if strChunks.count > 1 {
            for chunk in strChunks.reversed() where !chunk.isEmpty {
                if let chunkData = chunk.data(using: .utf8),
                   let dict = (try? JSONSerialization.jsonObject(with: chunkData)) as? [String: Any] {
                    return .dictionary(dict, te: teInfo.safe, payloadCount: payloads.count)
                }
            }
        }

        let trimmed = joined.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            return .failure("te=\(teInfo.safe) n=\(payloads.count) ptype=str utf8_json=fail")
        }

        if let decodedData = decodeBase64JoinedOrChunked(strChunks) {
            if let gunzipped = decompressGzip(decodedData) {
                if let dict = (try? JSONSerialization.jsonObject(with: gunzipped)) as? [String: Any] {
                    return .dictionary(dict, te: teInfo.safe, payloadCount: payloads.count)
                }
                return .failure("te=\(teInfo.safe) n=\(payloads.count) ptype=str b64_gz_json=fail")
            }
            if let dict = (try? JSONSerialization.jsonObject(with: decodedData)) as? [String: Any] {
                return .dictionary(dict, te: teInfo.safe, payloadCount: payloads.count)
            }
            return .failure("te=\(teInfo.safe) n=\(payloads.count) ptype=str b64_json=fail")
        }

        return .failure("te=\(teInfo.safe) n=\(payloads.count) ptype=str utf8_json=fail")
    }

    /// Parses a Dealer WebSocket text message once, returning both the cluster parse result and a non-sensitive diagnostic summary.
    public static func parseDealerMessageWithDiagnostic(
        _ text: String,
        receivedAtCFTime: CFTimeInterval,
        nowEpochMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> (result: SpotifyClusterParseResult?, diagnostic: String?) {
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let uri = root["uri"] as? String,
              uri.hasPrefix("hm://connect-state/v1/cluster") else {
            return (nil, nil)
        }

        switch decodeClusterPayload(from: root) {
        case .dictionary(let dict, let te, let payloadCount):
            let parsed = parseClusterObject(dict, receivedAtCFTime: receivedAtCFTime, nowEpochMs: nowEpochMs)
            let diag = diagnoseClusterObject(dict, parsedResult: parsed, source: "WS", prefix: "te=\(te) n=\(payloadCount)")
            return (parsed, diag)
        case .failure(let reason):
            return (nil, "WS \(reason)")
        }
    }

    /// Parses a raw cluster JSON response once, returning both the cluster parse result and a non-sensitive diagnostic summary.
    public static func parseClusterJSONDataWithDiagnostic(
        _ data: Data,
        source: String,
        receivedAtCFTime: CFTimeInterval,
        nowEpochMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> (result: SpotifyClusterParseResult?, diagnostic: String) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, "\(source) json=invalid len=\(data.count)")
        }
        let parsed = parseClusterObject(root, receivedAtCFTime: receivedAtCFTime, nowEpochMs: nowEpochMs)
        let diag = diagnoseClusterObject(root, parsedResult: parsed, source: source)
        return (parsed, diag)
    }

    private static func diagnoseClusterObject(
        _ root: [String: Any],
        parsedResult: SpotifyClusterParseResult?,
        source: String,
        prefix: String = ""
    ) -> String {
        let clusterObj = (root["cluster"] as? [String: Any]) ?? root
        let hasActiveDevice = !((clusterObj["active_device_id"] as? String) ?? "").isEmpty
        let devCount = (clusterObj["devices"] as? [String: Any])?.count ?? 0
        let playerState = clusterObj["player_state"] as? [String: Any]

        let psSummary: String
        if let playerState = playerState {
            let psKeys = playerState.keys.sorted().prefix(6).joined(separator: ",")
            psSummary = "yes(\(playerState.count):\(psKeys))"
        } else {
            let clusterKeys = clusterObj.keys.sorted().prefix(6).joined(separator: ",")
            psSummary = "nil(ck:\(clusterKeys))"
        }

        let playStr = parseBool(playerState?["is_playing"]).map { $0 ? "T" : "F" } ?? "nil"
        let pauseStr = parseBool(playerState?["is_paused"]).map { $0 ? "T" : "F" } ?? "nil"

        let track = playerState?["track"] as? [String: Any]
        let trkSummary = track != nil ? "yes" : (playerState?["track"] != nil ? "other" : "no")

        let trackURI = (track?["uri"] as? String) ?? ""
        let uriPrefix: String
        if trackURI.isEmpty {
            uriPrefix = "empty"
        } else if trackURI.hasPrefix("spotify:track:") {
            uriPrefix = "spotify:track:"
        } else if trackURI.hasPrefix("spotify:ad:") {
            uriPrefix = "spotify:ad:"
        } else if trackURI.hasPrefix("spotify:episode:") {
            uriPrefix = "spotify:episode:"
        } else if trackURI.hasPrefix("spotify:local:") {
            uriPrefix = "spotify:local:"
        } else {
            uriPrefix = "other"
        }

        let rawMeta = track?["metadata"]
        let metaShape: String
        if let d = rawMeta as? [String: Any] {
            metaShape = "dict(\(d.count))"
        } else if let a = rawMeta as? [Any] {
            metaShape = "arr(\(a.count))"
        } else if rawMeta == nil {
            metaShape = "nil"
        } else {
            metaShape = "other"
        }
        let metaKeyList = normalizeMetadata(rawMeta).keys.sorted().prefix(6).joined(separator: ",")
        let metaDesc = metaKeyList.isEmpty ? metaShape : "\(metaShape)[\(metaKeyList)]"

        let resDesc: String
        switch parsedResult {
        case .snapshot(let snap):
            resDesc = snap.isAdvertisement ? "ad" : "snap"
        case .unresolvedTrack:
            resDesc = "unres"
        case .idle:
            if playerState == nil {
                resDesc = "idle(no_ps)"
            } else if track == nil {
                resDesc = "idle(no_trk)"
            } else {
                resDesc = "idle(no_title)"
            }
        case nil:
            resDesc = "nil"
        }

        var parts = [source]
        if !prefix.isEmpty {
            parts.append(prefix)
        }
        parts.append("active=\(hasActiveDevice ? "yes" : "no")")
        parts.append("devs=\(devCount)")
        parts.append("ps=\(psSummary)")
        parts.append("play=\(playStr)/\(pauseStr)")
        parts.append("trk=\(trkSummary)")
        parts.append("uri=\(uriPrefix)")
        parts.append("meta=\(metaDesc)")
        parts.append("res=\(resDesc)")
        return parts.joined(separator: " ")
    }

    /// Parses a Dealer WebSocket text message and returns a cluster parse result if it carries a cluster update.
    public static func parseDealerMessage(
        _ text: String,
        receivedAtCFTime: CFTimeInterval,
        nowEpochMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> SpotifyClusterParseResult? {
        parseDealerMessageWithDiagnostic(text, receivedAtCFTime: receivedAtCFTime, nowEpochMs: nowEpochMs).result
    }

    /// Parses raw JSON data returned by `PUT /connect-state/v1/devices/hobs_*` or a decoded cluster payload.
    public static func parseClusterJSONData(
        _ data: Data,
        receivedAtCFTime: CFTimeInterval,
        nowEpochMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> SpotifyClusterParseResult? {
        parseClusterJSONDataWithDiagnostic(data, source: "PUT", receivedAtCFTime: receivedAtCFTime, nowEpochMs: nowEpochMs).result
    }

    /// Parses a cluster dictionary (supporting either top-level `player_state` or nested `cluster.player_state`).
    public static func parseClusterObject(
        _ root: [String: Any],
        receivedAtCFTime: CFTimeInterval,
        nowEpochMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> SpotifyClusterParseResult? {
        let clusterObj = (root["cluster"] as? [String: Any]) ?? root
        guard let playerState = clusterObj["player_state"] as? [String: Any] else {
            if root["cluster"] != nil || clusterObj["active_device_id"] != nil || clusterObj["devices"] != nil {
                return .idle
            }
            return nil
        }

        guard let track = playerState["track"] as? [String: Any] else {
            return .idle
        }

        let trackURI = (track["uri"] as? String) ?? ""
        let metadata = normalizeMetadata(track["metadata"])

        let isAdURI = trackURI.hasPrefix("spotify:ad:")
        let isAdMeta = parseBool(metadata["is_advertisement"]) == true
        if isAdURI || isAdMeta {
            return .snapshot(SpotifyTrackSnapshot(
                track: .placeholder,
                trackURI: trackURI,
                artworkURL: nil,
                isPlaying: false,
                progressMs: 0,
                capturedAt: receivedAtCFTime,
                isAdvertisement: true
            ))
        }

        let metaTitle = (metadata["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fallbackName = (track["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = metaTitle.isEmpty ? fallbackName : metaTitle

        let durationMs = parseInt64(playerState["duration"]) ?? parseInt64(metadata["duration"]) ?? 0
        let durationSec = max(0, Double(durationMs) / 1000.0)

        let isPaused = parseBool(playerState["is_paused"]) ?? false
        let isPlayingFlag = parseBool(playerState["is_playing"]) ?? false
        let isPlaying = isPlayingFlag && !isPaused

        let basePosMs = parseInt64(playerState["position_as_of_timestamp"])
            ?? parseInt64(playerState["position"])
            ?? 0
        let stateTimestampMs = parseInt64(playerState["timestamp"])
            ?? parseInt64(clusterObj["timestamp"])
            ?? nowEpochMs

        let deltaMs: Int64
        if isPlaying && stateTimestampMs > 0 {
            deltaMs = max(0, nowEpochMs - stateTimestampMs)
        } else {
            deltaMs = 0
        }
        let (sum, overflow) = basePosMs.addingReportingOverflow(deltaMs)
        let rawProgressMs = overflow ? Int64.max : max(0, sum)
        let clampedProgressMs = durationMs > 0 ? min(rawProgressMs, durationMs) : rawProgressMs
        let effectiveProgressMs = Int(min(clampedProgressMs, Int64(Int.max)))

        guard !title.isEmpty else {
            if trackURI.hasPrefix("spotify:track:") {
                return .unresolvedTrack(
                    uri: trackURI,
                    isPlaying: isPlaying,
                    progressMs: effectiveProgressMs,
                    capturedAt: receivedAtCFTime
                )
            }
            return .idle
        }

        let artist = extractArtists(from: metadata)
        let album = (metadata["album_title"] as? String) ?? ""

        let artworkURL = resolveArtworkURL(from: metadata)

        let trackInfo = TrackInfo(
            title: title,
            artist: artist,
            album: album,
            duration: durationSec,
            artworkData: nil,
            genre: ""
        )

        return .snapshot(SpotifyTrackSnapshot(
            track: trackInfo,
            trackURI: trackURI,
            artworkURL: artworkURL,
            isPlaying: isPlaying,
            progressMs: effectiveProgressMs,
            capturedAt: receivedAtCFTime,
            isAdvertisement: false
        ))
    }

    /// Combines `artist_name` and numbered `artist_name:1..n` metadata keys into a comma-separated string.
    public static func extractArtists(from metadata: [String: Any]) -> String {
        var names: [String] = []
        if let primary = metadata["artist_name"] as? String, !primary.isEmpty {
            names.append(primary)
        }
        var index = 1
        while let extra = metadata["artist_name:\(index)"] as? String, !extra.isEmpty {
            if !names.contains(extra) {
                names.append(extra)
            }
            index += 1
        }
        return names.joined(separator: ", ")
    }

    /// Resolves `spotify:image:<hash>` or direct HTTPS image metadata into a fetchable CDN URL.
    public static func resolveArtworkURL(from metadata: [String: Any]) -> String? {
        let candidateKeys = [
            "image_xlarge_url",
            "image_large_url",
            "image_url",
            "image_small_url"
        ]
        for key in candidateKeys {
            guard let raw = metadata[key] as? String, !raw.isEmpty else { continue }
            if raw.hasPrefix("https://"), let parsed = URL(string: raw), parsed.host != nil {
                return raw
            }
            if raw.hasPrefix("http://") {
                let upgraded = "https://" + String(raw.dropFirst("http://".count))
                if let parsed = URL(string: upgraded), parsed.host != nil {
                    return upgraded
                }
            }
            if raw.hasPrefix("spotify:image:") {
                let hash = String(raw.dropFirst("spotify:image:".count))
                if !hash.isEmpty, hash.range(of: #"\A[A-Za-z0-9_-]+\z"#, options: .regularExpression) != nil {
                    return "https://i.scdn.co/image/\(hash)"
                }
            }
        }
        return nil
    }

    /// Decompresses an RFC 1952 Gzip payload by stripping the Gzip header and streaming-inflating the raw deflate stream.
    public static func decompressGzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 18,
              bytes[0] == 0x1F,
              bytes[1] == 0x8B,
              bytes[2] == 0x08 else {
            return nil
        }

        let flags = bytes[3]
        var offset = 10

        // FEXTRA
        if (flags & 0x04) != 0 {
            guard offset + 2 <= bytes.count else { return nil }
            let extraLen = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            offset += 2 + extraLen
        }
        // FNAME
        if (flags & 0x08) != 0 {
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        // FCOMMENT
        if (flags & 0x10) != 0 {
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        // FHCRC
        if (flags & 0x02) != 0 {
            offset += 2
        }

        // Trailer is 8 bytes (CRC32 + ISIZE)
        guard offset < bytes.count - 8 else { return nil }
        let deflateCount = (bytes.count - 8) - offset
        guard deflateCount > 0 else { return nil }

        let dummyPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummyPtr.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummyPtr,
            dst_size: 0,
            src_ptr: UnsafePointer(dummyPtr),
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 16_384
        let maxDecompressedBytes = 4 * 1024 * 1024
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuffer.deallocate() }

        var output = Data()
        let succeeded = bytes.withUnsafeBufferPointer { srcBuffer -> Bool in
            guard let base = srcBuffer.baseAddress else { return false }
            stream.src_ptr = base.advanced(by: offset)
            stream.src_size = deflateCount

            while true {
                let prevSrcSize = stream.src_size
                stream.dst_ptr = dstBuffer
                stream.dst_size = chunkSize
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    if output.count + produced > maxDecompressedBytes {
                        return false
                    }
                    output.append(dstBuffer, count: produced)
                }
                if status == COMPRESSION_STATUS_END {
                    return true
                }
                if status == COMPRESSION_STATUS_ERROR {
                    return false
                }
                if produced == 0 && stream.src_size == prevSrcSize {
                    return false
                }
            }
        }

        return succeeded ? output : nil
    }

    /// Normalizes Connect State track metadata from either a key-value dictionary or an array of `{key, value}` entries.
    public static func normalizeMetadata(_ raw: Any?) -> [String: Any] {
        if let dict = raw as? [String: Any] {
            return dict.filter { !($0.value is NSNull) }
        }
        if let entries = raw as? [Any] {
            var dict: [String: Any] = [:]
            dict.reserveCapacity(entries.count)
            for case let entry as [String: Any] in entries {
                if let key = entry["key"] as? String,
                   !key.isEmpty,
                   let value = entry["value"],
                   !(value is NSNull) {
                    dict[key] = value
                }
            }
            return dict
        }
        return [:]
    }

    private static func parseBool(_ value: Any?) -> Bool? {
        if let boolVal = value as? Bool { return boolVal }
        if let intVal = value as? Int {
            if intVal == 1 { return true }
            if intVal == 0 { return false }
            return nil
        }
        if let int64Val = value as? Int64 {
            if int64Val == 1 { return true }
            if int64Val == 0 { return false }
            return nil
        }
        if let doubleVal = value as? Double, doubleVal.isFinite {
            if doubleVal == 1.0 { return true }
            if doubleVal == 0.0 { return false }
            return nil
        }
        if let strVal = value as? String {
            switch strVal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1":
                return true
            case "false", "0":
                return false
            default:
                return nil
            }
        }
        return nil
    }

    private static func parseInt64(_ value: Any?) -> Int64? {
        if let intVal = value as? Int64 { return intVal }
        if let intVal = value as? Int { return Int64(intVal) }
        if let doubleVal = value as? Double, doubleVal.isFinite { return Int64(exactly: doubleVal.rounded(.towardZero)) }
        if let strVal = value as? String { return Int64(strVal) }
        return nil
    }
}
