import SwiftUI
import CoreLocation

/// Live Activity and Dynamic Island configuration view.
public struct LiveActivitySettingsView: View {
    @ObservedObject private var liveActivityEngine = LiveActivityLyricsEngine.shared
    @ObservedObject private var monitor = AppleMusicMonitor.shared
    @ObservedObject private var keepAlive = BackgroundKeepAliveManager.shared

    public init() {}

    public var body: some View {
        Form {
            // MARK: - Main Feature Toggle
            Section {
                Toggle("啟用即時動態", isOn: $liveActivityEngine.isEnabled)
                    .onChange(of: liveActivityEngine.isEnabled) { _, newValue in
                        if newValue {
                            liveActivityEngine.startActivity(track: monitor.currentTrack)
                            monitor.syncExternalEngines()
                        }
                    }

                if let error = liveActivityEngine.lastErrorMessage {
                    Text(error)
                        .font(.footnote)
                        .foregroundColor(.red)
                }
            } header: {
                Text("功能啟用")
            }

            if liveActivityEngine.isEnabled {
                // MARK: - Appearance & Display
                Section {
                    NavigationLink {
                        DynamicIslandCompactStyleSettingsView(selectedStyle: $liveActivityEngine.compactStyle)
                    } label: {
                        LabeledContent("動態島樣式", value: liveActivityEngine.compactStyle.title)
                    }

                    Picker("副行顯示", selection: $liveActivityEngine.secondaryMode) {
                        ForEach(LiveActivitySecondaryMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                } header: {
                    Text("外觀與顯示")
                }

                // MARK: - Pause and Resume Policy
                Section {
                    Picker("暫停時", selection: $liveActivityEngine.pausePolicy) {
                        ForEach(LiveActivityPausePolicy.allCases) { policy in
                            Text(policy.title).tag(policy)
                        }
                    }

                    Picker("繼續播放時", selection: $liveActivityEngine.resumePolicy) {
                        ForEach(LiveActivityResumePolicy.allCases) { policy in
                            Text(policy.title).tag(policy)
                        }
                    }
                } header: {
                    Text("暫停與繼續行為")
                } footer: {
                    Text("即時動態被關閉後可能需要重新開啟此 App 來恢復")
                }

                // MARK: - Background Sync and Location Permissions
                Section {
                    LabeledContent("定位權限") {
                        Text(locationStatusDescription(keepAlive.locationAuthorizationStatus))
                            .foregroundColor(isLocationAuthorized ? .primary : .orange)
                    }

                    if !isLocationAuthorized {
                        Button("權限設定") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .foregroundColor(.pink)
                    }
                } header: {
                    Text("系統背景運作")
                } footer: {
                    Text("僅用於維持背景即時歌詞刷新，不會收集或上傳位置資訊。")
                }
            }
        }
        .navigationTitle("即時動態")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var isLocationAuthorized: Bool {
        keepAlive.locationAuthorizationStatus == .authorizedWhenInUse ||
        keepAlive.locationAuthorizationStatus == .authorizedAlways
    }

    private func locationStatusDescription(_ status: CLAuthorizationStatus) -> String {
        switch status {
        case .authorizedWhenInUse:
            return String(localized: "使用期間")
        case .authorizedAlways:
            return String(localized: "永遠允許")
        case .denied, .restricted:
            return String(localized: "未允許")
        case .notDetermined:
            return String(localized: "尚未要求")
        @unknown default:
            return String(localized: "未知狀態")
        }
    }
}

// MARK: - Dynamic Island Compact Preview
private struct DynamicIslandCompactPreview: View {
    let style: DynamicIslandCompactStyle
    @ObservedObject private var monitor = AppleMusicMonitor.shared

    private var sampleLyric: String {
        if let idx = monitor.currentLineIndex, idx < monitor.currentLyrics.lines.count {
            let line = monitor.currentLyrics.lines[idx].text
            if !line.isEmpty { return line }
        }
        if !monitor.currentTrack.title.isEmpty && monitor.currentTrack.title != TrackInfo.placeholder.title {
            return monitor.currentTrack.title
        }
        return String(localized: "AuraLyrics 即時滾動歌詞")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                switch style {
                case .artworkAndText:
                    if let artworkData = monitor.currentTrack.artworkData,
                       let uiImage = UIImage(data: artworkData) {
                        Image(uiImage: uiImage)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 18, height: 18)
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    } else {
                        ZStack {
                            LinearGradient(
                                colors: [Color.pink.opacity(0.8), Color.purple.opacity(0.8)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                            Image(systemName: "music.note")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.white)
                        }
                        .frame(width: 18, height: 18)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                case .iconAndText:
                    Image(systemName: "music.note")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.pink)
                case .textOnly:
                    EmptyView()
                }

                Spacer(minLength: 12)

                Text(sampleLyric)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundColor(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(Color.black)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(Color.white.opacity(0.12), lineWidth: 0.6)
            )
            .shadow(color: Color.black.opacity(0.18), radius: 6, x: 0, y: 3)
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: style)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
    }
}

// MARK: - Dynamic Island Compact Style Destination
private struct DynamicIslandCompactStyleSettingsView: View {
    @Binding var selectedStyle: DynamicIslandCompactStyle

    var body: some View {
        Form {
            Section {
                DynamicIslandCompactPreview(style: selectedStyle)
            } header: {
                Text("預覽畫面")
            }

            Section {
                ForEach(DynamicIslandCompactStyle.allCases) { style in
                    Button {
                        selectedStyle = style
                    } label: {
                        HStack(alignment: .center, spacing: 12) {
                            Text(style.title)
                                .font(.body)
                                .foregroundColor(.primary)
                            Spacer()
                            if selectedStyle == style {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.pink)
                                    .fontWeight(.semibold)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .navigationTitle("動態島樣式")
        .navigationBarTitleDisplayMode(.inline)
    }
}
