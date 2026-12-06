import Foundation

/// Display style for the Dynamic Island compact presentation.
public enum DynamicIslandCompactStyle: String, CaseIterable, Identifiable, Codable {
    case artworkAndText = "artworkAndText"
    case iconAndText = "iconAndText"
    case textOnly = "textOnly"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .artworkAndText:
            return String(localized: "封面與歌詞")
        case .iconAndText:
            return String(localized: "圖示與歌詞")
        case .textOnly:
            return String(localized: "僅歌詞")
        }
    }
}

/// Retention policy for Live Activity when playback is paused.
public enum LiveActivityPausePolicy: String, CaseIterable, Identifiable, Codable {
    case keepActiveWithTimeout = "keepActiveWithTimeout"
    case keepActiveAlways = "keepActiveAlways"
    case dismissImmediately = "dismissImmediately"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .keepActiveWithTimeout:
            return String(localized: "保留 5 分鐘")
        case .keepActiveAlways:
            return String(localized: "持續保留")
        case .dismissImmediately:
            return String(localized: "立即收起")
        }
    }
}

/// Resume behavior for Live Activity when playback continues.
public enum LiveActivityResumePolicy: String, CaseIterable, Identifiable, Codable {
    case autoResume = "autoResume"
    case manualOnly = "manualOnly"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .autoResume:
            return String(localized: "自動恢復")
        case .manualOnly:
            return String(localized: "手動開啟")
        }
    }
}

/// Secondary row display mode for Live Activity and Dynamic Island.
public enum LiveActivitySecondaryMode: String, CaseIterable, Identifiable, Codable {
    case bilingualOrNext = "bilingualOrNext"
    case bilingualOnly = "bilingualOnly"
    case nextOnly = "nextOnly"
    case none = "none"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .bilingualOrNext:
            return String(localized: "雙語優先")
        case .bilingualOnly:
            return String(localized: "僅雙語翻譯")
        case .nextOnly:
            return String(localized: "僅下一句")
        case .none:
            return String(localized: "不顯示")
        }
    }
}
