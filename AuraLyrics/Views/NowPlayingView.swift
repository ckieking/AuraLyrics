import SwiftUI
import MediaPlayer
import UIKit
import Translation

/// Now playing view displaying real-time synced lyrics with ambient gradient background and action buttons.
struct NowPlayingView: View {
    @ObservedObject var monitor = AppleMusicMonitor.shared

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    @State private var showSearchSheet = false
    @State private var showFileImporter = false
    @State private var isUserScrolling = false
    @AppStorage("showBilingualLyrics") private var showTranslation = true
    @AppStorage("enableLyricDefocusBlur") private var enableLyricDefocusBlur = true
    @AppStorage("inactiveLyricOpacity") private var inactiveLyricOpacity = 0.10
    @AppStorage("enableInterludeDots") private var enableInterludeDots = true

    /// Tracks visible line indices and scroll state without triggering view body redraws.
    @State private var tracker = ViewportTracker()

    /// Tracks whether current focused line is inside viewport.
    @State private var isCurrentLineInViewport: Bool = true

    /// Cached decoded artwork image to prevent repetitive decoding.
    @State private var cachedArtworkImage: UIImage? = nil

    /// Extracted artwork color palette for ambient gradient backdrop.
    @State private var currentPalette: ArtworkPalette = .fallback

    /// Triggers staggered cascading wave offsets on upcoming lyric rows during auto-scroll.
    @State private var cascadeTrigger: UInt64 = 0
    @State private var cascadeTargetIndex: Int? = nil

    private static let lyricSpring = Animation.spring(response: 0.45, dampingFraction: 0.88)
    // Cubic Bezier curve with smooth ease-in startup and fluid deceleration tail.
    private static let scrollSpring = Animation.timingCurve(0.24, 0.0, 0.14, 1.0, duration: 0.62)
    private static let focalAnchor = UnitPoint(x: 0.5, y: 0.22)

