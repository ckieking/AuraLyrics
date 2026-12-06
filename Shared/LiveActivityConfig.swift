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
            return String(localized: "專輯封面 + 當前歌詞 (預設)")
        case .iconAndText:
            return String(localized: "音符圖示 + 當前歌詞")
        case .textOnly:
            return String(localized: "僅當前歌詞")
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
            return String(localized: "保留 5 分鐘後自動關閉 (預設)")
        case .keepActiveAlways:
            return String(localized: "持續保留直至手動關閉")
        case .dismissImmediately:
            return String(localized: "音樂暫停時立即收起")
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
            return String(localized: "繼續播放時自動重新啟動 (預設)")
        case .manualOnly:
            return String(localized: "僅由使用者手動開啟")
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
            return String(localized: "雙語翻譯優先，無翻譯則顯示下一句 (預設)")
        case .bilingualOnly:
            return String(localized: "僅顯示雙語翻譯")
        case .nextOnly:
            return String(localized: "僅顯示下一句歌詞預覽")
        case .none:
            return String(localized: "不顯示副行")
        }
    }
}
