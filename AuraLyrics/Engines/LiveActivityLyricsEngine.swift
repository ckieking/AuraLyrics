import Foundation
import ActivityKit
import Combine
import NaturalLanguage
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

    /// Semantic dynamic-island segment with exact UTF-16 offsets in its source lyric line.
    public struct CompactLyricSegment: Equatable, Sendable {
        public let text: String
        public let startUTF16: Int
        public let endUTF16: Int
        public let visualWeight: Double

        public init(text: String, startUTF16: Int, endUTF16: Int, visualWeight: Double) {
            self.text = text
            self.startUTF16 = startUTF16
            self.endUTF16 = endUTF16
            self.visualWeight = visualWeight
        }
    }

    private struct SemanticToken {
        let startIndex: String.Index
        let endIndex: String.Index
        let startUTF16: Int
        let endUTF16: Int
        let endsWithPunctuation: Bool
    }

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
        let hasVS16 = character.unicodeScalars.contains { $0.value == 0xFE0F }
        let isWide = hasVS16 || character.unicodeScalars.contains { scalar in
            let value = scalar.value
            if (0xFF61...0xFFDC).contains(value) || (0xFE00...0xFE0F).contains(value) || (0xE0100...0xE01EF).contains(value) {
                return false
            }
            return value >= 0x2E80
        }
        if isWide { return 2.0 }
        if "ilI1'.,:;!|() ".contains(character) { return 0.6 }
        if "mwMW".contains(character) { return 1.35 }
        if character.isASCII && character.isUppercase { return 1.2 }
        if "@#%&".contains(character) { return 1.2 }
        return 1.0
    }

    private nonisolated static func visualWidth(of text: Substring) -> Double {
        text.reduce(0.0) { $0 + visualWidth(of: $1) }
    }

    private nonisolated static func isClausePunctuation(_ ch: Character) -> Bool {
        "，。！？；、,.;!?—…".contains(ch)
    }

    private nonisolated static func makeTrimmedSegment(
        in text: String,
        from rawStart: String.Index,
        to rawEnd: String.Index
    ) -> CompactLyricSegment? {
        var s = rawStart
        var e = rawEnd
        while s < e && text[s].isWhitespace {
            s = text.index(after: s)
        }
        while e > s {
            let prev = text.index(before: e)
            if text[prev].isWhitespace {
                e = prev
            } else {
                break
            }
        }
        guard s < e else { return nil }
        let slice = text[s..<e]
        return CompactLyricSegment(
            text: String(slice),
            startUTF16: text.utf16.distance(from: text.startIndex, to: s),
            endUTF16: text.utf16.distance(from: text.startIndex, to: e),
            visualWeight: visualWidth(of: slice)
        )
    }

    private nonisolated static func splitTokenByWeight(
        in text: String,
        start: String.Index,
        end: String.Index,
        maxWeightedUnits: Double
    ) -> [SemanticToken] {
        var result: [SemanticToken] = []
        var cursor = start
        while cursor < end {
            var next = cursor
            var acc = 0.0
            while next < end {
                let w = visualWidth(of: text[next])
                if next > cursor && acc + w > maxWeightedUnits {
                    break
                }
                acc += w
                next = text.index(after: next)
            }
            if next == cursor {
                next = text.index(after: cursor)
            }
            let lastChar = text[text.index(before: next)]
            result.append(SemanticToken(
                startIndex: cursor,
                endIndex: next,
                startUTF16: text.utf16.distance(from: text.startIndex, to: cursor),
                endUTF16: text.utf16.distance(from: text.startIndex, to: next),
                endsWithPunctuation: isClausePunctuation(lastChar)
            ))
            cursor = next
        }
        return result
    }

    /// Splits a lyric line into balanced, semantically natural segments using punctuation clauses, `NLTokenizer`, and DP packing.
    public nonisolated static func splitForCompactDynamicIsland(
        _ text: String,
        maxWeightedUnits: Double,
        maxSegments: Int = 6
    ) -> [CompactLyricSegment] {
        guard let full = makeTrimmedSegment(in: text, from: text.startIndex, to: text.endIndex) else {
            return [CompactLyricSegment(text: "", startUTF16: 0, endUTF16: 0, visualWeight: 0)]
        }
        guard maxWeightedUnits.isFinite, maxWeightedUnits > 0, maxSegments > 1, full.visualWeight > maxWeightedUnits else {
            return [full]
        }

        let trimmedStart = text.utf16.index(text.startIndex, offsetBy: full.startUTF16)
        let trimmedEnd = text.utf16.index(text.startIndex, offsetBy: full.endUTF16)

        // 1. Split into clauses on punctuation, keeping trailing punctuation runs attached.
        var clauses: [(String.Index, String.Index, Bool)] = []
        var clauseStart = trimmedStart
        var idx = trimmedStart
        while idx < trimmedEnd {
            if isClausePunctuation(text[idx]) {
                var puncEnd = text.index(after: idx)
                while puncEnd < trimmedEnd && isClausePunctuation(text[puncEnd]) {
                    puncEnd = text.index(after: puncEnd)
                }
                clauses.append((clauseStart, puncEnd, true))
                var nextStart = puncEnd
                while nextStart < trimmedEnd && text[nextStart].isWhitespace {
                    nextStart = text.index(after: nextStart)
                }
                clauseStart = nextStart
                idx = nextStart
            } else {
                idx = text.index(after: idx)
            }
        }
        if clauseStart < trimmedEnd {
            clauses.append((clauseStart, trimmedEnd, false))
        }

        // 2. Tokenize over-budget clauses with NLTokenizer (.word), keeping exact UTF-16 ranges.
        var tokens: [SemanticToken] = []
        for (cStart, cEnd, endsWithPunc) in clauses {
            guard let clauseSeg = makeTrimmedSegment(in: text, from: cStart, to: cEnd) else { continue }
            let cs = text.utf16.index(text.startIndex, offsetBy: clauseSeg.startUTF16)
            let ce = text.utf16.index(text.startIndex, offsetBy: clauseSeg.endUTF16)

            if clauseSeg.visualWeight <= maxWeightedUnits {
                tokens.append(SemanticToken(
                    startIndex: cs,
                    endIndex: ce,
                    startUTF16: clauseSeg.startUTF16,
                    endUTF16: clauseSeg.endUTF16,
                    endsWithPunctuation: endsWithPunc
                ))
                continue
            }

            let tokenizer = NLTokenizer(unit: .word)
            tokenizer.string = text
            var wordRanges: [Range<String.Index>] = []
            tokenizer.enumerateTokens(in: cs..<ce) { range, _ in
                wordRanges.append(range)
                return true
            }

            if wordRanges.isEmpty {
                tokens.append(contentsOf: splitTokenByWeight(in: text, start: cs, end: ce, maxWeightedUnits: maxWeightedUnits))
                continue
            }

            var clauseTokens: [SemanticToken] = []
            var cursor = cs
            for (wIdx, wRange) in wordRanges.enumerated() {
                var tokStart = min(max(wRange.lowerBound, cursor), ce)
                var tokEnd = min(wRange.upperBound, ce)
                if cursor < tokStart {
                    var gapEnd = tokStart
                    while gapEnd > cursor && text[text.index(before: gapEnd)].isWhitespace {
                        gapEnd = text.index(before: gapEnd)
                    }
                    let gap = text[cursor..<gapEnd]
                    if !gap.isEmpty {
                        if let prev = clauseTokens.popLast() {
                            let mergedWeight = visualWidth(of: text[prev.startIndex..<gapEnd])
                            if mergedWeight > maxWeightedUnits {
                                clauseTokens.append(contentsOf: splitTokenByWeight(in: text, start: prev.startIndex, end: gapEnd, maxWeightedUnits: maxWeightedUnits))
                            } else {
                                let mergedLast = text[text.index(before: gapEnd)]
                                clauseTokens.append(SemanticToken(
                                    startIndex: prev.startIndex,
                                    endIndex: gapEnd,
                                    startUTF16: prev.startUTF16,
                                    endUTF16: text.utf16.distance(from: text.startIndex, to: gapEnd),
                                    endsWithPunctuation: isClausePunctuation(mergedLast)
                                ))
                            }
                        } else {
                            tokStart = cursor
                        }
                    }
                }
                if wIdx == wordRanges.count - 1 && tokEnd < ce {
                    tokEnd = ce
                }
                guard tokStart < tokEnd else {
                    cursor = max(cursor, tokEnd)
                    continue
                }
                let tokWeight = visualWidth(of: text[tokStart..<tokEnd])
                if tokWeight > maxWeightedUnits {
                    clauseTokens.append(contentsOf: splitTokenByWeight(in: text, start: tokStart, end: tokEnd, maxWeightedUnits: maxWeightedUnits))
                } else {
                    let lastCh = text[text.index(before: tokEnd)]
                    clauseTokens.append(SemanticToken(
                        startIndex: tokStart,
                        endIndex: tokEnd,
                        startUTF16: text.utf16.distance(from: text.startIndex, to: tokStart),
                        endUTF16: text.utf16.distance(from: text.startIndex, to: tokEnd),
                        endsWithPunctuation: isClausePunctuation(lastCh)
                    ))
                }
                cursor = tokEnd
            }
            tokens.append(contentsOf: clauseTokens)
        }

        let n = tokens.count
        guard n >= 2 else { return [full] }

        // 3. Build O(L) prefix-sum table over UTF-16 offsets for O(1) span width lookups.
        let utf16Count = text.utf16.count
        var utf16Prefix = [Double](repeating: 0.0, count: utf16Count + 1)
        var charCursor = text.startIndex
        var offsetCursor = 0
        while charCursor < text.endIndex {
            let nextChar = text.index(after: charCursor)
            let charUTF16Len = text.utf16.distance(from: charCursor, to: nextChar)
            let charWidth = visualWidth(of: text[charCursor])
            let running = utf16Prefix[offsetCursor]
            for step in 1...charUTF16Len {
                utf16Prefix[offsetCursor + step] = running + (step == charUTF16Len ? charWidth : 0.0)
            }
            offsetCursor += charUTF16Len
            charCursor = nextChar
        }

        let maxK = min(maxSegments, n)
        let effectiveCap = max(maxWeightedUnits, (full.visualWeight / Double(maxK)) * 1.05)

        var kMin = maxK
        for candidateK in 2...maxK {
            if full.visualWeight <= effectiveCap * Double(candidateK) {
                kMin = candidateK
                break
            }
        }

        // 4. DP minimum-raggedness partitioning over candidateK in kMin...maxK, stopping on first zero-overflow split.
        let inf = Double.infinity
        var bestRanges: [(Int, Int)] = []
        var bestOverflowCount = Int.max
        var bestMaxSegWidth = inf
        var bestTotalCost = inf

        for candidateK in kMin...maxK {
            let idealWidth = full.visualWeight / Double(candidateK)
            let minChunkWeight = min(4.0, idealWidth * 0.50)

            var dp = [[Double]](repeating: [Double](repeating: inf, count: n + 1), count: candidateK + 1)
            var parent = [[Int]](repeating: [Int](repeating: 0, count: n + 1), count: candidateK + 1)
            dp[0][0] = 0.0

            for k in 1...candidateK {
                let minJ = k
                let maxJ = n - (candidateK - k)
                guard minJ <= maxJ else { continue }
                for j in minJ...maxJ {
                    let minI = k - 1
                    let maxI = j - 1
                    for i in minI...maxI {
                        let prevCost = dp[k - 1][i]
                        guard prevCost.isFinite else { continue }
                        let segWidth = utf16Prefix[tokens[j - 1].endUTF16] - utf16Prefix[tokens[i].startUTF16]
                        let diff = segWidth - idealWidth
                        var cost = diff * diff
                        if segWidth > effectiveCap {
                            cost += 400.0
                        }
                        if segWidth < minChunkWeight {
                            cost += 90.0
                        }
                        if tokens[j - 1].endsWithPunctuation {
                            cost -= 12.0
                        }
                        let totalCost = prevCost + cost
                        if totalCost < dp[k][j] {
                            dp[k][j] = totalCost
                            parent[k][j] = i
                        }
                    }
                }
            }

            let finalCost = dp[candidateK][n]
            guard finalCost.isFinite else { continue }

            var ranges: [(Int, Int)] = []
            ranges.reserveCapacity(candidateK)
            var curJ = n
            for k in stride(from: candidateK, through: 1, by: -1) {
                let curI = parent[k][curJ]
                ranges.append((curI, curJ))
                curJ = curI
            }
            ranges.reverse()

            var overflowCount = 0
            var maxSegWidth = 0.0
            for (i, j) in ranges {
                let segWidth = utf16Prefix[tokens[j - 1].endUTF16] - utf16Prefix[tokens[i].startUTF16]
                if segWidth > effectiveCap {
                    overflowCount += 1
                }
                if segWidth > maxSegWidth {
                    maxSegWidth = segWidth
                }
            }

            let isBetter = overflowCount < bestOverflowCount
                || (overflowCount == bestOverflowCount && maxSegWidth < bestMaxSegWidth - 1e-6)
                || (overflowCount == bestOverflowCount && abs(maxSegWidth - bestMaxSegWidth) <= 1e-6 && finalCost < bestTotalCost)
            if isBetter {
                bestRanges = ranges
                bestOverflowCount = overflowCount
                bestMaxSegWidth = maxSegWidth
                bestTotalCost = finalCost
            }

            if overflowCount == 0 {
                break
            }
        }

        guard !bestRanges.isEmpty else { return [full] }

        var segments: [CompactLyricSegment] = []
        segments.reserveCapacity(bestRanges.count)
        for (i, j) in bestRanges {
            if let seg = makeTrimmedSegment(in: text, from: tokens[i].startIndex, to: tokens[j - 1].endIndex) {
                segments.append(seg)
            }
        }
        return segments.isEmpty ? [full] : segments
    }

    /// Splits a lyric line into balanced string segments sized for Dynamic Island compact trailing display.
    public nonisolated static func paginateForCompactDynamicIsland(
        _ text: String,
        maxWeightedUnits: Double,
        maxSegments: Int = 6
    ) -> [String] {
        splitForCompactDynamicIsland(text, maxWeightedUnits: maxWeightedUnits, maxSegments: maxSegments).map(\.text)
    }

    private nonisolated static func resolveSegmentStartDelays(
        sourceLine: String,
        segments: [CompactLyricSegment],
        syllables: [LyricSyllable]?,
        lineStartTimeMs: Int?,
        currentPlaybackTimeSec: TimeInterval?,
        nextLineIntervalSec: TimeInterval?
    ) -> (initialIndex: Int, futureSteps: [(segmentIndex: Int, delaySec: TimeInterval)]) {
        guard segments.count > 1 else {
            return (0, [])
        }

        if let syllables = syllables, !syllables.isEmpty {
            let combined = syllables.map(\.text).joined()
            if combined.utf16.elementsEqual(sourceLine.utf16) {
                var sylRanges: [(startUTF16: Int, endUTF16: Int, timeMs: Int)] = []
                sylRanges.reserveCapacity(syllables.count)
                var utf16Cursor = 0
                for syl in syllables {
                    let len = syl.text.utf16.count
                    sylRanges.append((utf16Cursor, utf16Cursor + len, syl.timeMs))
                    utf16Cursor += len
                }

                let baseMs = lineStartTimeMs ?? syllables.first?.timeMs ?? 0
                var segStartMs: [Int] = []
                segStartMs.reserveCapacity(segments.count)
                var lastMs = baseMs
                var matchedAll = true
                for (sIdx, seg) in segments.enumerated() {
                    if sIdx == 0 {
                        segStartMs.append(lastMs)
                        continue
                    }
                    guard let matched = sylRanges.first(where: { $0.endUTF16 > seg.startUTF16 }) else {
                        matchedAll = false
                        break
                    }
                    let resolvedMs = max(lastMs, matched.timeMs)
                    segStartMs.append(resolvedMs)
                    lastMs = resolvedMs
                }

                if matchedAll {
                    let currentMs: Int
                    if let currentSec = currentPlaybackTimeSec, currentSec.isFinite {
                        let scaled = (currentSec * 1000.0).rounded()
                        if scaled >= Double(Int.max) {
                            currentMs = Int.max
                        } else if scaled <= Double(Int.min) {
                            currentMs = Int.min
                        } else {
                            currentMs = Int(scaled)
                        }
                    } else {
                        currentMs = baseMs
                    }

                    var initialIndex = 0
                    for sIdx in 1..<segStartMs.count {
                        if segStartMs[sIdx] <= currentMs {
                            initialIndex = sIdx
                        } else {
                            break
                        }
                    }

                    var steps: [(segmentIndex: Int, delaySec: TimeInterval)] = []
                    var scheduledMs = Double(max(currentMs, segStartMs[initialIndex]))
                    for sIdx in (initialIndex + 1)..<segments.count {
                        let rawDeltaSec = (Double(segStartMs[sIdx]) - scheduledMs) / 1000.0
                        let clampedDelay: TimeInterval = rawDeltaSec.isFinite
                            ? min(max(rawDeltaSec, 0.45), 60.0)
                            : 0.45
                        steps.append((segmentIndex: sIdx, delaySec: clampedDelay))
                        scheduledMs += clampedDelay * 1000.0
                    }
                    return (initialIndex, steps)
                }
            }
        }

        guard let interval = nextLineIntervalSec, interval.isFinite, interval > 0 else {
            return (0, [])
        }
        let remainingBudget = max(0.0, min(interval, 60.0) - 0.35)
        let segWeights = segments.map { max(1.0, $0.visualWeight) }
        let totalSegWeight = segWeights.reduce(0.0, +)
        guard remainingBudget > 0, totalSegWeight > 0 else {
            return (0, [])
        }

        var steps: [(segmentIndex: Int, delaySec: TimeInterval)] = []
        let minStep: TimeInterval = min(0.35, remainingBudget / Double(segments.count))
        var remaining = remainingBudget
        var remainingWeight = totalSegWeight
        for sIdx in 1..<segments.count {
            let weight = segWeights[sIdx - 1]
            let stepsLeft = Double(segments.count - sIdx + 1)
            let maxAllowed = max(minStep, remaining - minStep * (stepsLeft - 1.0))
            let idealDelay = remainingWeight > 0 ? (remaining * (weight / remainingWeight)) : minStep
            let stepDelay = min(max(idealDelay, minStep), maxAllowed)
            steps.append((segmentIndex: sIdx, delaySec: stepDelay))
            remaining = max(0.0, remaining - stepDelay)
            remainingWeight = max(0.0, remainingWeight - weight)
        }
        return (0, steps)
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
        needsCompactRepaging = (initialLine?.isEmpty == false)

        // Update existing activity in place to prevent animation flickering.
        if let activity = currentActivity {
            lastSentState = initialContentState
            updateTask?.cancel()
            updateTask = Task {
                guard !Task.isCancelled else { return }
                await activity.update(
                    ActivityContent(
                        state: initialContentState,
                        staleDate: Date().addingTimeInterval(8)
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
                    staleDate: Date().addingTimeInterval(8)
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
        nextLineIntervalSec: TimeInterval? = nil,
        syllables: [LyricSyllable]? = nil,
        lineStartTimeMs: Int? = nil,
        currentPlaybackTimeSec: TimeInterval? = nil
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

        let compactBudget = 10.0
        let alignedSyllables: [LyricSyllable]?
        let segments: [CompactLyricSegment]
        if isPlaying && !line.isEmpty {
            if let syllables = syllables,
               !syllables.isEmpty,
               syllables.map(\.text).joined().utf16.elementsEqual(line.utf16) {
                alignedSyllables = syllables
                segments = Self.splitForCompactDynamicIsland(
                    line,
                    maxWeightedUnits: compactBudget,
                    maxSegments: 6
                )
            } else {
                alignedSyllables = nil
                if let interval = nextLineIntervalSec, interval.isFinite, interval >= 1.7 {
                    let maxSegs = min(6, max(1, Int((min(interval, 60.0) + 1e-9) / 0.85)))
                    segments = Self.splitForCompactDynamicIsland(
                        line,
                        maxWeightedUnits: compactBudget,
                        maxSegments: maxSegs
                    )
                } else {
                    segments = []
                }
            }
        } else {
            alignedSyllables = nil
            segments = []
        }

        let schedule = Self.resolveSegmentStartDelays(
            sourceLine: line,
            segments: segments,
            syllables: alignedSyllables,
            lineStartTimeMs: lineStartTimeMs,
            currentPlaybackTimeSec: currentPlaybackTimeSec,
            nextLineIntervalSec: nextLineIntervalSec
        )
        let initialCompactLine: String? = segments.count > 1 ? segments[schedule.initialIndex].text : nil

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

        updateTask?.cancel()
        updateTask = Task {
            guard !Task.isCancelled else { return }
            await activity.update(
                ActivityContent(
                    state: updatedState,
                    staleDate: targetStaleDate
                )
            )
        }

        if segments.count > 1 && !schedule.futureSteps.isEmpty {
            let activityID = activity.id
            let futureSteps = schedule.futureSteps
            compactPagingTask = Task { @MainActor [weak self] in
                for step in futureSteps {
                    try? await Task.sleep(nanoseconds: UInt64(step.delaySec * 1_000_000_000))
                    guard !Task.isCancelled,
                          let self = self,
                          self.currentActivity?.id == activityID,
                          var state = self.lastSentState,
                          state.currentLine == line,
                          state.isPlaying else {
                        return
                    }
                    state.compactLine = segments[step.segmentIndex].text
                    self.lastSentState = state
                    let refreshedStale = max(targetStaleDate, Date().addingTimeInterval(4.0))
                    self.updateTask?.cancel()
                    self.updateTask = Task {
                        guard !Task.isCancelled else { return }
                        await activity.update(
                            ActivityContent(
                                state: state,
                                staleDate: refreshedStale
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
        updateTask?.cancel()
        updateTask = Task {
            guard !Task.isCancelled else { return }
            await activity.update(
                ActivityContent(
                    state: last,
                    staleDate: nextStale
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
                            staleDate: nil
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
                            staleDate: nil
                        )
                    )
                }
            }
        }
    }

    public func handlePlaybackResumed(track: TrackInfo) {
        pauseTimer?.invalidate()
        pauseTimer = nil
        compactPagingTask?.cancel()
        compactPagingTask = nil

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
                            staleDate: Date().addingTimeInterval(8)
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
        updateTask?.cancel()
        updateTask = Task {
            guard !Task.isCancelled else { return }
            await activity.update(
                ActivityContent(
                    state: state,
                    staleDate: Date().addingTimeInterval(8)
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