    var body: some View {
        NavigationStack {
            ZStack(alignment: .topTrailing) {
                // MARK: - Lyrics Scroll View
                lyricsScrollView

                // MARK: - Top-Trailing Controls
                HStack(spacing: 12) {
                    PiPControlButton()
                    NowPlayingMoreMenuButton(
                        showTranslation: $showTranslation,
                        showSearchSheet: $showSearchSheet,
                        showFileImporter: $showFileImporter
                    )
                }
                .padding(.trailing, 20)
                .padding(.top, 8)
            }
            .background {
                // MARK: - Ambient Backdrop
                ambientBackdrop
            }
            .background {
                TranslationSyncView(showTranslation: showTranslation)
            }
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showSearchSheet) {
                LyricsSearchSheet(currentTrack: monitor.currentTrack) { selectedLyrics in
                    monitor.applyCustomLyrics(selectedLyrics)
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.text, .data],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    if url.startAccessingSecurityScopedResource() {
                        defer { url.stopAccessingSecurityScopedResource() }
                        if let imported = LyricsProviderService.shared.importLocalLRCFile(
                            url: url,
                            title: monitor.currentTrack.title,
                            artist: monitor.currentTrack.artist
                        ) {
                            monitor.applyCustomLyrics(imported)
                        }
                    }
                }
            }
            .onChange(of: showTranslation) { _, _ in
                monitor.syncExternalEngines()
            }
        }
    }

    // MARK: - Ambient Backdrop
    @ViewBuilder
    private var ambientBackdrop: some View {
        AmbientGradientBackground(
            palette: currentPalette,
            artworkImage: cachedArtworkImage
        )
        .accessibilityHidden(true)
    }

    // MARK: - Lyrics Scroll View
    private var lyricsScrollView: some View {
        GeometryReader { geo in
            let topFocalPadding = max(140, geo.size.height * 0.22)

            ScrollViewReader { proxy in
                ScrollView {
                // Top scroll anchor
                Color.clear
                    .frame(height: 1)
                    .id("LyricsTopAnchor")

                if monitor.currentLyrics.lines.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "music.quarternote.3")
                            .font(.system(size: 42))
                            .foregroundColor(Color.white.opacity(0.45))
                            .accessibilityHidden(true)

                        Text(monitor.isLoadingLyrics ? "正在檢索歌詞..." : "目前曲目無對應歌詞")
                            .font(.system(.headline, design: .rounded))
                            .foregroundColor(.white)

                        Text("可嘗試線上搜尋其他版本，或手動匯入本地 .lrc 檔案")
                            .font(.system(.subheadline, design: .rounded))
                            .foregroundColor(Color.white.opacity(0.68))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)

                        HStack(spacing: 12) {
                            Button {
                                showSearchSheet = true
                            } label: {
                                Label("搜尋歌詞", systemImage: "magnifyingglass")
                                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                                    .frame(minHeight: 44)
                                    .padding(.horizontal, 16)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.pink)

                            Button {
                                showFileImporter = true
                            } label: {
                                Label("匯入 .lrc", systemImage: "square.and.arrow.down")
                                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                                    .frame(minHeight: 44)
                                    .padding(.horizontal, 16)
                            }
                            .buttonStyle(.bordered)
                            .tint(.white)
                        }
                        .padding(.top, 8)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 100)
                } else {
                    LazyVStack(spacing: 26) {
                        if enableInterludeDots, monitor.isInterludeRowVisible, let interlude = monitor.activeInterlude, interlude.afterLineIndex == nil {
                            interludeRowView(for: interlude)
                        }

                        ForEach(Array(monitor.currentLyrics.lines.enumerated()), id: \.element.id) { index, line in
                            let isInterludeActive = enableInterludeDots && (monitor.activeInterlude != nil)
                            let isCurrent = !isInterludeActive && (index == monitor.currentLineIndex)
                            let rowOpacity = lyricOpacity(for: index)
                            let rowTransOpacity = translationOpacity(for: index)
                            let rowBlur = defocusBlurRadius(for: index)

                            LyricRowView(
                                line: line,
                                isCurrent: isCurrent,
                                rowOpacity: rowOpacity,
                                translationOpacity: rowTransOpacity,
                                showTranslation: showTranslation,
                                isPlaying: monitor.isPlaying,
                                isSceneActive: scenePhase == .active,
                                pausedOffsetMs: (isCurrent && !monitor.isPlaying) ? monitor.globalOffsetMs : 0
                            )
                            .equatable()
                            .id(index)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                tracker.scrollIdleTask?.cancel()
                                tracker.scrollIdleTask = nil
                                tracker.isUserScrolling = false
                                isCurrentLineInViewport = true
                                if isUserScrolling {
                                    withAnimation(.easeInOut(duration: 0.35)) {
                                        isUserScrolling = false
                                    }
                                }
                                monitor.seek(toMs: line.timeMs)
                                scrollToItem(index, proxy: proxy)
                            }
                            .onAppear {
                                tracker.visibleIndices.insert(index)
                                if !tracker.isUserScrolling && !isCurrentLineInViewport && isFocalRowInViewport {
                                    isCurrentLineInViewport = true
                                }
                            }
                            .onDisappear {
                                tracker.visibleIndices.remove(index)
                            }
                            .animation(reduceMotion || isUserScrolling ? nil : Self.lyricSpring, value: rowOpacity)
                            .animation(reduceMotion || isUserScrolling ? nil : Self.lyricSpring, value: isCurrent)
                            // Apply blur outside the spring animation block to avoid animating offscreen blur radii on every frame.
                            .blur(radius: isCurrent ? 0 : rowBlur)
                            .animation(nil, value: rowBlur)
                            .keyframeAnimator(initialValue: CGFloat(0), trigger: cascadeTrigger) { content, yOffset in
                                content.offset(y: yOffset)
                            } keyframes: { _ in
                                if let target = cascadeTargetIndex,
                                   !reduceMotion,
                                   !isUserScrolling,
                                   scenePhase == .active {
                                    let distance = index - target
                                    if distance > 0 && distance <= 8 {
                                        // Keep peak lag below scroll travel at peak time so rows never dip downward before rising.
                                        let lag: CGFloat = {
                                            switch distance {
                                            case 1: return 8
                                            case 2: return 15
                                            case 3: return 20
                                            case 4: return 24
                                            case 5: return 26
                                            case 6: return 22
                                            case 7: return 16
                                            default: return 10
                                            }
                                        }()
                                        let peakDuration = 0.21 + Double(distance) * 0.030
                                        CubicKeyframe(lag, duration: peakDuration)
                                        CubicKeyframe(0, duration: 0.45)
                                    } else if distance == 0 {
                                        CubicKeyframe(0, duration: 0.24)
                                    } else {
                                        SpringKeyframe(0, duration: 0.01)
                                    }
                                } else {
                                    SpringKeyframe(0, duration: 0.01)
                                }
                            }

                            if enableInterludeDots, monitor.isInterludeRowVisible, let interlude = monitor.activeInterlude, interlude.afterLineIndex == index {
                                interludeRowView(for: interlude)
                            }
                        }

                        // MARK: - Song Credits
                        if !monitor.currentLyrics.credits.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("製作團隊")
                                    .font(.system(size: 15, weight: .semibold, design: .default))
                                    .foregroundColor(Color.white.opacity(0.65))
                                    .padding(.bottom, 2)

                                ForEach(Array(monitor.currentLyrics.credits.enumerated()), id: \.offset) { _, credit in
                                    Text(credit)
                                        .font(.system(size: 13, weight: .regular, design: .default))
                                        .foregroundColor(Color.white.opacity(0.42))
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 20)
                            .padding(.top, 36)
                            .padding(.bottom, 48)
                        }
                    }
                    .padding(.top, topFocalPadding)
                    .padding(.bottom, max(160, geo.size.height * (monitor.currentLyrics.credits.isEmpty ? 0.72 : 0.56)))
                    .animation(reduceMotion ? nil : Self.lyricSpring, value: monitor.isInterludeRowVisible)
                }
            }
            .onScrollPhaseChange { oldPhase, newPhase in
                if newPhase == .interacting || newPhase == .decelerating {
                    tracker.scrollIdleTask?.cancel()
                    tracker.scrollIdleTask = nil
                    tracker.isUserScrolling = true
                    if !isUserScrolling {
                        isUserScrolling = true
                    }
                } else if newPhase == .idle {
                    tracker.scrollIdleTask?.cancel()
                    tracker.scrollIdleTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        guard !Task.isCancelled else { return }
                        tracker.isUserScrolling = false
                        let isVisible = isFocalRowInViewport
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.35)) {
                            isCurrentLineInViewport = isVisible
                            isUserScrolling = false
                        }
                    }
                }
            }
            // Auto-scrolls to current playing line when visible in viewport
            .onChange(of: monitor.currentLineIndex) { oldIndex, newIndex in
                checkCurrentLineVisibility()
                let wasIntroDotsActive = tracker.wasIntroInterludeActive
                if newIndex != nil {
                    tracker.wasIntroInterludeActive = false
                }
                guard monitor.activeInterlude == nil || !enableInterludeDots else { return }
                guard let index = newIndex else { return }
                // Let line 0 glide up naturally when collapsing directly from active intro dots.
                if oldIndex == nil && index == 0 && wasIntroDotsActive && tracker.visibleIndices.contains(0) {
                    triggerCascadeIfEligible(for: 0)
                    return
                }
                let isVisible = tracker.visibleIndices.contains(index) || index <= 1
                if isVisible && !tracker.isUserScrolling {
                    if let prev = oldIndex, index > prev, (index - prev) <= 2 {
                        triggerCascadeIfEligible(for: index)
                    }
                    scrollToItem(index, proxy: proxy)
                }
            }
            .onChange(of: monitor.activeInterlude) { _, newInterlude in
                if let interlude = newInterlude, interlude.afterLineIndex == nil, enableInterludeDots {
                    tracker.wasIntroInterludeActive = true
                }
                checkCurrentLineVisibility()
                guard enableInterludeDots, let interlude = newInterlude, !tracker.isUserScrolling else { return }
                let isVisible: Bool = {
                    if let after = interlude.afterLineIndex {
                        return tracker.visibleIndices.contains(after) || isCurrentLineInViewport
                    }
                    return tracker.visibleIndices.contains(0) || isCurrentLineInViewport
                }()
                guard isVisible else { return }
                scrollToItem(interludeScrollID(for: interlude), proxy: proxy)
            }
            // Reset scroll offset on track change
            .onChange(of: monitor.currentTrack) { _, _ in
                scrollToTop(proxy: proxy)
            }
            .onChange(of: monitor.currentLyrics.id) { _, _ in
                scrollToTop(proxy: proxy)
            }
            // Force scroll to current line on appear
            .onAppear {
                resetUserScrollingState()
                updateCachedArtwork()
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    guard !Task.isCancelled else { return }
                    forceScrollToCurrentLine(proxy: proxy, animated: false)
                }
            }
            .onDisappear {
                resetUserScrollingState()
            }
            .onChange(of: monitor.currentTrack.artworkData) { _, _ in
                updateCachedArtwork()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 120_000_000)
                        guard !Task.isCancelled else { return }
                        forceScrollToCurrentLine(proxy: proxy, animated: true)
                    }
                }
            }
            }
        }
    }

    private func interludeScrollID(for interlude: InterludeWindow) -> String {
        if let after = interlude.afterLineIndex {
            return "Interlude_\(after)"
        }
        return "Interlude_Intro"
    }

    private func interludeRowView(for interlude: InterludeWindow) -> some View {
        HStack(alignment: .center, spacing: 0) {
            TimelineView(.animation(minimumInterval: nil, paused: !monitor.isPlaying || scenePhase != .active)) { _ in
                AppleMusicInterludeDotsView(
                    startMs: interlude.startMs,
                    endMs: interlude.visualCollapseStartMs,
                    currentPlaybackTimeSec: monitor.interpolatedPlaybackTimeSec() + Double(monitor.currentLyrics.offsetMs) / 1000.0,
                    isIntro: interlude.afterLineIndex == nil
                )
            }
            Spacer()
        }
        .transition(.opacity.combined(with: .scale(scale: 0.55, anchor: .leading)))
        .padding(.horizontal, 20)
        .id(interludeScrollID(for: interlude))
        .contentShape(Rectangle())
        .onTapGesture {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            tracker.scrollIdleTask?.cancel()
            tracker.scrollIdleTask = nil
            tracker.isUserScrolling = false
            isCurrentLineInViewport = true
            if isUserScrolling {
                withAnimation(.easeInOut(duration: 0.35)) {
                    isUserScrolling = false
                }
            }
            monitor.seek(toMs: interlude.startMs)
        }
    }

    /// Computes focal distance for a lyric row, accounting for active intro and interlude indicators.
    private func focusDistance(for index: Int) -> Int? {
        if enableInterludeDots, let interlude = monitor.activeInterlude {
            if let after = interlude.afterLineIndex {
                return (index <= after) ? (after - index + 1) : (index - after)
            }
            return index + 1
        }
        guard let current = monitor.currentLineIndex else {
            return nil
        }
        return abs(index - current)
    }

    /// Calculates defocus blur radius based on distance from current focused line.
    private func defocusBlurRadius(for index: Int) -> CGFloat {
        guard enableLyricDefocusBlur, !reduceTransparency, !isUserScrolling, isCurrentLineInViewport, scenePhase == .active else {
            return 0.0
        }
        guard let distance = focusDistance(for: index) else {
            return 0.0
        }
        switch distance {
        case 0:
            return 0.0  // Current active line remains sharp
        case 1:
            return 0.6  // Immediate adjacent lines
        case 2:
            return 1.8  // Secondary adjacent lines
        default:
            return 3.0  // Distant lines
        }
    }

    /// Calculates opacity based on distance from current focused line.
    private func lyricOpacity(for index: Int) -> Double {
        guard let distance = focusDistance(for: index) else {
            return reduceTransparency ? 0.70 : 0.40
        }
        if distance == 0 {
            return 1.0
        }
        if reduceTransparency {
            return 0.70
        }
        guard enableLyricDefocusBlur else {
            return 0.50
        }
        if !isCurrentLineInViewport || isUserScrolling {
            return max(inactiveLyricOpacity, 0.32) <= 0.35 ? 0.32 : inactiveLyricOpacity
        }
        let base = min(max(inactiveLyricOpacity, 0.05), 0.60)
        switch distance {
        case 1:
            return min(0.40, max(0.30, base * 2.8)) // Distance 1
        case 2:
            return min(0.24, max(0.16, base * 1.8)) // Distance 2
        default:
            return base                             // Distance >= 3
        }
    }

    /// Calculates translation text opacity based on distance from current line.
    private func translationOpacity(for index: Int) -> Double {
        guard let distance = focusDistance(for: index) else {
            return reduceTransparency ? 0.75 : 0.45
        }
        if distance == 0 {
            return 1.0
        }
        if reduceTransparency {
            return 0.75
        }
        guard enableLyricDefocusBlur else {
            return 0.55
        }
        if !isCurrentLineInViewport || isUserScrolling {
            return max(inactiveLyricOpacity, 0.28) <= 0.35 ? 0.28 : inactiveLyricOpacity
        }
        let base = min(max(inactiveLyricOpacity * 1.15, 0.06), 0.65)
        switch distance {
        case 1:
            return min(0.36, max(0.26, base * 2.5))
        case 2:
            return min(0.22, max(0.14, base * 1.5))
        default:
            return base
        }
    }

    /// Evaluates whether the active focal row (lyric line or interlude indicator) is within the visible viewport.
    private var isFocalRowInViewport: Bool {
        if enableInterludeDots, let interlude = monitor.activeInterlude {
            if let after = interlude.afterLineIndex {
                return tracker.visibleIndices.contains(after) || tracker.visibleIndices.contains(interlude.nextLineIndex)
            }
            return tracker.visibleIndices.contains(0)
        }
        guard let current = monitor.currentLineIndex else {
            return true
        }
        return tracker.visibleIndices.contains(current) || current <= 1
    }

    /// Checks whether current focused line is inside the visible viewport.
    private func checkCurrentLineVisibility(animated: Bool = true) {
        let isVisible = isFocalRowInViewport
        if isCurrentLineInViewport != isVisible {
            if animated && !reduceMotion {
                withAnimation(.easeInOut(duration: 0.25)) {
                    isCurrentLineInViewport = isVisible
                }
            } else {
                isCurrentLineInViewport = isVisible
            }
        }
    }

    private func updateCachedArtwork() {
        if let data = monitor.currentTrack.artworkData {
            let image = UIImage(data: data)
            cachedArtworkImage = image
            let key = "\(monitor.currentTrack.title)-\(monitor.currentTrack.artist)"
            Task { @MainActor in
                let palette = await ArtworkColorExtractor.shared.extractPalette(from: image, cacheKey: key)
                withAnimation(.easeInOut(duration: 0.8)) {
                    currentPalette = palette
                }
            }
        } else {
            cachedArtworkImage = nil
            withAnimation(.easeInOut(duration: 0.8)) {
                currentPalette = .fallback
            }
        }
    }

    /// Triggers a staggered cascade wave on upcoming rows, throttled to prevent rapid-line jitter.
    private func triggerCascadeIfEligible(for targetIndex: Int) {
        guard !reduceMotion, !tracker.isUserScrolling, scenePhase == .active else { return }
        let now = CACurrentMediaTime()
        guard now - tracker.lastCascadeTimestamp >= 0.35 else { return }
        tracker.lastCascadeTimestamp = now
        cascadeTargetIndex = targetIndex
        cascadeTrigger &+= 1
    }

    /// Scrolls a lyric or interlude row to the upper focal anchor, respecting Reduce Motion.
    private func scrollToItem<ID: Hashable>(_ id: ID, proxy: ScrollViewProxy, animation: Animation = NowPlayingView.scrollSpring) {
        if reduceMotion {
            proxy.scrollTo(id, anchor: Self.focalAnchor)
        } else {
            withAnimation(animation) {
                proxy.scrollTo(id, anchor: Self.focalAnchor)
            }
        }
    }

    /// Scrolls to current playing lyric line and aligns it to the upper focal anchor.
    private func forceScrollToCurrentLine(proxy: ScrollViewProxy, animated: Bool = true) {
        guard let currentIndex = monitor.currentLineIndex,
              monitor.currentLyrics.lines.indices.contains(currentIndex) else { return }

        isCurrentLineInViewport = true
        if reduceMotion || !animated {
            proxy.scrollTo(currentIndex, anchor: Self.focalAnchor)
        } else {
            withAnimation(Self.scrollSpring) {
                proxy.scrollTo(currentIndex, anchor: Self.focalAnchor)
            }
        }
    }

    private func resetUserScrollingState() {
        tracker.scrollIdleTask?.cancel()
        tracker.scrollIdleTask = nil
        tracker.isUserScrolling = false
        if isUserScrolling {
            isUserScrolling = false
        }
    }

    private func scrollToTop(proxy: ScrollViewProxy) {
        resetUserScrollingState()
        tracker.visibleIndices.removeAll()
        tracker.wasIntroInterludeActive = false
        isCurrentLineInViewport = true
        if reduceMotion {
            proxy.scrollTo("LyricsTopAnchor", anchor: .top)
        } else {
            withAnimation(.easeInOut(duration: 0.35)) {
                proxy.scrollTo("LyricsTopAnchor", anchor: .top)
            }
        }
    }
}

