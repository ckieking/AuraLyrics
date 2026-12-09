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

    /// Returns true if the access token is expired or within the given safety margin (in seconds).
    public func isAccessTokenExpiring(marginSeconds: TimeInterval = 120, now: Date = Date()) -> Bool {
        guard accessTokenExpirationMs > 0 else { return false }
        let expirySec = accessTokenExpirationMs / 1000.0
        return now.timeIntervalSince1970 >= (expirySec - marginSeconds)
    }

    /// Derives the spclient host from the regional dealer host when spclientHost was not directly observed.
    public var resolvedSpclientHost: String {
        if !spclientHost.isEmpty {
            return spclientHost
        }
        if dealerHost.contains("-dealer.spotify.com") {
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

    /// Parses a Dealer WebSocket text message and returns a track snapshot if it carries a cluster update.
    public static func parseDealerMessage(
        _ text: String,
        receivedAtCFTime: CFTimeInterval,
        nowEpochMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> SpotifyTrackSnapshot? {
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        guard let uri = root["uri"] as? String,
              uri.hasPrefix("hm://connect-state/v1/cluster") else {
            return nil
        }

        let headers = (root["headers"] as? [String: Any]) ?? [:]
        let transferEncoding = headers.first(where: { $0.key.lowercased() == "transfer-encoding" })?.value as? String
        let isGzipped = transferEncoding?.lowercased().contains("gzip") ?? false

        guard let payloads = root["payloads"] as? [Any], let firstPayload = payloads.first else {
            return nil
        }

        if let dictPayload = firstPayload as? [String: Any] {
            return parseClusterObject(dictPayload, receivedAtCFTime: receivedAtCFTime, nowEpochMs: nowEpochMs)
        }

        if let strPayload = firstPayload as? String {
            if isGzipped, let rawBytes = Data(base64Encoded: strPayload), let gunzipped = decompressGzip(rawBytes) {
                return parseClusterJSONData(gunzipped, receivedAtCFTime: receivedAtCFTime, nowEpochMs: nowEpochMs)
            }
            if let directData = strPayload.data(using: .utf8),
               let snapshot = parseClusterJSONData(directData, receivedAtCFTime: receivedAtCFTime, nowEpochMs: nowEpochMs) {
                return snapshot
            }
            if let decodedData = Data(base64Encoded: strPayload) {
                if let gunzipped = decompressGzip(decodedData) {
                    return parseClusterJSONData(gunzipped, receivedAtCFTime: receivedAtCFTime, nowEpochMs: nowEpochMs)
                }
                return parseClusterJSONData(decodedData, receivedAtCFTime: receivedAtCFTime, nowEpochMs: nowEpochMs)
            }
        }

        return nil
    }

    /// Parses raw JSON data returned by `PUT /connect-state/v1/devices/hobs_*` or a decoded cluster payload.
    public static func parseClusterJSONData(
        _ data: Data,
        receivedAtCFTime: CFTimeInterval,
        nowEpochMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> SpotifyTrackSnapshot? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return parseClusterObject(root, receivedAtCFTime: receivedAtCFTime, nowEpochMs: nowEpochMs)
    }

    /// Parses a cluster dictionary (supporting either top-level `player_state` or nested `cluster.player_state`).
    public static func parseClusterObject(
        _ root: [String: Any],
        receivedAtCFTime: CFTimeInterval,
        nowEpochMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> SpotifyTrackSnapshot? {
        let clusterObj = (root["cluster"] as? [String: Any]) ?? root
        guard let playerState = clusterObj["player_state"] as? [String: Any] else {
            return nil
        }

        guard let track = playerState["track"] as? [String: Any] else {
            return nil
        }

        let trackURI = (track["uri"] as? String) ?? ""
        let metadata = (track["metadata"] as? [String: Any]) ?? [:]

        let isAdURI = trackURI.hasPrefix("spotify:ad:")
        let isAdMeta = (metadata["is_advertisement"] as? String)?.lowercased() == "true"
            || (metadata["is_advertisement"] as? Bool) == true
        if isAdURI || isAdMeta {
            return SpotifyTrackSnapshot(
                track: .placeholder,
                trackURI: trackURI,
                artworkURL: nil,
                isPlaying: false,
                progressMs: 0,
                capturedAt: receivedAtCFTime,
                isAdvertisement: true
            )
        }

        let title = (metadata["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else {
            return nil
        }

        let artist = extractArtists(from: metadata)
        let album = (metadata["album_title"] as? String) ?? ""
        let durationMs = parseInt64(playerState["duration"]) ?? parseInt64(metadata["duration"]) ?? 0
        let durationSec = max(0, Double(durationMs) / 1000.0)

        let isPaused = (playerState["is_paused"] as? Bool) ?? false
        let isPlayingFlag = (playerState["is_playing"] as? Bool) ?? true
        let isPlaying = isPlayingFlag && !isPaused

        let basePosMs = parseInt64(playerState["position_as_of_timestamp"])
            ?? parseInt64(playerState["position"])
            ?? 0
        let stateTimestampMs = parseInt64(playerState["timestamp"])
            ?? parseInt64(clusterObj["timestamp"])
            ?? nowEpochMs

        let clampedDeltaMs: Int64
        if isPlaying && stateTimestampMs > 0 {
            clampedDeltaMs = max(0, min(5_000, nowEpochMs - stateTimestampMs))
        } else {
            clampedDeltaMs = 0
        }
        let effectiveProgressMs = Int(max(0, basePosMs + clampedDeltaMs))

        let artworkURL = resolveArtworkURL(from: metadata)

        let trackInfo = TrackInfo(
            title: title,
            artist: artist,
            album: album,
            duration: durationSec,
            artworkData: nil,
            genre: ""
        )

        return SpotifyTrackSnapshot(
            track: trackInfo,
            trackURI: trackURI,
            artworkURL: artworkURL,
            isPlaying: isPlaying,
            progressMs: effectiveProgressMs,
            capturedAt: receivedAtCFTime,
            isAdvertisement: false
        )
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
            if raw.hasPrefix("https://") || raw.hasPrefix("http://") {
                return raw
            }
            if raw.hasPrefix("spotify:image:") {
                let hash = String(raw.dropFirst("spotify:image:".count))
                if !hash.isEmpty {
                    return "https://i.scdn.co/image/\(hash)"
                }
            }
        }
        return nil
    }

    /// Decompresses an RFC 1952 Gzip payload by stripping the Gzip header and inflating the raw deflate stream.
    public static func decompressGzip(_ data: Data) -> Data? {
        guard data.count > 18,
              data[0] == 0x1F,
              data[1] == 0x8B,
              data[2] == 0x08 else {
            return nil
        }

        let flags = data[3]
        var offset = 10

        // FEXTRA
        if (flags & 0x04) != 0 {
            guard offset + 2 <= data.count else { return nil }
            let extraLen = Int(data[offset]) | (Int(data[offset + 1]) << 8)
            offset += 2 + extraLen
        }
        // FNAME
        if (flags & 0x08) != 0 {
            while offset < data.count && data[offset] != 0 { offset += 1 }
            offset += 1
        }
        // FCOMMENT
        if (flags & 0x10) != 0 {
            while offset < data.count && data[offset] != 0 { offset += 1 }
            offset += 1
        }
        // FHCRC
        if (flags & 0x02) != 0 {
            offset += 2
        }

        // Trailer is 8 bytes (CRC32 + ISIZE)
        guard offset < data.count - 8 else { return nil }
        let deflateSlice = data.subdata(in: offset..<(data.count - 8))

        let bufferSize = max(65_536, deflateSlice.count * 8)
        let destinationBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { destinationBuffer.deallocate() }

        let decompressedCount = deflateSlice.withUnsafeBytes { sourcePtr -> Int in
            guard let baseAddress = sourcePtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_decode_buffer(
                destinationBuffer,
                bufferSize,
                baseAddress,
                deflateSlice.count,
                nil,
                COMPRESSION_ZLIB
            )
        }

        guard decompressedCount > 0 else { return nil }
        return Data(bytes: destinationBuffer, count: decompressedCount)
    }

    private static func parseInt64(_ value: Any?) -> Int64? {
        if let intVal = value as? Int64 { return intVal }
        if let intVal = value as? Int { return Int64(intVal) }
        if let doubleVal = value as? Double { return Int64(doubleVal) }
        if let strVal = value as? String { return Int64(strVal) }
        return nil
    }
}
