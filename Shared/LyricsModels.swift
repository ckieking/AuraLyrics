import Foundation

/// Basic track metadata.
public struct TrackInfo: Codable, Equatable, Sendable {
    public var title: String
    public var artist: String
    public var album: String
    public var duration: TimeInterval
    public var artworkData: Data?
    public var genre: String

    public init(
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval,
        artworkData: Data? = nil,
        genre: String = ""
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.artworkData = artworkData
        self.genre = genre
    }

    enum CodingKeys: String, CodingKey {
        case title, artist, album, duration, artworkData, genre
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.title = try container.decode(String.self, forKey: .title)
        self.artist = try container.decode(String.self, forKey: .artist)
        self.album = try container.decode(String.self, forKey: .album)
        self.duration = try container.decode(TimeInterval.self, forKey: .duration)
        self.artworkData = try container.decodeIfPresent(Data.self, forKey: .artworkData)
        self.genre = try container.decodeIfPresent(String.self, forKey: .genre) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(title, forKey: .title)
        try container.encode(artist, forKey: .artist)
        try container.encode(album, forKey: .album)
        try container.encode(duration, forKey: .duration)
        try container.encodeIfPresent(artworkData, forKey: .artworkData)
        try container.encode(genre, forKey: .genre)
    }

    public static let placeholder = TrackInfo(
        title: String(localized: "尚未播放音樂"),
        artist: String(localized: "請在 Apple Music 播放歌曲"),
        album: "AuraLyrics",
        duration: 0,
        genre: ""
    )
}

/// Syllable-level timing metadata for synchronized karaoke text.
public struct LyricSyllable: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var text: String
    public var timeMs: Int
    public var durationMs: Int

    public init(
        id: UUID = UUID(),
        text: String,
        timeMs: Int,
        durationMs: Int = 0
    ) {
        self.id = id
        self.text = text
        self.timeMs = timeMs
        self.durationMs = durationMs
    }
}

/// Single-line timed lyric model.
public struct LyricLine: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    /// Line start timestamp in milliseconds.
    public var timeMs: Int
    /// Original lyric text.
    public var text: String
    /// Translated lyric text, or nil if unavailable.
    public var translation: String?
    /// Word or syllable timing data when available.
    public var syllables: [LyricSyllable]?
    /// Explicit line end timestamp in milliseconds, derived from trailing blank/marker lines.
    public var explicitEndTimeMs: Int?

    public init(
        id: UUID = UUID(),
        timeMs: Int,
        text: String,
        translation: String? = nil,
        syllables: [LyricSyllable]? = nil,
        explicitEndTimeMs: Int? = nil
    ) {
        self.id = id
        self.timeMs = timeMs
        self.text = text
        self.translation = translation
        self.syllables = syllables
        self.explicitEndTimeMs = explicitEndTimeMs
    }

    /// Indicates whether the line has explicit end-time information from syllables or marker lines.
    public var hasExplicitEndTiming: Bool {
        if let syllables = syllables, !syllables.isEmpty {
            return true
        }
        return explicitEndTimeMs != nil
    }

    /// Exact or estimated end timestamp in milliseconds for interlude detection.
    public var estimatedEndTimeMs: Int {
        if let syllables = syllables, let last = syllables.last {
            return max(timeMs, last.timeMs + max(50, last.durationMs))
        }
        if let explicitEndTimeMs = explicitEndTimeMs {
            return max(timeMs, explicitEndTimeMs)
        }
        return timeMs + Self.estimateSingingDurationMs(for: text)
    }

    /// Estimates singing duration (clamped to 1,500ms–5,000ms) from CJK character and word counts.
    private static func estimateSingingDurationMs(for text: String) -> Int {
        var cjkCount = 0
        var nonCJKWordCount = 0
        var inNonCJKWord = false

        for scalar in text.unicodeScalars {
            let v = scalar.value
            let isCJK = (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x3040...0x309F).contains(v)
                || (0x30A0...0x30FF).contains(v)
                || (0xAC00...0xD7AF).contains(v)

            if isCJK {
                cjkCount += 1
                if inNonCJKWord {
                    inNonCJKWord = false
                }
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar) || CharacterSet.punctuationCharacters.contains(scalar) {
                if inNonCJKWord {
                    inNonCJKWord = false
                }
            } else {
                if !inNonCJKWord {
                    nonCJKWordCount += 1
                    inNonCJKWord = true
                }
            }
        }

        let rawDuration = cjkCount * 280 + nonCJKWordCount * 250
        return min(5000, max(1500, rawDuration))
    }
}

