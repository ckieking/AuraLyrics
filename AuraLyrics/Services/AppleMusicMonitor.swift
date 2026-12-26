import Foundation
import MediaPlayer
import Combine
import UIKit
import os

/// System music player monitor and timeline coordinator for Apple Music.
@MainActor
public final class AppleMusicMonitor: ObservableObject {
    public static let shared = AppleMusicMonitor()

    @Published public private(set) var currentTrack: TrackInfo = .placeholder
    @Published public private(set) var currentLyrics: SyncedLyrics = .empty
    @Published public var currentLineIndex: Int? = nil
    @Published public private(set) var activeInterlude: InterludeWindow? = nil
    @Published public private(set) var isInterludeRowVisible: Bool = false
    @Published public private(set) var isPlaying: Bool = false
    public private(set) var playbackProgress: Double = 0.0
    public private(set) var currentPlaybackTimeSec: TimeInterval = 0.0
    public private(set) var lastTickTimestamp: CFTimeInterval = CACurrentMediaTime()
    @Published public private(set) var isLoadingLyrics: Bool = false

    /// Global playback timing offset in milliseconds.
    @Published public var globalOffsetMs: Int {
        didSet {
            UserDefaults.standard.set(globalOffsetMs, forKey: "globalLyricsOffsetMs")
        }
    }

    /// Active music playback source (Apple Music / Spotify).
    @Published public var playbackSource: PlaybackSource {
        didSet {
            guard playbackSource != oldValue else { return }
            let isApple = (playbackSource == .appleMusic)
            sourceLock.withLock { $0 = isApple }
            UserDefaults.standard.set(playbackSource.rawValue, forKey: "playbackSource")
            handlePlaybackSourceChanged()
        }
    }

    private let musicPlayer = MPMusicPlayerController.systemMusicPlayer
    nonisolated private let sourceLock = OSAllocatedUnfairLock<Bool>(initialState: true)
    private let timerQueue = DispatchQueue(label: "com.auralyrics.monitor.timerQueue", qos: .userInitiated)
    private var timerSource: DispatchSourceTimer?
    private var boundaryTransitionTask: Task<Void, Never>?
    private var boundaryTransitionGeneration: UInt64 = 0
    private var scheduledBoundaryAdjustedMs: Int?
    private var isInBackground: Bool = false
    private var lastHeartbeatTimestamp: CFTimeInterval = 0.0
    private var lastStateMutationTime: CFTimeInterval = 0.0

    // MARK: - Playback Timeline Clock Anchors
    private var anchorPlaybackTimeSec: TimeInterval = 0.0
    private var anchorMediaTime: CFTimeInterval = 0.0

    // MARK: - Track Change and Async Task Management
    private var lastPersistentID: MPMediaEntityPersistentID = 0
    private var lastPlaybackStoreID: String = ""
    private var lastPlaybackTimeSec: TimeInterval = 0.0
    private var lyricsFetchTask: Task<Void, Never>? = nil

    private init() {
        self.globalOffsetMs = UserDefaults.standard.integer(forKey: "globalLyricsOffsetMs")
        let rawSaved = UserDefaults.standard.string(forKey: "playbackSource") ?? PlaybackSource.appleMusic.rawValue
        let initialSource: PlaybackSource
        if rawSaved == "spotifyWebAPI" || rawSaved == "spotifyAppRemote" {
            initialSource = .spotify
            UserDefaults.standard.set(PlaybackSource.spotify.rawValue, forKey: "playbackSource")
        } else {
            initialSource = PlaybackSource(rawValue: rawSaved) ?? .appleMusic
        }
        self.playbackSource = initialSource
        self.sourceLock.withLock { $0 = (initialSource == .appleMusic) }
        setupSpotifyCallbacks()
        setupNotifications()
    }

    private func setupSpotifyCallbacks() {
        SpotifyConnectService.shared.onSnapshotReceived = { [weak self] snapshot in
            self?.applySpotifySnapshot(snapshot, from: .spotify)
        }
        SpotifyConnectService.shared.onArtworkDownloaded = { [weak self] title, artist, data in
            self?.updateArtworkIfCurrent(trackTitle: title, artist: artist, artworkData: data)
        }
    }

    // MARK: - System Notifications and Lifecycle Setup
    private func setupNotifications() {
        if playbackSource == .appleMusic {
            musicPlayer.beginGeneratingPlaybackNotifications()
        }

        NotificationCenter.default.addObserver(
            forName: .MPMusicPlayerControllerNowPlayingItemDidChange,
            object: musicPlayer,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleTrackChanged()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .MPMusicPlayerControllerPlaybackStateDidChange,
            object: musicPlayer,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handlePlaybackStateChanged()
            }
        }