/// Stores visible line indices and scroll state without triggering view body updates.
private final class ViewportTracker {
    var visibleIndices: Set<Int> = []
    var isUserScrolling: Bool = false
    var scrollIdleTask: Task<Void, Never>? = nil
    var wasIntroInterludeActive: Bool = false
    var lastCascadeTimestamp: CFTimeInterval = 0
}

/// Equatable lyric row isolating TimelineView and text layout diffing per line.
private struct LyricRowView: View, Equatable {
    let line: LyricLine
    let isCurrent: Bool
    let rowOpacity: Double
    let translationOpacity: Double
    let showTranslation: Bool
    let isPlaying: Bool
    let isSceneActive: Bool
    let pausedOffsetMs: Int

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if isCurrent {
                    TimelineView(.animation(minimumInterval: nil, paused: !isPlaying || !isSceneActive)) { _ in
                        let _ = pausedOffsetMs
                        let currentPlayMs = AppleMusicMonitor.shared.interpolatedPlaybackTimeMs()
                        AppleMusicKaraokeText(
                            text: line.text,
                            syllables: line.syllables,
                            isCurrent: true,
                            currentPlaybackTimeMs: currentPlayMs
                        )
                    }
                    .transition(.identity)
                } else {
                    AppleMusicKaraokeText(
                        text: line.text,
                        syllables: line.syllables,
                        isCurrent: false,
                        currentPlaybackTimeMs: 0,
                        opacity: rowOpacity
                    )
                    .transition(.identity)
                }