/// Active intro or interlude window for rhythm indicator rendering.
public struct InterludeWindow: Equatable, Sendable {
    /// Preceding lyric line index, or nil during the track intro.
    public let afterLineIndex: Int?
    /// Index of the upcoming lyric line following the interlude.
    public let nextLineIndex: Int
    /// Interlude start timestamp in milliseconds (0 for intro).
    public let startMs: Int
    /// Interlude end timestamp in milliseconds (when vocal focus transitions).
    public let endMs: Int
    /// Timestamp in milliseconds when the visual dot row begins collapsing ahead of vocal onset.
    public var visualCollapseStartMs: Int {
        max(startMs + 1, endMs - (SyncedLyrics.interludeCollapseLeadMs - SyncedLyrics.interludeFocusLeadMs))
    }

    public init(afterLineIndex: Int?, nextLineIndex: Int, startMs: Int, endMs: Int) {
        self.afterLineIndex = afterLineIndex
        self.nextLineIndex = nextLineIndex
        self.startMs = startMs
        self.endMs = endMs
    }
}

/// Synchronized lyrics container with metadata.
public struct SyncedLyrics: Identifiable, Codable, Equatable, Sendable {
    public var id: String { "\(trackTitle)-\(artistName)-\(source)-\(lines.count)-\(lines.first?.timeMs ?? 0)-\(lines.last?.timeMs ?? 0)-\(hasSyllables ? "ws" : "ls")" }
    public var trackTitle: String
    public var artistName: String
    public var lines: [LyricLine]
    /// Songwriter and production credits.
    public var credits: [String]
    /// Manual timing offset in milliseconds (positive advances lyrics, negative delays).
    public var offsetMs: Int
    /// Lyric provider source identifier (e.g. "LRCLIB", "NetEase", "Local").
    public var source: String
    /// Target language code for translation (e.g. "zh-Hant", "en", "ja").
    public var translationTargetLanguage: String?

    public init(
        trackTitle: String,
        artistName: String,
        lines: [LyricLine],
        credits: [String] = [],
        offsetMs: Int = 0,
        source: String = "Unknown",
        translationTargetLanguage: String? = nil
    ) {
        self.trackTitle = trackTitle
        self.artistName = artistName
        self.lines = lines
        self.credits = credits
        self.offsetMs = offsetMs
        self.source = source
        self.translationTargetLanguage = translationTargetLanguage
    }

    enum CodingKeys: String, CodingKey {
        case trackTitle, artistName, lines, credits, offsetMs, source, translationTargetLanguage
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.trackTitle = try container.decode(String.self, forKey: .trackTitle)
        self.artistName = try container.decode(String.self, forKey: .artistName)
        self.lines = try container.decode([LyricLine].self, forKey: .lines)
        self.credits = try container.decodeIfPresent([String].self, forKey: .credits) ?? []
        self.offsetMs = try container.decode(Int.self, forKey: .offsetMs)
        self.source = try container.decode(String.self, forKey: .source)
        self.translationTargetLanguage = try container.decodeIfPresent(String.self, forKey: .translationTargetLanguage)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(trackTitle, forKey: .trackTitle)
        try container.encode(artistName, forKey: .artistName)
        try container.encode(lines, forKey: .lines)
        try container.encode(credits, forKey: .credits)
        try container.encode(offsetMs, forKey: .offsetMs)
        try container.encode(source, forKey: .source)
        try container.encodeIfPresent(translationTargetLanguage, forKey: .translationTargetLanguage)
    }

    public static let empty = SyncedLyrics(
        trackTitle: "",
        artistName: "",
        lines: [],
        credits: [],
        offsetMs: 0,
        source: "None"
    )

    /// Indicates whether syllable-level timing data is present.
    public var hasSyllables: Bool {
        lines.contains { line in
            if let syllables = line.syllables, !syllables.isEmpty {
                return true
            }
            return false
        }
    }

