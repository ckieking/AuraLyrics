import Foundation
import ActivityKit
import Combine
import UIKit

/// Native Live Activity and Dynamic Island lyrics engine using ActivityKit.
@MainActor
public final class LiveActivityLyricsEngine: ObservableObject {
    public static let shared = LiveActivityLyricsEngine()

    // MARK: - User Preferences
    @Published public var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "isLiveActivityEnabled")
            BackgroundKeepAliveManager.shared.refreshKeepAliveMode()
            if !isEnabled {
                endActivity()
            }
        }
    }

    @Published public var compactStyle: DynamicIslandCompactStyle {
        didSet {
            UserDefaults.standard.set(compactStyle.rawValue, forKey: "dynamicIslandCompactStyle")
            triggerStateRefresh()
        }
    }

    @Published public var pausePolicy: LiveActivityPausePolicy {
        didSet {
            UserDefaults.standard.set(pausePolicy.rawValue, forKey: "liveActivityPausePolicy")
        }
    }

    @Published public var resumePolicy: LiveActivityResumePolicy {
        didSet {
            UserDefaults.standard.set(resumePolicy.rawValue, forKey: "liveActivityResumePolicy")
        }
    }

    @Published public var secondaryMode: LiveActivitySecondaryMode {
        didSet {
            UserDefaults.standard.set(secondaryMode.rawValue, forKey: "liveActivitySecondaryMode")
            AppleMusicMonitor.shared.syncExternalEngines()
        }
    }

    // MARK: - Runtime State
    @Published public private(set) var isActivityActive: Bool = false
    @Published public private(set) var lastErrorMessage: String? = nil

    private struct ArtworkKey: Equatable {
        let title: String
        let artist: String
        let album: String
    }

    private static let playingRelevanceScore: Double = 100.0
    private static let pausedRelevanceScore: Double = 0.0

    private var currentActivity: Activity<LyricsActivityAttributes>?
    private var lastSentState: LyricsActivityAttributes.ContentState?
    private var updateTask: Task<Void, Never>?
    private var compactPagingTask: Task<Void, Never>?
    private var needsCompactRepaging: Bool = false
    private var pauseTimer: Timer?
    private var currentCachedArtworkPath: String?
    private var lastArtworkTrackKey: ArtworkKey?
    private var didAttemptArtworkWithData: Bool = false

    private nonisolated static func visualWidth(of character: Character) -> Double {
        let isWide = character.unicodeScalars.contains { scalar in
            let value = scalar.value
            if (0xFF61...0xFFDC).contains(value) || (0xFE00...0xFE0F).contains(value) || (0xE0100...0xE01EF).contains(value) {
                return false
            }
            return value >= 0x2E80
        }
        return isWide ? 2.0 : 1.0
    }

    private nonisolated static func visualWidth(of text: Substring) -> Double {
        text.reduce(0.0) { $0 + visualWidth(of: $1) }
    }

    private nonisolated static func isPreferredBreakAfter(_ ch: Character) -> Bool {
        "，。、！？,.;!?—/".contains(ch)
    }

    /// Splits a lyric line into balanced segments sized for Dynamic Island compact trailing display.
    public nonisolated static func paginateForCompactDynamicIsland(
        _ text: String,
        maxWeightedUnits: Double,
        maxSegments: Int = 3
    ) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxWeightedUnits > 0, maxWeightedUnits.isFinite, maxSegments > 1 else {
            return [trimmed]
        }

        let chars = Array(trimmed)
        let weights = chars.map { visualWidth(of: $0) }
        var prefixWeights = [Double](repeating: 0.0, count: chars.count + 1)
        for idx in 0..<chars.count {
            prefixWeights[idx + 1] = prefixWeights[idx] + weights[idx]
        }

        let totalWeight = prefixWeights[chars.count]
        guard totalWeight > maxWeightedUnits else {
            return [trimmed]
        }

        let segmentCount = min(maxSegments, max(2, Int(ceil(totalWeight / maxWeightedUnits))))
        var segments: [String] = []
        segments.reserveCapacity(segmentCount)

        var start = 0
        for segIndex in 0..<segmentCount {
            while start < chars.count && chars[start].isWhitespace {
                start += 1
            }
            guard start < chars.count else { break }

            let remainingSegments = segmentCount - segIndex
            let remainingWeight = totalWeight - prefixWeights[start]
            if remainingSegments == 1
                || chars.count - start < remainingSegments
                || remainingWeight <= maxWeightedUnits {
                let tail = String(chars[start..<chars.count]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty {
                    segments.append(tail)
                }
                break
            }

            let perSegmentTarget = remainingWeight / Double(remainingSegments)
            let targetEndWeight = prefixWeights[start] + perSegmentTarget

            let minCut = start + 1
            let maxCut = chars.count - (remainingSegments - 1)
            guard minCut <= maxCut else {
                let tail = String(chars[start..<chars.count]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty {
                    segments.append(tail)
                }
                break
            }

            var idealCut = minCut
            while idealCut < maxCut && prefixWeights[idealCut] < targetEndWeight {
                idealCut += 1
            }

            let windowLow = max(minCut, idealCut - 4)
            let windowHigh = min(maxCut, idealCut + 4)
            let minChunkWeight = min(4.0, perSegmentTarget * 0.45)

            var chosenCut = idealCut
            var bestScore = Double.greatestFiniteMagnitude
            for candidate in windowLow...windowHigh {
                let prevChar = chars[candidate - 1]
                let currentChar = chars[candidate]
                let isWhitespaceBoundary = prevChar.isWhitespace || currentChar.isWhitespace
                let isPunctuationBoundary = isPreferredBreakAfter(prevChar)
                let pieceWeight = prefixWeights[candidate] - prefixWeights[start]
                let tailWeight = totalWeight - prefixWeights[candidate]
                let dist = abs(prefixWeights[candidate] - targetEndWeight)

                var score: Double
                if isPunctuationBoundary {
                    score = dist * 0.55
                } else if isWhitespaceBoundary {
                    score = dist * 0.65
                } else {
                    score = dist + 2.5
                }
                if pieceWeight > maxWeightedUnits {
                    score += 50.0
                }
                if pieceWeight < minChunkWeight || tailWeight < minChunkWeight {
                    score += 25.0
                }
                if score < bestScore {
                    bestScore = score
                    chosenCut = candidate
                }
            }

            let piece = String(chars[start..<chosenCut]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty {
                segments.append(piece)
            }
            start = chosenCut
        }

        return segments.isEmpty ? [trimmed] : segments
    }

    private func artworkTrackKey(for track: TrackInfo) -> ArtworkKey {
        ArtworkKey(title: track.title, artist: track.artist, album: track.album)
    }

    /// Returns whether the system interface style is currently light mode.
    private var isSystemLightMode: Bool {
        if let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }) as? UIWindowScene,
           let window = scene.windows.first {
            return window.traitCollection.userInterfaceStyle == .light
        }
        return UITraitCollection.current.userInterfaceStyle == .light
    }

    private init() {
        self.isEnabled = UserDefaults.standard.bool(forKey: "isLiveActivityEnabled")

        let compactRaw = UserDefaults.standard.string(forKey: "dynamicIslandCompactStyle")
            ?? DynamicIslandCompactStyle.artworkAndText.rawValue
        self.compactStyle = DynamicIslandCompactStyle(rawValue: compactRaw) ?? .artworkAndText

        let pauseRaw = UserDefaults.standard.string(forKey: "liveActivityPausePolicy")
            ?? LiveActivityPausePolicy.keepActiveWithTimeout.rawValue
        self.pausePolicy = LiveActivityPausePolicy(rawValue: pauseRaw) ?? .keepActiveWithTimeout

        let resumeRaw = UserDefaults.standard.string(forKey: "liveActivityResumePolicy")
            ?? LiveActivityResumePolicy.autoResume.rawValue
        self.resumePolicy = LiveActivityResumePolicy(rawValue: resumeRaw) ?? .autoResume

        let secondaryRaw = UserDefaults.standard.string(forKey: "liveActivitySecondaryMode")
            ?? LiveActivitySecondaryMode.bilingualOrNext.rawValue
        self.secondaryMode = LiveActivitySecondaryMode(rawValue: secondaryRaw) ?? .bilingualOrNext
    }

    // MARK: - Start Live Activity
    public func startActivity(
        track: TrackInfo,
        initialLine: String? = nil,
        initialSecondary: String? = nil
    ) {
        guard #available(iOS 16.2, *) else {
            lastErrorMessage = String(localized: "此 iOS 版本不支援即時動態")
            if self.isEnabled { self.isEnabled = false }
            return
        }

        if RuntimeEnvironmentDetector.shared.isLiveContainer {
            lastErrorMessage = String(localized: "LiveContainer 虛擬環境無法載入 Widget Extension，請改用子母畫面 (PiP) 懸浮視窗")
            if self.isEnabled { self.isEnabled = false }
            return
        }

        guard RuntimeEnvironmentDetector.shared.hasWidgetExtension else {
            lastErrorMessage = String(localized: "未偵測到 Widget Extension，請確認側載安裝時有保留 App Extensions")
            if self.isEnabled { self.isEnabled = false }
            return
        }

        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            lastErrorMessage = String(localized: "系統「即時動態」權限未開啟，請至 iOS 設定中允許")
            if self.isEnabled { self.isEnabled = false }
            return
        }

        guard currentActivity != nil || UIApplication.shared.applicationState != .background else {
            return
        }

        let artworkPath = cacheArtwork(from: track.artworkData)
        self.currentCachedArtworkPath = artworkPath
        self.lastArtworkTrackKey = artworkTrackKey(for: track)
        self.didAttemptArtworkWithData = (track.artworkData != nil)

        let lineText: String
        if let initial = initialLine, !initial.isEmpty {
            lineText = initial
        } else {
            lineText = (track.title == TrackInfo.placeholder.title) ? String(localized: "AuraLyrics 即時歌詞") : track.title
        }

        let secondaryText: String?
        if let initialSec = initialSecondary {
            secondaryText = initialSec
        } else {
            secondaryText = track.artist.isEmpty ? nil : track.artist
        }

        let initialContentState = LyricsActivityAttributes.ContentState(
            currentLine: lineText,
            secondaryLine: secondaryText,
            trackTitle: track.title,
            artistName: track.artist,
            isPlaying: true,
            progress: 0.0,
            artworkPath: artworkPath,
            compactStyle: compactStyle.rawValue,
            isLightMode: isSystemLightMode
        )

        compactPagingTask?.cancel()
        compactPagingTask = nil
        needsCompactRepaging = false

        // Update existing activity in place to prevent animation flickering.
        if let activity = currentActivity {
            lastSentState = initialContentState
            updateTask?.cancel()
            updateTask = Task {
                guard !Task.isCancelled else { return }
                await activity.update(
                    ActivityContent(
                        state: initialContentState,
                        staleDate: Date().addingTimeInterval(8),
                        relevanceScore: Self.playingRelevanceScore
                    )
                )
            }
            self.isActivityActive = true
            self.lastErrorMessage = nil
            BackgroundKeepAliveManager.shared.refreshKeepAliveMode()
            return
        }

        let attributes = LyricsActivityAttributes(
            albumTitle: track.album.isEmpty ? "AuraLyrics" : track.album,
            totalDurationSec: track.duration
        )

        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: .init(
                    state: initialContentState,
                    staleDate: Date().addingTimeInterval(8),
                    relevanceScore: Self.playingRelevanceScore
                ),
                pushType: nil
            )
            self.currentActivity = activity
            self.lastSentState = initialContentState
            self.isActivityActive = true
            self.lastErrorMessage = nil
            BackgroundKeepAliveManager.shared.refreshKeepAliveMode()
        } catch {
            self.lastErrorMessage = String(format: String(localized: "啟動即時動態失敗: %@"), error.localizedDescription)
            self.isActivityActive = false
            if self.isEnabled && UIApplication.shared.applicationState != .background {
                self.isEnabled = false
            }
        }
    }

    // MARK: - Update Lyrics State
    public func updateLyrics(
        line: String,
        secondaryLine: String?,
        track: TrackInfo,
        isPlaying: Bool,
        progress: Double,
        nextLineIntervalSec: TimeInterval? = nil
    ) {
        guard isEnabled else { return }

        guard let activity = currentActivity else {
            if isPlaying {
                startActivity(track: track, initialLine: line, initialSecondary: secondaryLine)
            }
            return
        }

        let resolvedSecondary: String?
        switch secondaryMode {
        case .bilingualOrNext, .bilingualOnly, .nextOnly:
            resolvedSecondary = secondaryLine
        case .none:
            resolvedSecondary = nil
        }

        let trackKey = artworkTrackKey(for: track)
        var didRefreshArtwork = false
        if trackKey != lastArtworkTrackKey || (!didAttemptArtworkWithData && track.artworkData != nil) {
            currentCachedArtworkPath = cacheArtwork(from: track.artworkData)
            lastArtworkTrackKey = trackKey
            didAttemptArtworkWithData = (track.artworkData != nil)
            didRefreshArtwork = true
        }
        let artworkPath = currentCachedArtworkPath

        let currentLight = isSystemLightMode

        // Skip redundant IPC updates if base state payload is unchanged, preserving any active compact paging task.
        if !didRefreshArtwork,
           !needsCompactRepaging,
           let last = lastSentState,
           last.currentLine == line,
           last.secondaryLine == resolvedSecondary,
           last.trackTitle == track.title,
           last.artistName == track.artist,
           last.isPlaying == isPlaying,
           last.artworkPath == artworkPath,
           last.compactStyle == compactStyle.rawValue,
           last.isLightMode == currentLight {
            return
        }

        needsCompactRepaging = false
        compactPagingTask?.cancel()
        compactPagingTask = nil

        let compactBudget = (compactStyle == .textOnly) ? 18.0 : 16.0
        let segments: [String]
        if isPlaying, let interval = nextLineIntervalSec, interval.isFinite, interval >= 2.2, !line.isEmpty {
            let maxSegs = min(3, max(1, Int(min(interval, 60.0) / 1.1)))
            segments = Self.paginateForCompactDynamicIsland(
                line,
                maxWeightedUnits: compactBudget,
                maxSegments: maxSegs
            )
        } else {
            segments = [line]
        }
        let initialCompactLine: String? = segments.count > 1 ? segments[0] : nil

        let updatedState = LyricsActivityAttributes.ContentState(
            currentLine: line,
            compactLine: initialCompactLine,
            secondaryLine: resolvedSecondary,
            trackTitle: track.title,
            artistName: track.artist,
            isPlaying: isPlaying,
            progress: progress,
            artworkPath: artworkPath,
            compactStyle: compactStyle.rawValue,
            isLightMode: currentLight
        )
        lastSentState = updatedState

        // Calculate dynamic staleDate based on interval to next lyric line.
        let safeDelta = (nextLineIntervalSec?.isFinite == true) ? (nextLineIntervalSec ?? 8.0) : 8.0
        let staleTimeout = min(max(safeDelta + 2.5, 4.0), 12.0)
        let targetStaleDate = Date().addingTimeInterval(staleTimeout)
        let relevance = isPlaying ? Self.playingRelevanceScore : Self.pausedRelevanceScore

        updateTask?.cancel()
        updateTask = Task {
            guard !Task.isCancelled else { return }
            await activity.update(
                ActivityContent(
                    state: updatedState,
                    staleDate: targetStaleDate,
                    relevanceScore: relevance
                )
            )
        }

        if segments.count > 1, let interval = nextLineIntervalSec, interval.isFinite {
            let activityID = activity.id
            let remainingBudget = max(0.0, min(interval, 60.0) - 0.35)
            let segWeights = segments.map { max(1.0, Self.visualWidth(of: $0[...])) }
            let totalSegWeight = segWeights.reduce(0.0, +)

            compactPagingTask = Task { @MainActor [weak self] in
                var elapsed = 0.0
                for idx in 1..<segments.count {
                    let prevFraction = totalSegWeight > 0 ? (segWeights[idx - 1] / totalSegWeight) : (1.0 / Double(segments.count))
                    let rawDelay = max(0.9, remainingBudget * prevFraction)
                    let stepDelay = min(rawDelay, remainingBudget)
                    guard stepDelay.isFinite, elapsed + stepDelay <= remainingBudget else {
                        break
                    }
                    elapsed += stepDelay
                    try? await Task.sleep(nanoseconds: UInt64(stepDelay * 1_000_000_000))
                    guard !Task.isCancelled,
                          let self = self,
                          self.currentActivity?.id == activityID,
                          var state = self.lastSentState,
                          state.currentLine == line,
                          state.isPlaying else {
                        return
                    }
                    state.compactLine = segments[idx]
                    self.lastSentState = state
                    let refreshedStale = max(targetStaleDate, Date().addingTimeInterval(4.0))
                    self.updateTask?.cancel()
                    self.updateTask = Task {
                        guard !Task.isCancelled else { return }
                        await activity.update(
                            ActivityContent(
                                state: state,
                                staleDate: refreshedStale,
                                relevanceScore: Self.playingRelevanceScore
                            )
                        )
                    }
                }
            }
        }
    }

    // MARK: - Heartbeat for Long Instrumental Breaks
    public func sendHeartbeat(track: TrackInfo) {
        guard isActivityActive, let activity = currentActivity, let last = lastSentState else { return }
        let nextStale = Date().addingTimeInterval(8)
        let relevance = last.isPlaying ? Self.playingRelevanceScore : Self.pausedRelevanceScore
        updateTask?.cancel()
        updateTask = Task {
            guard !Task.isCancelled else { return }
            await activity.update(
                ActivityContent(
                    state: last,
                    staleDate: nextStale,
                    relevanceScore: relevance
                )
            )
        }
    }

    // MARK: - Playback State Changes
    public func handlePlaybackPaused() {
        compactPagingTask?.cancel()
        compactPagingTask = nil
        needsCompactRepaging = false
        guard isActivityActive else { return }

        switch pausePolicy {
        case .dismissImmediately:
            endActivity()
        case .keepActiveWithTimeout:
            if var state = lastSentState, let activity = currentActivity {
                state.isPlaying = false
                state.compactLine = nil
                lastSentState = state
                updateTask?.cancel()
                updateTask = Task {
                    guard !Task.isCancelled else { return }
                    await activity.update(
                        ActivityContent(
                            state: state,
                            staleDate: nil,
                            relevanceScore: Self.pausedRelevanceScore
                        )
                    )
                }
            }
            pauseTimer?.invalidate()
            pauseTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.endActivity()
                }
            }
        case .keepActiveAlways:
            if var state = lastSentState, let activity = currentActivity {
                state.isPlaying = false
                state.compactLine = nil
                lastSentState = state
                updateTask?.cancel()
                updateTask = Task {
                    guard !Task.isCancelled else { return }
                    await activity.update(
                        ActivityContent(
                            state: state,
                            staleDate: nil,
                            relevanceScore: Self.pausedRelevanceScore
                        )
                    )
                }
            }
        }
    }

    public func handlePlaybackResumed(track: TrackInfo) {
        pauseTimer?.invalidate()
        pauseTimer = nil

        guard isEnabled else { return }

        if currentActivity == nil {
            if resumePolicy == .autoResume {
                startActivity(track: track)
            }
        } else {
            if var state = lastSentState, let activity = currentActivity {
                state.isPlaying = true
                state.compactLine = nil
                needsCompactRepaging = true
                lastSentState = state
                updateTask?.cancel()
                updateTask = Task {
                    guard !Task.isCancelled else { return }
                    await activity.update(
                        ActivityContent(
                            state: state,
                            staleDate: Date().addingTimeInterval(8),
                            relevanceScore: Self.playingRelevanceScore
                        )
                    )
                }
            }
        }
    }

    // MARK: - Toggle State
    public func toggleLiveActivity(track: TrackInfo) {
        if isEnabled {
            isEnabled = false
        } else {
            isEnabled = true
            startActivity(track: track)
        }
    }

    // MARK: - End Live Activity
    public func endActivity() {
        pauseTimer?.invalidate()
        pauseTimer = nil
        compactPagingTask?.cancel()
        compactPagingTask = nil
        updateTask?.cancel()
        updateTask = nil
        lastSentState = nil
        currentCachedArtworkPath = nil
        lastArtworkTrackKey = nil
        didAttemptArtworkWithData = false

        guard let activity = currentActivity else {
            Task {
                for act in Activity<LyricsActivityAttributes>.activities {
                    await act.end(nil, dismissalPolicy: .immediate)
                }
            }
            BackgroundKeepAliveManager.shared.refreshKeepAliveMode()
            return
        }

        self.currentActivity = nil
        self.isActivityActive = false
        Task {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        BackgroundKeepAliveManager.shared.refreshKeepAliveMode()
    }

    // MARK: - Synchronous Termination Cleanup
    public nonisolated func cleanUpAllActivitiesSync() {
        final class TaskHolder: @unchecked Sendable {
            var id: UIBackgroundTaskIdentifier = .invalid
        }
        let holder = TaskHolder()
        holder.id = UIApplication.shared.beginBackgroundTask(withName: "com.auralyrics.cleanup.term") {
            let taskID = holder.id
            if taskID != .invalid {
                holder.id = .invalid
                UIApplication.shared.endBackgroundTask(taskID)
            }
        }

        Task.detached {
            for activity in Activity<LyricsActivityAttributes>.activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
            let taskID = holder.id
            if taskID != .invalid {
                holder.id = .invalid
                UIApplication.shared.endBackgroundTask(taskID)
            }
        }

        // Pump the main RunLoop briefly to flush pending Mach port messages.
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
    }

    // MARK: - Clean Up Orphaned Activities
    public func cleanUpOrphanedActivities() {
        Task {
            for activity in Activity<LyricsActivityAttributes>.activities {
                guard activity.id != self.currentActivity?.id else { continue }
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    // MARK: - Settings Refresh
    private func triggerStateRefresh() {
        compactPagingTask?.cancel()
        compactPagingTask = nil
        needsCompactRepaging = true
        guard var state = lastSentState, let activity = currentActivity else { return }
        state.compactStyle = compactStyle.rawValue
        state.compactLine = nil
        lastSentState = state
        let relevance = state.isPlaying ? Self.playingRelevanceScore : Self.pausedRelevanceScore
        updateTask?.cancel()
        updateTask = Task {
            guard !Task.isCancelled else { return }
            await activity.update(
                ActivityContent(
                    state: state,
                    staleDate: Date().addingTimeInterval(8),
                    relevanceScore: relevance
                )
            )
        }
    }

    // MARK: - Cache Artwork Thumbnail To Disk
    private func cacheArtwork(from data: Data?) -> String? {
        guard let data = data, let image = UIImage(data: data) else { return nil }
        let targetSize = CGSize(width: 80, height: 80)
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let scaledImage = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        guard let jpegData = scaledImage.jpegData(compressionQuality: 0.8) else { return nil }

        let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.auralyrics")
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        guard let container = container else { return nil }
        let fileURL = container.appendingPathComponent("current_artwork.jpg")
        do {
            try jpegData.write(to: fileURL, options: [.atomic])
            return fileURL.path
        } catch {
            return nil
        }
    }
}