                if showTranslation, let trans = line.translation, !trans.isEmpty {
                    Text(trans)
                        .font(.system(size: 16, weight: .medium, design: .default))
                        .foregroundColor(isCurrent ? .pink : Color.white.opacity(translationOpacity))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, 20)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(line.text + (line.translation.map { String(format: String(localized: "，翻譯：%@"), $0) } ?? ""))
        .accessibilityHint(isCurrent ? String(localized: "目前唱到的歌詞") : String(localized: "點擊跳轉至此句"))
    }
}

/// Isolated PiP toggle button observing only PiPLyricsEngine.
private struct PiPControlButton: View {
    @ObservedObject private var pipEngine = PiPLyricsEngine.shared

    var body: some View {
        let isPiPOn = pipEngine.isPiPActive || pipEngine.isPiPEnabled
        let buttonDiameter: CGFloat = 40

        Button {
            pipEngine.togglePiP()
        } label: {
            ZStack {
                Image(systemName: isPiPOn ? "pip.exit" : "pip.enter")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
            }
            .frame(width: buttonDiameter, height: buttonDiameter)
            .liquidGlassCircle(isActive: isPiPOn, activeTint: .pink)
            .contentShape(Circle())
        }
        .buttonStyle(LiquidSpringButtonStyle(scaleAmount: 0.90))
        .sensoryFeedback(.impact(weight: .medium), trigger: isPiPOn)
        .accessibilityLabel(isPiPOn ? String(localized: "關閉子母畫面 (PiP)") : String(localized: "開啟子母畫面 (PiP)"))
    }
}