    /// Indicates whether valid translation text is present.
    public var hasTranslation: Bool {
        lines.contains { line in
            if let trans = line.translation, !trans.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            return false
        }
    }

    /// Computes active lyric line index for given playback timestamp and offset.
    public func currentLineIndex(at currentPlaybackTimeMs: Int, globalOffsetMs: Int = 0) -> Int? {
        guard !lines.isEmpty else { return nil }
        let adjustedTime = currentPlaybackTimeMs + globalOffsetMs + offsetMs

        // Check if playback position is prior to the first lyric line.
        if adjustedTime < lines[0].timeMs {
            return nil
        }

        // Binary search for the line with maximum start time <= adjustedTime.
        var low = 0
        var high = lines.count - 1
        var resultIndex = 0

        while low <= high {
            let mid = (low + high) / 2
            if lines[mid].timeMs <= adjustedTime {
                resultIndex = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return resultIndex
    }

    public static let interludeCollapseLeadMs = 120
    public static let interludeFocusLeadMs = 120
    private static let minimumInterludeGapMs = 5000
    private static let minimumPlainLrcStartGapMs = 8000

    /// Builds an interlude window between two adjacent lines if the singing gap qualifies.
    private func interludeWindow(after currentIndex: Int) -> InterludeWindow? {
        guard currentIndex + 1 < lines.count else { return nil }

        let currentLine = lines[currentIndex]
        let nextLine = lines[currentIndex + 1]
        let lineEndMs = min(nextLine.timeMs, currentLine.estimatedEndTimeMs)
        let remainingGapMs = nextLine.timeMs - lineEndMs

        guard remainingGapMs >= Self.minimumInterludeGapMs else {
            return nil
        }

        if !currentLine.hasExplicitEndTiming {
            let startToStartGapMs = nextLine.timeMs - currentLine.timeMs
            guard startToStartGapMs >= Self.minimumPlainLrcStartGapMs else {
                return nil
            }
        }

        return InterludeWindow(
            afterLineIndex: currentIndex,
            nextLineIndex: currentIndex + 1,
            startMs: lineEndMs,
            endMs: nextLine.timeMs - Self.interludeFocusLeadMs
        )
    }

    /// Returns unified lyric line index, active interlude window, and dot-row visibility at the given timestamp.
    public func playbackFocusState(
        at currentPlaybackTimeMs: Int,
        globalOffsetMs: Int = 0,
        includeInterludes: Bool = true
    ) -> (lineIndex: Int?, interlude: InterludeWindow?, isInterludeRowVisible: Bool) {
        guard !lines.isEmpty else { return (nil, nil, false) }
        let adjustedTime = currentPlaybackTimeMs + globalOffsetMs + offsetMs

        if adjustedTime < lines[0].timeMs {
            guard includeInterludes, adjustedTime >= 0, lines[0].timeMs >= Self.minimumInterludeGapMs else {
                return (nil, nil, false)
            }
            let focusCutoffMs = lines[0].timeMs - Self.interludeFocusLeadMs
            if adjustedTime >= focusCutoffMs {
                return (0, nil, false)
            }
            let window = InterludeWindow(
                afterLineIndex: nil,
                nextLineIndex: 0,
                startMs: 0,
                endMs: focusCutoffMs
            )
            return (nil, window, adjustedTime < window.visualCollapseStartMs)
        }

        guard let currentIndex = currentLineIndex(at: currentPlaybackTimeMs, globalOffsetMs: globalOffsetMs) else {
            return (nil, nil, false)
        }

        if includeInterludes, let window = interludeWindow(after: currentIndex) {
            let nextLineTimeMs = lines[window.nextLineIndex].timeMs
            if adjustedTime >= window.endMs && adjustedTime < nextLineTimeMs {
                return (window.nextLineIndex, nil, false)
            }
            if adjustedTime >= window.startMs && adjustedTime < window.endMs {
                return (currentIndex, window, adjustedTime < window.visualCollapseStartMs)
            }
        }

        return (currentIndex, nil, false)
    }

    /// Returns the active intro or interlude window at the given playback timestamp, or nil when singing.
    public func activeInterlude(at currentPlaybackTimeMs: Int, globalOffsetMs: Int = 0) -> InterludeWindow? {
        return playbackFocusState(at: currentPlaybackTimeMs, globalOffsetMs: globalOffsetMs, includeInterludes: true).interlude
    }

    /// Returns the next state transition timestamp in lyric-timeline milliseconds, or nil after the final line.
    public func nextTransitionTimestampMs(
        at currentPlaybackTimeMs: Int,
        globalOffsetMs: Int = 0,
        includeInterludes: Bool = true
    ) -> Int? {
        guard !lines.isEmpty else { return nil }
        let adjustedTime = currentPlaybackTimeMs + globalOffsetMs + offsetMs

        if adjustedTime < lines[0].timeMs {
            if includeInterludes, lines[0].timeMs >= Self.minimumInterludeGapMs {
                let introCollapseMs = max(1, lines[0].timeMs - Self.interludeCollapseLeadMs)
                if adjustedTime < introCollapseMs {
                    return introCollapseMs
                }
                let introFocusMs = max(1, lines[0].timeMs - Self.interludeFocusLeadMs)
                if adjustedTime < introFocusMs {
                    return introFocusMs
                }
            }
            return lines[0].timeMs
        }

        guard let currentIndex = currentLineIndex(at: currentPlaybackTimeMs, globalOffsetMs: globalOffsetMs),
              currentIndex + 1 < lines.count else {
            return nil
        }

        if includeInterludes, let window = interludeWindow(after: currentIndex) {
            if adjustedTime < window.startMs {
                return window.startMs
            }
            if adjustedTime < window.visualCollapseStartMs {
                return window.visualCollapseStartMs
            }
            if adjustedTime < window.endMs {
                return window.endMs
            }
        }

        return lines[currentIndex + 1].timeMs
    }
}

/// Lyrics display engine mode.
public enum DisplayEngineMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case automatic = "auto"
    case pipCapsule = "pip"
    case liveActivity = "dynamicIsland"
    case both = "both"

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .automatic: return String(localized: "自動選擇（依環境推薦）")
        case .pipCapsule: return String(localized: "子母畫面 (PiP) 懸浮膠囊")
        case .liveActivity: return String(localized: "原生動態島 / 即時動態")
        case .both: return String(localized: "雙模式並行")
        }
    }
}