        // Background transition: record background flag, lock timeline anchor, and sync.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isInBackground = true
                let now = CACurrentMediaTime()
                if self.isPlaying {
                    let currentExact = self.anchorPlaybackTimeSec + max(0, now - self.anchorMediaTime)
                    self.anchorPlaybackTimeSec = currentExact
                    self.anchorMediaTime = now
                }
                self.syncExternalEngines()
            }
        }

        // Foreground transition: clear background flag and resynchronize player state.
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isInBackground = false
                if self.playbackSource == .appleMusic {
                    self.musicPlayer.beginGeneratingPlaybackNotifications()
                    self.handleTrackChanged(force: false)
                    self.handlePlaybackStateChanged()
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isInBackground = false
                if self.playbackSource == .appleMusic {
                    self.handleTrackChanged()
                    self.handlePlaybackStateChanged()
                }
            }
        }
    }

    // MARK: - Playback Source Management
    private func handlePlaybackSourceChanged() {
        switch playbackSource {
        case .appleMusic:
            SpotifyConnectService.shared.stop()
            resetTrackState()
            musicPlayer.beginGeneratingPlaybackNotifications()
            handleTrackChanged(force: true)
            handlePlaybackStateChanged()
        case .spotify:
            musicPlayer.endGeneratingPlaybackNotifications()
            resetTrackState()
            SpotifyConnectService.shared.start()
        }
    }

    private func resetTrackState() {
        lastStateMutationTime = CACurrentMediaTime()
        lyricsFetchTask?.cancel()
        lyricsFetchTask = nil
        cancelBoundaryTransition()
        isLoadingLyrics = false
        currentTrack = .placeholder
        currentLyrics = .empty
        currentLineIndex = nil
        activeInterlude = nil
        isInterludeRowVisible = false
        playbackProgress = 0.0
        currentPlaybackTimeSec = 0.0
        isPlaying = false
        anchorPlaybackTimeSec = 0
        anchorMediaTime = 0
        lastPersistentID = 0
        lastPlaybackStoreID = ""
        lastPlaybackTimeSec = 0
        syncExternalEngines()
    }

    // MARK: - Playback Monitoring and High-Precision DispatchSourceTimer
    public func startMonitoring() {
        handlePlaybackSourceChanged()

        stopTimer()
        lastStateMutationTime = CACurrentMediaTime()

        let counter = TimerTickCounter()
        let source = DispatchSource.makeTimerSource(flags: .strict, queue: timerQueue)
        source.schedule(deadline: .now(), repeating: .milliseconds(150), leeway: .milliseconds(20))
        source.setEventHandler { [weak self] in
            guard let self = self else { return }
            counter.value &+= 1
            let isAppleMusic = self.sourceLock.withLock { $0 }
            if isAppleMusic && counter.value % 3 == 0 {
                // Read synchronous MediaPlayer XPC properties on timerQueue every ~450ms to keep @MainActor unblocked.
                let snapshot = Self.readPlayerSnapshot()
                Task { @MainActor [weak self] in
                    self?.tickWithSnapshot(snapshot)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.tickLocalOnly()
                }
            }
        }
        source.resume()
        self.timerSource = source
    }

    private final class TimerTickCounter: @unchecked Sendable {
        var value: UInt64 = 0
    }

    private struct MusicPlayerSnapshot: Sendable {
        let capturedAt: CFTimeInterval
        let hasNowPlaying: Bool
        let persistentID: MPMediaEntityPersistentID
        let playbackStoreID: String
        let title: String
        let artist: String
        let playbackDuration: TimeInterval
        let genre: String
        let playbackTime: TimeInterval
        let isPlaying: Bool
    }

    nonisolated private static func readPlayerSnapshot() -> MusicPlayerSnapshot {
        let player = MPMusicPlayerController.systemMusicPlayer
        let beforeRead = CACurrentMediaTime()
        let playbackTime = player.currentPlaybackTime
        let afterRead = CACurrentMediaTime()
        let capturedAt = (beforeRead + afterRead) * 0.5
        let isPlaying = (player.playbackState == .playing)

        if let nowPlaying = player.nowPlayingItem {
            return MusicPlayerSnapshot(
                capturedAt: capturedAt,
                hasNowPlaying: true,
                persistentID: nowPlaying.persistentID,
                playbackStoreID: nowPlaying.playbackStoreID ?? "",
                title: nowPlaying.title ?? "",
                artist: nowPlaying.artist ?? "",
                playbackDuration: nowPlaying.playbackDuration,
                genre: nowPlaying.genre ?? "",
                playbackTime: playbackTime,
                isPlaying: isPlaying
            )
        }

        return MusicPlayerSnapshot(
            capturedAt: capturedAt,
            hasNowPlaying: false,
            persistentID: 0,
            playbackStoreID: "",
            title: "",
            artist: "",
            playbackDuration: 0,
            genre: "",
            playbackTime: playbackTime,
            isPlaying: isPlaying
        )
    }

    private func stopTimer() {
        lastStateMutationTime = CACurrentMediaTime()
        timerSource?.cancel()
        timerSource = nil
        cancelBoundaryTransition()
    }

    private func cancelBoundaryTransition() {
        boundaryTransitionGeneration &+= 1
        boundaryTransitionTask?.cancel()
        boundaryTransitionTask = nil
        scheduledBoundaryAdjustedMs = nil
    }

    public func stopMonitoring() {
        stopTimer()
        lyricsFetchTask?.cancel()
        lyricsFetchTask = nil
        musicPlayer.endGeneratingPlaybackNotifications()
        SpotifyConnectService.shared.stop()
    }

    // MARK: - Track Change Handling
    private func handleTrackChanged(force: Bool = false) {
        guard playbackSource == .appleMusic else { return }
        guard let nowPlaying = musicPlayer.nowPlayingItem else {
            // Preserve current track and lyrics in background when IPC returns nil.
            if isInBackground { return }

            lastStateMutationTime = CACurrentMediaTime()
            lyricsFetchTask?.cancel()
            lyricsFetchTask = nil
            isLoadingLyrics = false
            currentTrack = .placeholder
            currentLyrics = .empty
            currentLineIndex = nil
            activeInterlude = nil
            isInterludeRowVisible = false
            cancelBoundaryTransition()
            playbackProgress = 0.0
            anchorPlaybackTimeSec = 0
            anchorMediaTime = 0
            lastPersistentID = 0
            lastPlaybackStoreID = ""
            lastPlaybackTimeSec = 0
            syncExternalEngines()
            return
        }

        let persistentID = nowPlaying.persistentID
        let playbackStoreID = nowPlaying.playbackStoreID ?? ""
        let title = nowPlaying.title ?? String(localized: "未知曲目")
        let artist = nowPlaying.artist ?? String(localized: "未知歌手")
        let album = nowPlaying.albumTitle ?? ""
        let duration = nowPlaying.playbackDuration
        let genre = nowPlaying.genre ?? ""

        let isPidConsistent = (persistentID == 0 || persistentID == lastPersistentID)
        let isStoreIDConsistent = (playbackStoreID.isEmpty || playbackStoreID == lastPlaybackStoreID)
        let isInfoSame = (currentTrack.title == title && currentTrack.artist == artist && currentTrack.title != TrackInfo.placeholder.title)
        let isSameTrack = isPidConsistent && isStoreIDConsistent && isInfoSame

        if !force && isSameTrack && (!currentLyrics.lines.isEmpty || isLoadingLyrics) {
            return
        }

        lastPersistentID = persistentID
        lastPlaybackStoreID = playbackStoreID

        var artworkData: Data? = nil
        if let artwork = nowPlaying.artwork {
            if let image = artwork.image(at: CGSize(width: 120, height: 120)) {
                artworkData = image.pngData()
            }
        }

        let newTrack = TrackInfo(
            title: title,
            artist: artist,
            album: album,
            duration: duration,
            artworkData: artworkData,
            genre: genre
        )

        currentTrack = newTrack
        currentLyrics = .empty
        currentLineIndex = nil
        activeInterlude = nil
        isInterludeRowVisible = false
        cancelBoundaryTransition()
        playbackProgress = 0.0

        // Reset playback position if initial reading exceeds threshold on track change.
        let rawPlayTime = musicPlayer.currentPlaybackTime
        let validInitialPlayTime = (!rawPlayTime.isNaN && !rawPlayTime.isInfinite && rawPlayTime >= 0.0 && rawPlayTime < 3.0) ? rawPlayTime : 0.0

        lastStateMutationTime = CACurrentMediaTime()
        currentPlaybackTimeSec = validInitialPlayTime
        anchorPlaybackTimeSec = validInitialPlayTime
        anchorMediaTime = lastStateMutationTime
        lastPlaybackTimeSec = validInitialPlayTime
        syncExternalEngines()

        lyricsFetchTask?.cancel()
        isLoadingLyrics = true
        lyricsFetchTask = Task { [weak self] in
            guard let self = self else { return }
            let fetched = await LyricsProviderService.shared.fetchLyrics(track: newTrack)
            guard !Task.isCancelled else { return }
            if let fetched = fetched {
                self.currentLyrics = fetched

                // Resample actual playback position after async lyrics fetching completes to realign timeline anchor.
                let nowPlayTime = self.musicPlayer.currentPlaybackTime
                if !nowPlayTime.isNaN && !nowPlayTime.isInfinite && nowPlayTime >= 0.0 && (newTrack.duration <= 0 || nowPlayTime < newTrack.duration) {
                    self.anchorPlaybackTimeSec = nowPlayTime
                    self.anchorMediaTime = CACurrentMediaTime()
                    self.currentPlaybackTimeSec = nowPlayTime
                    self.lastPlaybackTimeSec = nowPlayTime
                }
            } else {
                self.currentLyrics = SyncedLyrics.empty
            }
            self.refreshCurrentLineIndex(forceSync: true)
            self.isLoadingLyrics = false
        }
    }

    private func handlePlaybackStateChanged() {
        guard playbackSource == .appleMusic else { return }
        let newIsPlaying = (musicPlayer.playbackState == .playing)
        if isPlaying != newIsPlaying {
            lastStateMutationTime = CACurrentMediaTime()
            isPlaying = newIsPlaying
            let playTime = musicPlayer.currentPlaybackTime
            if !playTime.isNaN && !playTime.isInfinite && playTime >= 0 {
                if !newIsPlaying && abs(playTime - currentPlaybackTimeSec) < 0.4 {
                    // Retain interpolated playback time on pause if IPC drift is below threshold (< 0.4s).
                    anchorPlaybackTimeSec = currentPlaybackTimeSec
                } else {
                    anchorPlaybackTimeSec = playTime
                    currentPlaybackTimeSec = playTime
                }
            }
            anchorMediaTime = lastStateMutationTime

            if newIsPlaying {
                LiveActivityLyricsEngine.shared.handlePlaybackResumed(track: currentTrack)
                refreshCurrentLineIndex(forceSync: true)
            } else {
                cancelBoundaryTransition()
                syncExternalEngines()
                LiveActivityLyricsEngine.shared.handlePlaybackPaused()
            }
        }
    }

    // MARK: - Timeline Timer Loop
    private func tickLocalOnly() {
        guard timerSource != nil, isPlaying, anchorMediaTime > 0 else { return }
        let now = CACurrentMediaTime()
        lastTickTimestamp = now
        currentPlaybackTimeSec = anchorPlaybackTimeSec + max(0, now - anchorMediaTime)
        updatePlaybackProgress()
        refreshCurrentLineIndex()
    }

    private func tickWithSnapshot(_ snapshot: MusicPlayerSnapshot) {
        // Discard snapshots when Spotify is active or captured before a newer MainActor state mutation.
        guard playbackSource == .appleMusic, timerSource != nil, snapshot.capturedAt >= lastStateMutationTime else { return }
        let now = CACurrentMediaTime()
        lastTickTimestamp = now

        // 1. Track change detection and metadata population.
        if snapshot.hasNowPlaying {
            let pid = snapshot.persistentID
            let storeID = snapshot.playbackStoreID
            let title = snapshot.title
            let artist = snapshot.artist

            let isPidChanged = (pid != 0 && pid != lastPersistentID)
            let isStoreIDChanged = (!storeID.isEmpty && storeID != lastPlaybackStoreID)
            let isInfoChanged = (!title.isEmpty && (title != currentTrack.title || (!artist.isEmpty && artist != currentTrack.artist)))

            if isPidChanged || isStoreIDChanged || isInfoChanged {
                handleTrackChanged()
                return
            }

            // Backfill duration if unavailable during initial stream buffering.
            if currentTrack.duration <= 0 && snapshot.playbackDuration > 0 {
                let updatedTrack = TrackInfo(
                    title: currentTrack.title,
                    artist: currentTrack.artist,
                    album: currentTrack.album,
                    duration: snapshot.playbackDuration,
                    artworkData: currentTrack.artworkData,
                    genre: currentTrack.genre.isEmpty ? snapshot.genre : currentTrack.genre
                )
                currentTrack = updatedTrack
            }
        } else if !isInBackground && currentTrack.title != TrackInfo.placeholder.title {
            // Only treat nowPlaying == nil as stopped when running in foreground.
            handleTrackChanged()
            return
        }

        let playTime = snapshot.playbackTime
        let isPlayTimeValid = !playTime.isNaN && !playTime.isInfinite && playTime >= 0
        let playTimeDelta = isPlayTimeValid ? (playTime - lastPlaybackTimeSec) : 0
        // Check whether system returned a fresh, monotonically advancing timestamp.
        let hasFreshAdvance = isPlayTimeValid && (playTimeDelta > 0.05 && playTimeDelta < 2.0)

        // 2. Playback state synchronization.
        if !isInBackground {
            if isPlaying != snapshot.isPlaying {
                handlePlaybackStateChanged()
                return
            }
        } else if hasFreshAdvance && !isPlaying {
            isPlaying = true
            anchorPlaybackTimeSec = playTime
            anchorMediaTime = snapshot.capturedAt
            LiveActivityLyricsEngine.shared.handlePlaybackResumed(track: currentTrack)
        }

        // 3. Playback clock advancement and drift calibration.
        if isPlaying {
            let predictedTime = anchorPlaybackTimeSec + max(0, snapshot.capturedAt - anchorMediaTime)

            // Align clock upon first non-zero timestamp after stream buffering.
            let isInitialStart = (anchorPlaybackTimeSec == 0 && playTime > 0.05 && playTime < 5.0 && hasFreshAdvance)

            // Seek detected: elapsed time drifted beyond tolerance (> 1.0s).
            let playTimeJump = abs(playTime - lastPlaybackTimeSec)
            let isUserSeek = isPlayTimeValid && (playTimeJump > 1.2 && abs(playTime - predictedTime) > 1.0)

            // Periodic drift calibration: resynchronize if deviation exceeds 1.5s.
            let hasSignificantDrift = isPlayTimeValid && playTime > 0.5 && (abs(playTime - predictedTime) > 1.5)

            if isUserSeek || isInitialStart || hasSignificantDrift || anchorMediaTime == 0 {
                cancelBoundaryTransition()
                anchorPlaybackTimeSec = playTime
                anchorMediaTime = snapshot.capturedAt
                currentPlaybackTimeSec = playTime + max(0, now - snapshot.capturedAt)
            } else {
                // Linearly advance playback time based on CACurrentMediaTime() anchor.
                currentPlaybackTimeSec = anchorPlaybackTimeSec + max(0, now - anchorMediaTime)
            }
        } else {
            // When paused, freeze playback position unless a seek is detected (> 0.5s deviation).
            let isUserSeek = isPlayTimeValid && abs(playTime - currentPlaybackTimeSec) > 0.5
            if isUserSeek {
                anchorPlaybackTimeSec = playTime
                currentPlaybackTimeSec = playTime
                anchorMediaTime = snapshot.capturedAt
                lastPlaybackTimeSec = playTime
                updatePlaybackProgress()
                refreshCurrentLineIndex(forceSync: true)
            }
            // Skip line refresh during pause without seek to avoid jitter.
            return
        }

        if isPlayTimeValid && playTime > 0 {
            lastPlaybackTimeSec = playTime
        }

        updatePlaybackProgress()
        refreshCurrentLineIndex()
    }

    private func updatePlaybackProgress() {
        if currentTrack.duration > 0 {
            playbackProgress = min(max(currentPlaybackTimeSec / currentTrack.duration, 0.0), 1.0)
            if abs(PiPLyricsViewModel.shared.progress - playbackProgress) > 0.002 {
                PiPLyricsViewModel.shared.progress = playbackProgress
            }
        }
    }

    private var isInterludeDotsEnabled: Bool {
        UserDefaults.standard.object(forKey: "enableInterludeDots") as? Bool ?? true
    }

    /// Computes active lyric line index and interlude window from interpolated clock and dispatches updates.
    private func refreshCurrentLineIndex(forceSync: Bool = false) {
        let accurateTimeMs = interpolatedPlaybackTimeMs()
        let adjustedTime = accurateTimeMs + currentLyrics.offsetMs
        let focusState = currentLyrics.playbackFocusState(
            at: accurateTimeMs,
            globalOffsetMs: 0,
            includeInterludes: isInterludeDotsEnabled
        )
        let newIndex = focusState.lineIndex
        let newInterlude = focusState.interlude
        let newRowVisible = focusState.isInterludeRowVisible

        // Calculate interval to next state transition for Live Activity staleDate determination.
        var nextLineIntervalSec: TimeInterval? = nil
        if let interlude = newInterlude {
            nextLineIntervalSec = max(0.5, Double(interlude.endMs - adjustedTime) / 1000.0)
        } else if let idx = newIndex, idx + 1 < currentLyrics.lines.count {
            let nextStartMs = currentLyrics.lines[idx + 1].timeMs
            nextLineIntervalSec = max(0.5, Double(nextStartMs - adjustedTime) / 1000.0)
        }

        // Lock lyric line index while paused unless forceSync is requested.
        if !isPlaying && !forceSync {
            return
        }

        if newIndex != currentLineIndex || newInterlude != activeInterlude || newRowVisible != isInterludeRowVisible {
            currentLineIndex = newIndex
            activeInterlude = newInterlude
            isInterludeRowVisible = newRowVisible
            lastHeartbeatTimestamp = CACurrentMediaTime()
            syncExternalEngines(nextLineIntervalSec: nextLineIntervalSec)
        } else if forceSync {
            lastHeartbeatTimestamp = CACurrentMediaTime()
            syncExternalEngines(nextLineIntervalSec: nextLineIntervalSec)
        } else {
            // Heartbeat check: extend Live Activity staleDate every 4 seconds during long intervals.
            let now = CACurrentMediaTime()
            if isPlaying && (now - lastHeartbeatTimestamp >= 4.0) {
                lastHeartbeatTimestamp = now
                LiveActivityLyricsEngine.shared.sendHeartbeat(track: currentTrack)
            }
        }

        scheduleBoundaryTransitionIfNeeded(accurateTimeMs: accurateTimeMs)
    }

    /// Schedules a high-precision one-shot transition task when an interlude or line boundary approaches within 260ms.
    private func scheduleBoundaryTransitionIfNeeded(accurateTimeMs: Int) {
        guard isPlaying, !currentLyrics.lines.isEmpty else {
            cancelBoundaryTransition()
            return
        }

        guard let targetMs = currentLyrics.nextTransitionTimestampMs(
            at: accurateTimeMs,
            globalOffsetMs: 0,
            includeInterludes: isInterludeDotsEnabled
        ) else {
            cancelBoundaryTransition()
            return
        }

        let adjustedTime = accurateTimeMs + currentLyrics.offsetMs
        let delayMs = targetMs - adjustedTime

        if delayMs <= 4 {
            if scheduledBoundaryAdjustedMs != targetMs {
                cancelBoundaryTransition()
            }
            return
        }

        guard delayMs <= 260 else {
            cancelBoundaryTransition()
            return
        }

        if scheduledBoundaryAdjustedMs == targetMs, boundaryTransitionTask != nil {
            return
        }

        cancelBoundaryTransition()
        scheduledBoundaryAdjustedMs = targetMs
        let generation = boundaryTransitionGeneration

        boundaryTransitionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delayMs + 2) * 1_000_000)
            guard let self = self,
                  !Task.isCancelled,
                  self.boundaryTransitionGeneration == generation,
                  self.isPlaying else {
                return
            }
            self.boundaryTransitionTask = nil
            self.scheduledBoundaryAdjustedMs = nil
            self.refreshCurrentLineIndex()
        }
    }

    /// Dispatches current playback and lyric state to display engines.
    public func syncExternalEngines(nextLineIntervalSec: TimeInterval? = nil) {
        let showTranslation = UserDefaults.standard.object(forKey: "showBilingualLyrics") as? Bool ?? true

        if isInterludeDotsEnabled,
           let interlude = activeInterlude,
           currentLyrics.lines.indices.contains(interlude.nextLineIndex) {
            let upcomingText = currentLyrics.lines[interlude.nextLineIndex].text
            PiPLyricsEngine.shared.updateLyrics(
                line: "• • •",
                secondaryLine: upcomingText,
                progress: playbackProgress
            )
            LiveActivityLyricsEngine.shared.updateLyrics(
                line: "• • •",
                secondaryLine: upcomingText,
                track: currentTrack,
                isPlaying: isPlaying,
                progress: playbackProgress,
                nextLineIntervalSec: nextLineIntervalSec
            )
            return
        }

        if let index = currentLineIndex, currentLyrics.lines.indices.contains(index) {
            let current = currentLyrics.lines[index]
            let nextLineText = (index + 1 < currentLyrics.lines.count) ? currentLyrics.lines[index + 1].text : nil
            let hasTranslation = showTranslation && (current.translation?.isEmpty == false)
            let secondaryText = hasTranslation ? current.translation : nextLineText

            let liveActivitySecondary: String?
            switch LiveActivityLyricsEngine.shared.secondaryMode {
            case .bilingualOrNext:
                liveActivitySecondary = secondaryText
            case .bilingualOnly:
                liveActivitySecondary = hasTranslation ? current.translation : nil
            case .nextOnly:
                liveActivitySecondary = nextLineText
            case .none:
                liveActivitySecondary = nil
            }

            PiPLyricsEngine.shared.updateLyrics(
                line: current.text,
                secondaryLine: secondaryText,
                progress: playbackProgress
            )
            LiveActivityLyricsEngine.shared.updateLyrics(
                line: current.text,
                secondaryLine: liveActivitySecondary,
                track: currentTrack,
                isPlaying: isPlaying,
                progress: playbackProgress,
                nextLineIntervalSec: nextLineIntervalSec,
                syllables: current.syllables,
                lineStartTimeMs: current.timeMs,
                currentPlaybackTimeSec: interpolatedPlaybackTimeSec()
            )
        } else {
            let isPlaceholder = (currentTrack.title == TrackInfo.placeholder.title)
            let introPrimary = isPlaceholder
                ? String(localized: "AuraLyrics 即時歌詞")
                : currentTrack.title
            let firstLineText = currentLyrics.lines.first?.text
            let introSecondary = isPlaceholder ? nil : (firstLineText ?? (currentTrack.artist.isEmpty ? nil : currentTrack.artist))

            PiPLyricsEngine.shared.updateLyrics(
                line: introPrimary,
                secondaryLine: introSecondary,
                progress: playbackProgress
            )
            LiveActivityLyricsEngine.shared.updateLyrics(
                line: introPrimary,
                secondaryLine: introSecondary,
                track: currentTrack,
                isPlaying: isPlaying,
                progress: playbackProgress,
                nextLineIntervalSec: nextLineIntervalSec
            )
        }
    }

    /// Returns current interpolated playback timestamp in continuous seconds.
    public func interpolatedPlaybackTimeSec() -> TimeInterval {
        let elapsed = isPlaying ? max(0, CACurrentMediaTime() - anchorMediaTime) : 0
        let timeSec = anchorPlaybackTimeSec + elapsed
        return timeSec + Double(globalOffsetMs) / 1000.0
    }

    /// Returns current interpolated playback timestamp in milliseconds.
    public func interpolatedPlaybackTimeMs() -> Int {
        return Int((interpolatedPlaybackTimeSec() * 1000.0).rounded())
    }

    // MARK: - Seek Playback To Lyric Line
    public func seek(toMs targetLineTimeMs: Int) {
        guard playbackSource == .appleMusic else { return }
        cancelBoundaryTransition()
        let rawMs = targetLineTimeMs - globalOffsetMs - currentLyrics.offsetMs
        let targetSec = max(0.0, Double(rawMs) / 1000.0)
        lastStateMutationTime = CACurrentMediaTime()
        musicPlayer.currentPlaybackTime = targetSec
        currentPlaybackTimeSec = targetSec
        anchorPlaybackTimeSec = targetSec
        anchorMediaTime = lastStateMutationTime
        lastPlaybackTimeSec = targetSec
        if currentTrack.duration > 0 {
            playbackProgress = min(max(targetSec / currentTrack.duration, 0.0), 1.0)
        }
        refreshCurrentLineIndex(forceSync: true)
    }

    // MARK: - Spotify Connect State Snapshot Handling
    public func applySpotifySnapshot(_ snapshot: SpotifyTrackSnapshot?, from source: PlaybackSource) {
        guard playbackSource == source else { return }

        guard let snapshot = snapshot else {
            if currentTrack.title != TrackInfo.placeholder.title {
                resetTrackState()
            }
            return
        }

        let newTrack = snapshot.track
        let isNewSong = (newTrack.title != currentTrack.title || newTrack.artist != currentTrack.artist)
        let reportedSec = max(0.0, Double(snapshot.progressMs) / 1000.0)
        let now = snapshot.capturedAt

        if isNewSong {
            lastStateMutationTime = CACurrentMediaTime()
            lyricsFetchTask?.cancel()
            cancelBoundaryTransition()
            currentTrack = newTrack
            currentLyrics = .empty
            currentLineIndex = nil
            activeInterlude = nil
            isInterludeRowVisible = false
            playbackProgress = 0.0
            let wasPlaying = isPlaying
            isPlaying = snapshot.isPlaying
            currentPlaybackTimeSec = reportedSec
            anchorPlaybackTimeSec = reportedSec
            anchorMediaTime = now
            lastPlaybackTimeSec = reportedSec
            updatePlaybackProgress()
            syncExternalEngines()
            if wasPlaying != snapshot.isPlaying {
                if snapshot.isPlaying {
                    LiveActivityLyricsEngine.shared.handlePlaybackResumed(track: currentTrack)
                } else {
                    LiveActivityLyricsEngine.shared.handlePlaybackPaused()
                }
            }

            isLoadingLyrics = true
            lyricsFetchTask = Task { [weak self] in
                guard let self = self else { return }
                let fetched = await LyricsProviderService.shared.fetchLyrics(track: newTrack)
                guard !Task.isCancelled, self.playbackSource == source else { return }
                if let fetched = fetched {
                    self.currentLyrics = fetched
                } else {
                    self.currentLyrics = .empty
                }
                self.isLoadingLyrics = false
                self.refreshCurrentLineIndex(forceSync: true)
            }
        } else {
            var didUpdateMetadata = false
            if (currentTrack.artworkData == nil && newTrack.artworkData != nil)
                || (currentTrack.duration <= 0 && newTrack.duration > 0) {
                currentTrack = TrackInfo(
                    title: currentTrack.title,
                    artist: currentTrack.artist,
                    album: currentTrack.album.isEmpty ? newTrack.album : currentTrack.album,
                    duration: currentTrack.duration > 0 ? currentTrack.duration : newTrack.duration,
                    artworkData: currentTrack.artworkData ?? newTrack.artworkData,
                    genre: currentTrack.genre
                )
                didUpdateMetadata = true
            }

            let wasPlaying = isPlaying
            isPlaying = snapshot.isPlaying

            let shouldResyncAnchor: Bool
            if snapshot.isPlaying {
                let predictedSec = anchorPlaybackTimeSec + max(0, now - anchorMediaTime)
                let drift = abs(reportedSec - predictedSec)
                shouldResyncAnchor = (drift > 0.8 || !wasPlaying || anchorMediaTime == 0)
            } else {
                let delta = abs(reportedSec - currentPlaybackTimeSec)
                shouldResyncAnchor = (delta > 0.5 || wasPlaying)
            }

            if shouldResyncAnchor {
                cancelBoundaryTransition()
                anchorPlaybackTimeSec = reportedSec
                anchorMediaTime = now
                currentPlaybackTimeSec = reportedSec
                lastPlaybackTimeSec = reportedSec
                updatePlaybackProgress()
                refreshCurrentLineIndex(forceSync: true)
            } else if didUpdateMetadata {
                updatePlaybackProgress()
                syncExternalEngines()
            }

            if wasPlaying != snapshot.isPlaying {
                if snapshot.isPlaying {
                    LiveActivityLyricsEngine.shared.handlePlaybackResumed(track: currentTrack)
                } else {
                    LiveActivityLyricsEngine.shared.handlePlaybackPaused()
                }
            }
        }
    }

    public func updateArtworkIfCurrent(trackTitle: String, artist: String, artworkData: Data) {
        guard playbackSource == .spotify else { return }
        if currentTrack.title == trackTitle && currentTrack.artist == artist {
            currentTrack = TrackInfo(
                title: currentTrack.title,
                artist: currentTrack.artist,
                album: currentTrack.album,
                duration: currentTrack.duration,
                artworkData: artworkData,
                genre: currentTrack.genre
            )
            syncExternalEngines()
        }
    }

    // MARK: - Adjust Global Timing Offset
    public func adjustGlobalOffset(byMs: Int) {
        cancelBoundaryTransition()
        globalOffsetMs += byMs
        refreshCurrentLineIndex(forceSync: true)
    }

    public func resetGlobalOffset() {
        cancelBoundaryTransition()
        globalOffsetMs = 0
        refreshCurrentLineIndex(forceSync: true)
    }

    // MARK: - Refresh Interlude State
    public func refreshInterludeState() {
        cancelBoundaryTransition()
        refreshCurrentLineIndex(forceSync: true)
    }

    // MARK: - Apply Custom Lyrics
    public func applyCustomLyrics(_ lyrics: SyncedLyrics) {
        cancelBoundaryTransition()
        currentLyrics = lyrics
        refreshCurrentLineIndex(forceSync: true)
    }

    // MARK: - Apply Translated Lyrics
    public func applyTranslatedLyrics(_ lyrics: SyncedLyrics) {
        guard lyrics.id == currentLyrics.id else { return }
        currentLyrics = lyrics
        syncExternalEngines()
    }
}
