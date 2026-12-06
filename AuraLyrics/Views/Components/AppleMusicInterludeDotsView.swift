import SwiftUI

/// Three-dot Apple Music style rhythm indicator displayed during long intros and interludes.
public struct AppleMusicInterludeDotsView: View {
    let startMs: Int
    let endMs: Int
    let currentPlaybackTimeMs: Int
    let isIntro: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(startMs: Int, endMs: Int, currentPlaybackTimeMs: Int, isIntro: Bool = false) {
        self.startMs = startMs
        self.endMs = endMs
        self.currentPlaybackTimeMs = currentPlaybackTimeMs
        self.isIntro = isIntro
    }

    private var overallProgress: Double {
        let span = max(1, endMs - startMs)
        let elapsed = currentPlaybackTimeMs - startMs
        return min(1.0, max(0.0, Double(elapsed) / Double(span)))
    }

    /// Smooth collapse progress during the final 320ms before the next lyric line begins.
    private var exitProgress: Double {
        let remainingMs = endMs - currentPlaybackTimeMs
        if remainingMs <= 0 { return 1.0 }
        let collapseWindowMs = 320.0
        guard Double(remainingMs) < collapseWindowMs else { return 0.0 }
        let t = 1.0 - (Double(remainingMs) / collapseWindowMs)
        return t * t * (3.0 - 2.0 * t)
    }

    public var body: some View {
        let collapse = reduceMotion ? 0.0 : exitProgress
        let groupScale = 1.0 - 0.26 * collapse
        let groupOpacity = 1.0 - collapse

        HStack(spacing: 10) {
            ForEach(0..<3, id: \.self) { index in
                dotView(for: index)
            }
        }
        .padding(.vertical, 6)
        .scaleEffect(groupScale, anchor: .leading)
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

        if reduceMotion {
            Circle()
                .fill(Color.white.opacity(dotOpacity))
                .frame(width: 11, height: 11)
        } else {
            let phase = (Double(currentPlaybackTimeMs) / 620.0) - (Double(index) * 0.6)
            let wave = sin(phase)
            let scale = 0.96 + 0.06 * dotFill + 0.025 * wave
            let offsetY = CGFloat(-0.8 * wave)

            Circle()
                .fill(Color.white.opacity(dotOpacity))
                .frame(width: 11, height: 11)
                .scaleEffect(scale)
                .offset(y: offsetY)
                .shadow(
                    color: dotFill > 0.1 ? Color.white.opacity(0.22 * dotFill) : .clear,
                    radius: dotFill > 0.1 ? 2.5 * dotFill : 0,
                    x: 0,
                    y: 0
                )
        }
    }
}