/// Lyrics provider source platform.
public enum LyricsSource: String, CaseIterable, Identifiable, Codable, Sendable {
    case musixmatch = "Musixmatch"
    case netease = "NetEase"
    case lrclib = "LRCLIB"
    case petitlyrics = "PetitLyrics"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .musixmatch: return "Musixmatch"
        case .netease: return String(localized: "網易雲音樂 (NetEase)")
        case .lrclib: return "LRCLIB"
        case .petitlyrics: return "PetitLyrics"
        }
    }
}

/// Language profile for provider search priority ordering.
public enum LyricsLanguageProfile: String, CaseIterable, Identifiable, Codable, Sendable {
    case western = "western"
    case asian = "asian"
    case japanese = "japanese"

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .western: return String(localized: "歐美 / 預設")
        case .asian: return String(localized: "華語 / 亞洲")
        case .japanese: return String(localized: "日語")
        }
    }
}

/// Provider search priority item differentiating platform and sync granularity.
public struct LyricsSearchPriorityItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var source: LyricsSource
    public var isWordSync: Bool
    public var isEnabled: Bool

    public init(id: String, source: LyricsSource, isWordSync: Bool, isEnabled: Bool = true) {
        self.id = id
        self.source = source
        self.isWordSync = isWordSync
        self.isEnabled = isEnabled
    }

    public var title: String {
        source.displayName
    }

    public var subtitle: String {
        if isWordSync {
            switch source {
            case .musixmatch:
                return String(localized: "逐字時間軸 (Richsync)")
            case .netease:
                return String(localized: "逐字時間軸 (YRC/KRC)")
            case .lrclib:
                return String(localized: "逐字時間軸 (Enhanced LRC)")
            case .petitlyrics:
                return String(localized: "逐字時間軸 (WSY)")
            }
        } else {
            return String(localized: "普通逐行時間軸 (LRC)")
        }
    }

    public var icon: String {
        switch source {
        case .musixmatch:
            return "waveform.badge.mic"
        case .netease:
            return "cloud.fill"
        case .lrclib:
            return "music.note.list"
        case .petitlyrics:
            return "sparkles.rectangle.stack"
        }
    }

    public static func defaultList(for profile: LyricsLanguageProfile) -> [LyricsSearchPriorityItem] {
        switch profile {
        case .japanese:
            return [
                LyricsSearchPriorityItem(id: "petitlyrics_word", source: .petitlyrics, isWordSync: true, isEnabled: true),
                LyricsSearchPriorityItem(id: "netease_word", source: .netease, isWordSync: true, isEnabled: true),
                LyricsSearchPriorityItem(id: "lrclib_word", source: .lrclib, isWordSync: true, isEnabled: true),
                LyricsSearchPriorityItem(id: "musixmatch_word", source: .musixmatch, isWordSync: true, isEnabled: true),
                LyricsSearchPriorityItem(id: "petitlyrics_line", source: .petitlyrics, isWordSync: false, isEnabled: true),
                LyricsSearchPriorityItem(id: "netease_line", source: .netease, isWordSync: false, isEnabled: true),
                LyricsSearchPriorityItem(id: "lrclib_line", source: .lrclib, isWordSync: false, isEnabled: true),
                LyricsSearchPriorityItem(id: "musixmatch_line", source: .musixmatch, isWordSync: false, isEnabled: true)
            ]
        case .asian:
            return [
                LyricsSearchPriorityItem(id: "netease_word", source: .netease, isWordSync: true, isEnabled: true),
                LyricsSearchPriorityItem(id: "petitlyrics_word", source: .petitlyrics, isWordSync: true, isEnabled: true),
                LyricsSearchPriorityItem(id: "lrclib_word", source: .lrclib, isWordSync: true, isEnabled: true),
                LyricsSearchPriorityItem(id: "musixmatch_word", source: .musixmatch, isWordSync: true, isEnabled: true),
                LyricsSearchPriorityItem(id: "netease_line", source: .netease, isWordSync: false, isEnabled: true),
                LyricsSearchPriorityItem(id: "petitlyrics_line", source: .petitlyrics, isWordSync: false, isEnabled: true),
                LyricsSearchPriorityItem(id: "lrclib_line", source: .lrclib, isWordSync: false, isEnabled: true),
                LyricsSearchPriorityItem(id: "musixmatch_line", source: .musixmatch, isWordSync: false, isEnabled: true)
            ]
        case .western:
            return [
                LyricsSearchPriorityItem(id: "netease_word", source: .netease, isWordSync: true, isEnabled: true),
                LyricsSearchPriorityItem(id: "petitlyrics_word", source: .petitlyrics, isWordSync: true, isEnabled: true),
                LyricsSearchPriorityItem(id: "lrclib_word", source: .lrclib, isWordSync: true, isEnabled: true),
                LyricsSearchPriorityItem(id: "musixmatch_word", source: .musixmatch, isWordSync: true, isEnabled: true),
                LyricsSearchPriorityItem(id: "netease_line", source: .netease, isWordSync: false, isEnabled: true),
                LyricsSearchPriorityItem(id: "petitlyrics_line", source: .petitlyrics, isWordSync: false, isEnabled: true),
                LyricsSearchPriorityItem(id: "lrclib_line", source: .lrclib, isWordSync: false, isEnabled: true),
                LyricsSearchPriorityItem(id: "musixmatch_line", source: .musixmatch, isWordSync: false, isEnabled: true)
            ]
        }
    }

    public static let defaultList: [LyricsSearchPriorityItem] = defaultList(for: .western)
}

/// Picture-in-Picture floating capsule visual theme.
public enum PiPVisualTheme: String, CaseIterable, Identifiable, Codable, Sendable {
    case dynamicIsland = "dynamicIsland"
    case standardCard = "standardCard"
    case minimalLine = "minimalLine"

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .dynamicIsland: return String(localized: "動態島膠囊風（深黑圓角 + 頂部吸附感）")
        case .standardCard: return String(localized: "標準雙行卡片（原文＋雙語翻譯）")
        case .minimalLine: return String(localized: "極簡單行（高對比精緻小窗）")
        }
    }
}
