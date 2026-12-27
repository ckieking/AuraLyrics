#if DEBUG
import ActivityKit
import Foundation
import SwiftUI
import UIKit

/// Debug-only test harness for deterministic UI and Live Activity verification.
@MainActor
public final class UITestHarness: ObservableObject {
    public static let shared = UITestHarness()

    public static var isActive: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["UI_TEST_SCENARIO"] != nil || CommandLine.arguments.contains("-UITestMode")
    }

    @Published public private(set) var scenario: String = "default"
    @Published public private(set) var status: String = "IDLE"
    @Published public private(set) var errorMessage: String = ""
    @Published public private(set) var stepIndex: Int = 0

    public var showsOverlay: Bool {
        scenario.hasPrefix("dynamic_island_")
    }

    private var currentActivity: Activity<LyricsActivityAttributes>?
    private var launchTask: Task<Void, Never>?
    private var cyclingTask: Task<Void, Never>?
    private let backgroundTaskToken = BackgroundTaskToken()
    private var steps: [LyricsActivityAttributes.ContentState] = []
    private var activeAlbumTitle: String = "UI Test Album"
    private var activeTotalDuration: Double = 240.0

    private init() {}

    public func configureOnLaunch() {
        let env = ProcessInfo.processInfo.environment
        scenario = env["UI_TEST_SCENARIO"] ?? "default"
        status = "STARTING"
        errorMessage = ""
        stepIndex = 0

        print("[UITestHarness] Launching scenario: \(scenario)")

        guard scenario.hasPrefix("dynamic_island_") else {
            status = "APP_READY"
            return
        }

        let isLight = env["UI_TEST_IS_LIGHT"] == "1"
        let artworkPath = ensureSampleArtwork()
        let rawCompact = env["UI_TEST_COMPACT_STYLE"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let defaultCompact = rawCompact.isEmpty
            ? DynamicIslandCompactStyle.artworkAndText.rawValue
            : rawCompact

        steps = buildSteps(
            for: scenario,
            env: env,
            artworkPath: artworkPath,
            defaultCompact: defaultCompact,
            isLight: isLight
        )

        guard let initialState = steps.first else {
            status = "ERROR"
            errorMessage = "No steps defined for scenario \(scenario)"
            return
        }

        let markStale = (scenario == "dynamic_island_stale")
        let cycleInterval = Double(env["UI_TEST_STEP_INTERVAL"] ?? "2.2") ?? 2.2

        launchTask?.cancel()
        launchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.endAllExistingActivities()
            guard !Task.isCancelled else { return }
            await self.startActivity(initialState: initialState, markStale: markStale)
            guard !Task.isCancelled, self.currentActivity != nil else { return }

            if self.scenario == "dynamic_island_cycling", self.steps.count > 1 {
                self.startCycling(intervalSeconds: cycleInterval)
            }
        }
    }

    public func advanceStep() {
        guard let activity = currentActivity, !steps.isEmpty else { return }
        let targetIndex = (stepIndex + 1) % steps.count
        stepIndex = targetIndex
        let nextState = steps[targetIndex]
        Task { @MainActor [weak self] in
            let content = ActivityContent(state: nextState, staleDate: nil)
            await activity.update(content)
            guard let self, self.currentActivity?.id == activity.id else { return }
            self.status = "UPDATED:\(targetIndex)"
            print("[UITestHarness] Advanced to step \(targetIndex): \(nextState.currentLine)")
        }
    }

    public func endCurrentActivity() {
        launchTask?.cancel()
        launchTask = nil
        cyclingTask?.cancel()
        cyclingTask = nil
        endBackgroundTaskIfNeeded()
        Task { @MainActor [weak self] in
            await self?.endAllExistingActivities()
            guard let self else { return }
            self.currentActivity = nil
            self.status = "ENDED"
            print("[UITestHarness] Ended Live Activity")
        }
    }

    // MARK: - ActivityKit Operations

    private func startActivity(
        initialState: LyricsActivityAttributes.ContentState,
        markStale: Bool
    ) async {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            status = "ERROR"
            errorMessage = "Live Activities are disabled in Simulator settings"
            print("[UITestHarness] ERROR: \(errorMessage)")
            return
        }

        let attributes = LyricsActivityAttributes(
            albumTitle: activeAlbumTitle,
            totalDurationSec: activeTotalDuration
        )

        let staleDate: Date? = markStale ? Date().addingTimeInterval(-10) : nil
        let content = ActivityContent(state: initialState, staleDate: staleDate)

        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
            currentActivity = activity
            status = markStale ? "STALE" : "ACTIVE"
            print("[UITestHarness] Activity started id=\(activity.id) state=\(activity.activityState)")
        } catch {
            status = "ERROR"
            errorMessage = error.localizedDescription
            print("[UITestHarness] ERROR starting activity: \(error)")
        }
    }

    private func endAllExistingActivities() async {
        for activity in Activity<LyricsActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    private func startCycling(intervalSeconds: Double) {
        cyclingTask?.cancel()
        endBackgroundTaskIfNeeded()

        // Keep background execution alive briefly while Dynamic Island is visible on Home Screen.
        let token = backgroundTaskToken
        let taskID = UIApplication.shared.beginBackgroundTask(withName: "UITestCycling") {
            token.endIfNeeded()
        }
        token.set(taskID)

        let clampedSeconds = intervalSeconds.isFinite ? min(60.0, max(0.5, intervalSeconds)) : 2.2
        let nanos = UInt64(clampedSeconds * 1_000_000_000)
        cyclingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for idx in 1..<self.steps.count {
                do {
                    try await Task.sleep(nanoseconds: nanos)
                } catch {
                    return
                }
                guard !Task.isCancelled, let activity = self.currentActivity else { return }
                let nextState = self.steps[idx]
                let content = ActivityContent(state: nextState, staleDate: nil)
                await activity.update(content)
                guard !Task.isCancelled, self.currentActivity?.id == activity.id else { return }
                self.stepIndex = idx
                self.status = "UPDATED:\(idx)"
                print("[UITestHarness] Cycled to step \(idx): \(nextState.currentLine)")
            }
            self.endBackgroundTaskIfNeeded()
        }
    }

    private func endBackgroundTaskIfNeeded() {
        backgroundTaskToken.endIfNeeded()
    }

    private final class BackgroundTaskToken: @unchecked Sendable {
        private let lock = NSLock()
        private var id: UIBackgroundTaskIdentifier = .invalid

        func set(_ newID: UIBackgroundTaskIdentifier) {
            lock.lock()
            let previous = id
            id = newID
            lock.unlock()
            if previous != .invalid {
                UIApplication.shared.endBackgroundTask(previous)
            }
        }

        func endIfNeeded() {
            lock.lock()
            let current = id
            id = .invalid
            lock.unlock()
            if current != .invalid {
                UIApplication.shared.endBackgroundTask(current)
            }
        }
    }

    // MARK: - Scenario Fixtures

    private func buildSteps(
        for scenario: String,
        env: [String: String],
        artworkPath: String?,
        defaultCompact: String,
        isLight: Bool
    ) -> [LyricsActivityAttributes.ContentState] {
        let overrideLyric = env["UI_TEST_LYRIC"]
        let overrideSecondary = env["UI_TEST_SECONDARY"]
        let overrideTrack = env["UI_TEST_TRACK"]
        let overrideArtist = env["UI_TEST_ARTIST"]

        func makeState(
            currentLine: String,
            secondaryLine: String? = nil,
            trackTitle: String,
            artistName: String,
            progress: Double = 0.35,
            compactStyle: String? = nil,
            isPlaying: Bool = true
        ) -> LyricsActivityAttributes.ContentState {
            LyricsActivityAttributes.ContentState(
                currentLine: overrideLyric ?? currentLine,
                secondaryLine: overrideSecondary ?? secondaryLine,
                trackTitle: overrideTrack ?? trackTitle,
                artistName: overrideArtist ?? artistName,
                isPlaying: isPlaying,
                progress: progress,
                artworkPath: artworkPath,
                compactStyle: compactStyle ?? defaultCompact,
                isLightMode: isLight
            )
        }

        switch scenario {
        case "dynamic_island_short":
            return [
                makeState(
                    currentLine: "夜空中的星星",
                    secondaryLine: "Stars in the night sky",
                    trackTitle: "Midnight",
                    artistName: "Aura"
                )
            ]

        case "dynamic_island_long":
            return [
                makeState(
                    currentLine: "這是一段非常長的測試歌詞用來確認動態島緊湊態與展開態的截斷與縮放效果 Supercalifragilistic",
                    secondaryLine: "A very long bilingual translation line that tests horizontal overflow and minimumScaleFactor behavior",
                    trackTitle: "Very Long Track Title (Acoustic Live Version 2026)",
                    artistName: "Featured Artist Collaboration Orchestra"
                )
            ]

        case "dynamic_island_stale":
            return [
                makeState(
                    currentLine: "暫停前的最後一句歌詞",
                    secondaryLine: "Last lyric before pause",
                    trackTitle: "Paused Song",
                    artistName: "Aura",
                    isPlaying: false
                )
            ]

        case "dynamic_island_styles":
            return [
                makeState(
                    currentLine: "封面與歌詞模式測試",
                    secondaryLine: "artworkAndText",
                    trackTitle: "Style Test",
                    artistName: "Aura",
                    compactStyle: DynamicIslandCompactStyle.artworkAndText.rawValue
                ),
                makeState(
                    currentLine: "圖示與歌詞模式測試",
                    secondaryLine: "iconAndText",
                    trackTitle: "Style Test",
                    artistName: "Aura",
                    compactStyle: DynamicIslandCompactStyle.iconAndText.rawValue
                ),
                makeState(
                    currentLine: "僅歌詞模式測試",
                    secondaryLine: "textOnly",
                    trackTitle: "Style Test",
                    artistName: "Aura",
                    compactStyle: DynamicIslandCompactStyle.textOnly.rawValue
                )
            ]

        case "dynamic_island_cycling":
            let track = overrideTrack ?? "Cycling Demo"
            let artist = overrideArtist ?? "Aura"
            return [
                LyricsActivityAttributes.ContentState(
                    currentLine: "第一句：風吹過城市的邊緣",
                    secondaryLine: "Line 1: Wind blows past the city edge",
                    trackTitle: track,
                    artistName: artist,
                    isPlaying: true,
                    progress: 0.15,
                    artworkPath: artworkPath,
                    compactStyle: defaultCompact,
                    isLightMode: isLight
                ),
                LyricsActivityAttributes.ContentState(
                    currentLine: "第二句：霓虹倒映在濕潤的街道上",
                    secondaryLine: "Line 2: Neon reflects on wet streets",
                    trackTitle: track,
                    artistName: artist,
                    isPlaying: true,
                    progress: 0.35,
                    artworkPath: artworkPath,
                    compactStyle: defaultCompact,
                    isLightMode: isLight
                ),
                LyricsActivityAttributes.ContentState(
                    currentLine: "第三句：A longer mixed line 測試動態切換與寬度變化",
                    secondaryLine: "Line 3: Testing push transition and width",
                    trackTitle: track,
                    artistName: artist,
                    isPlaying: true,
                    progress: 0.55,
                    artworkPath: artworkPath,
                    compactStyle: defaultCompact,
                    isLightMode: isLight
                ),
                LyricsActivityAttributes.ContentState(
                    currentLine: "第四句：短句",
                    secondaryLine: "Line 4: Short",
                    trackTitle: track,
                    artistName: artist,
                    isPlaying: true,
                    progress: 0.75,
                    artworkPath: artworkPath,
                    compactStyle: defaultCompact,
                    isLightMode: isLight
                )
            ]

        default:
            return [
                makeState(
                    currentLine: "預設測試歌詞",
                    secondaryLine: "Default test lyric",
                    trackTitle: "Test Track",
                    artistName: "Test Artist"
                )
            ]
        }
    }

    private func ensureSampleArtwork() -> String? {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.com.auralyrics"
        ) else {
            return nil
        }

        let fileURL = containerURL.appendingPathComponent("ui_test_artwork.png")
        let size = CGSize(width: 120, height: 120)
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { ctx in
            let colors = [
                UIColor(red: 0.95, green: 0.25, blue: 0.48, alpha: 1.0).cgColor,
                UIColor(red: 0.22, green: 0.16, blue: 0.55, alpha: 1.0).cgColor
            ] as CFArray
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors,
                locations: [0.0, 1.0]
            ) {
                ctx.cgContext.drawLinearGradient(
                    gradient,
                    start: .zero,
                    end: CGPoint(x: size.width, y: size.height),
                    options: []
                )
            }
            let symbolConfig = UIImage.SymbolConfiguration(pointSize: 48, weight: .bold)
            if let note = UIImage(systemName: "music.note", withConfiguration: symbolConfig)?
                .withTintColor(.white, renderingMode: .alwaysOriginal) {
                let origin = CGPoint(
                    x: (size.width - note.size.width) / 2,
                    y: (size.height - note.size.height) / 2
                )
                note.draw(at: origin)
            }
        }

        guard let data = image.pngData() else { return nil }
        do {
            try data.write(to: fileURL, options: .atomic)
            return fileURL.path
        } catch {
            print("[UITestHarness] Failed to write sample artwork: \(error)")
            return nil
        }
    }
}

/// Minimal debug overlay exposing harness state and controls to XCUITest.
struct UITestOverlayView: View {
    @ObservedObject private var harness = UITestHarness.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("UI Test: \(harness.scenario)")
                    .font(.caption2.bold())
                    .accessibilityIdentifier("ui_test_scenario")
                Spacer()
                Text(harness.status)
                    .font(.caption2.monospaced())
                    .accessibilityIdentifier("ui_test_status")
            }

            if !harness.errorMessage.isEmpty {
                Text(harness.errorMessage)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .accessibilityIdentifier("ui_test_error")
            }

            HStack(spacing: 8) {
                Button("Advance") {
                    harness.advanceStep()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .accessibilityIdentifier("ui_test_advance_btn")

                Button("End") {
                    harness.endCurrentActivity()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .accessibilityIdentifier("ui_test_end_btn")
            }
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }
}
#endif