/// Isolated more-options menu observing environment, Live Activity, and translation services without redrawing lyrics.
private struct NowPlayingMoreMenuButton: View {
    @ObservedObject private var envDetector = RuntimeEnvironmentDetector.shared
    @ObservedObject private var liveActivityEngine = LiveActivityLyricsEngine.shared
    @ObservedObject private var translationService = LyricsTranslationService.shared

    @Binding var showTranslation: Bool
    @Binding var showSearchSheet: Bool
    @Binding var showFileImporter: Bool

    var body: some View {
        let buttonDiameter: CGFloat = 40

        Menu {
            Toggle(isOn: $showTranslation) {
                Text("雙語歌詞")
            }

            if showTranslation && !translationService.availableLanguages.isEmpty {
                Menu {
                    Picker("翻譯語言", selection: $translationService.currentTargetLanguage) {
                        ForEach(translationService.availableLanguages) { lang in
                            Text(lang.displayName).tag(lang.identifier)
                        }
                    }
                } label: {
                    Label(
                        String(format: String(localized: "翻譯語言：%@"), currentLanguageDisplayName),
                        systemImage: "character.bubble"
                    )
                }
            }

            if !envDetector.isLiveContainer && envDetector.hasWidgetExtension {
                Toggle(isOn: Binding(
                    get: { liveActivityEngine.isEnabled },
                    set: { enabled in
                        liveActivityEngine.isEnabled = enabled
                        if enabled {
                            let monitor = AppleMusicMonitor.shared
                            liveActivityEngine.startActivity(track: monitor.currentTrack)
                            monitor.syncExternalEngines()
                        }
                    }
                )) {
                    Text("即時動態與動態島")
                }
            }

            Divider()

            Button {
                showSearchSheet = true
            } label: {
                Label("線上搜尋歌詞", systemImage: "magnifyingglass")
            }

            Button {
                showFileImporter = true
            } label: {
                Label("匯入本地 .lrc", systemImage: "square.and.arrow.down")
            }
        } label: {
            ZStack {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
            }
            .frame(width: buttonDiameter, height: buttonDiameter)
            .liquidGlassCircle(isActive: false)
            .contentShape(Circle())
        }
        .buttonStyle(LiquidSpringButtonStyle(scaleAmount: 0.90))
        .accessibilityLabel(String(localized: "更多歌詞操作選項"))
    }

