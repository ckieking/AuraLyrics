import SwiftUI

/// Three-dot Apple Music style rhythm indicator displayed during long intros and interludes.
public struct AppleMusicInterludeDotsView: View {
    let startMs: Int
    let endMs: Int
    let currentPlaybackTimeSec: TimeInterval
    let isIntro: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(startMs: Int, endMs: Int, currentPlaybackTimeSec: TimeInterval, isIntro: Bool = false) {
        self.startMs = startMs
        self.endMs = endMs
        self.currentPlaybackTimeSec = currentPlaybackTimeSec
        self.isIntro = isIntro
    }

    private var overallProgress: Double {
        let startSec = Double(startMs) / 1000.0
        let endSec = Double(endMs) / 1000.0
        let span = max(0.001, endSec - startSec)
        let elapsed = currentPlaybackTimeSec - startSec
        return min(1.0, max(0.0, elapsed / span))
    }

    /// Smooth collapse progress during the final 220ms before the next lyric line begins.
    private var exitProgress: Double {
        let endSec = Double(endMs) / 1000.0
        let remainingSec = endSec - currentPlaybackTimeSec
        if remainingSec <= 0.0 { return 1.0 }
        let collapseWindowSec = 0.22
        guard remainingSec < collapseWindowSec else { return 0.0 }
        let t = 1.0 - (remainingSec / collapseWindowSec)
        return t * t * (3.0 - 2.0 * t)
    }

    public var body: some View {
        let collapse = reduceMotion ? 0.0 : exitProgress
        let breathScale = reduceMotion
            ? 1.0
            : (1.0 + 0.06 * sin(currentPlaybackTimeSec * (.pi * 2.0 / 1.8)))
        let exitScale = 1.0 - 0.24 * collapse
        let groupOpacity = 1.0 - collapse

        HStack(spacing: 12) {
            ForEach(0..<3, id: \.self) { index in
                dotView(for: index)
            }
        }
        .padding(.vertical, 8)
        .scaleEffect(breathScale * exitScale, anchor: .leading)
        .opacity(groupOpacity)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(isIntro ? String(localized: "前奏拍點指示器") : String(localized: "間奏拍點指示器"))
        .accessibilityHint(isIntro ? String(localized: "點擊跳回前奏起點") : String(localized: "點擊跳回此段間奏起點"))
        .transaction { $0.animation = nil }
    }

    @ViewBuilder
    private func dotView(for index: Int) -> some View {
        let segmentStart = Double(index) / 3.0
        let dotFill = min(1.0, max(0.0, (overallProgress - segmentStart) * 3.0))
        let dotOpacity = 0.28 + 0.72 * dotFill

        Circle()
            .fill(Color.white.opacity(dotOpacity))
            .frame(width: 14, height: 14)
            .shadow(
                color: dotFill > 0.1 ? Color.white.opacity(0.24 * dotFill) : .clear,
                radius: dotFill > 0.1 ? 3.0 * dotFill : 0,
                x: 0,
                y: 0
            )
    }
}