    private var currentLanguageDisplayName: String {
        let currentId = translationService.currentTargetLanguage
        return translationService.availableLanguages.first(where: { $0.identifier == currentId })?.displayName ?? currentId
    }
}

/// Isolated translation task coordinator observing LyricsTranslationService without redrawing NowPlayingView.
private struct TranslationSyncView: View {
    @ObservedObject private var monitor = AppleMusicMonitor.shared
    @ObservedObject private var translationService = LyricsTranslationService.shared

    let showTranslation: Bool
    @State private var translationConfig: TranslationSession.Configuration? = nil

    var body: some View {
        Color.clear
            .onAppear {
                checkAndTriggerTranslation()
            }
            .onChange(of: showTranslation) { _, isEnabled in
                if isEnabled {
                    checkAndTriggerTranslation()
                }
            }
            .onChange(of: monitor.currentLyrics.id) { _, _ in
                checkAndTriggerTranslation()
            }
            .onChange(of: translationService.currentTargetLanguage) { _, _ in
                checkAndTriggerTranslation(forceTargetLanguageChange: true)
            }
            .translationTask(translationConfig) { session in
                let targetId = translationService.currentTargetLanguage
                let lyrics = monitor.currentLyrics
                if let translated = await LyricsTranslationService.translateLyrics(lyrics, using: session, targetLanguageId: targetId) {
                    guard !Task.isCancelled,
                          monitor.currentLyrics.id == lyrics.id,
                          translationService.currentTargetLanguage == targetId else { return }
                    monitor.applyTranslatedLyrics(translated)
                }
            }
    }

    private func checkAndTriggerTranslation(forceTargetLanguageChange: Bool = false) {
        guard showTranslation else { return }
        let lyrics = monitor.currentLyrics
        guard !lyrics.lines.isEmpty else { return }

        let targetId = translationService.currentTargetLanguage

        // Convert Simplified to Traditional Chinese directly if applicable, skipping API translation.
        if LyricsTranslationService.isSameLanguage(lyrics: lyrics, targetLanguageId: targetId) {
            if LyricsTranslationService.isTargetHantAndLyricsSimplified(lyrics: lyrics, targetLanguageId: targetId) {
                var converted = LyricsTranslationService.convertLyricsToTraditional(lyrics)
                converted.lines = converted.lines.map { line in
                    var copy = line
                    copy.translation = nil
                    return copy
                }
                converted.translationTargetLanguage = "zh-Hant"
                LyricsProviderService.shared.saveLyricsToCache(converted)
                monitor.applyTranslatedLyrics(converted)
            }
            return
        }

        if forceTargetLanguageChange || LyricsTranslationService.shouldTranslate(lyrics: lyrics, targetLanguageId: targetId) {
            let targetLocale = Locale.Language(identifier: targetId)
            if translationConfig?.target != targetLocale {
                translationConfig = .init(target: targetLocale)
            } else {
                translationConfig?.invalidate()
            }
        }
    }
}

