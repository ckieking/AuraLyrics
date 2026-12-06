import SwiftUI
import ActivityKit

/// Settings and diagnostic view providing options for PiP, Live Activities, lyrics sources, and runtime environment status.
struct SettingsView: View {
    @ObservedObject var pipEngine = PiPLyricsEngine.shared
    @ObservedObject var liveActivityEngine = LiveActivityLyricsEngine.shared
    @ObservedObject var pipVM = PiPLyricsViewModel.shared
    @ObservedObject var musicMonitor = AppleMusicMonitor.shared
    @ObservedObject var translationService = LyricsTranslationService.shared

    @State private var showResetCacheAlert = false
    @State private var cacheClearedToast = false
    @AppStorage("showBilingualLyrics") private var showTranslation = true

    var body: some View {
        NavigationStack {
            Form {
                // MARK: - Overlay & Live Display
                Section {
                    Toggle("子母畫面 (PiP)", isOn: Binding(
                        get: { pipEngine.isPiPEnabled },
                        set: { enable in
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            if enable {
                                pipEngine.startPiP()
                            } else {
                                pipEngine.stopPiP()
                            }
                        }
                    ))

                    if pipEngine.isPiPEnabled {
                        // Floating window aspect ratio preview (~3.5:1, height 80pt)
                        PiPLyricsView(viewModel: pipVM)
                            .frame(height: 80)
                            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                            .shadow(color: Color.black.opacity(0.15), radius: 10, y: 4)
                            .padding(.vertical, 4)
                    }

                    NavigationLink {
                        LiveActivitySettingsView()
                    } label: {
                        HStack {
                            Label("即時動態與動態島", systemImage: "waveform.badge.magnifyingglass")
                            Spacer()
                            Text(liveActivityEngine.isEnabled ? "已開啟" : "已關閉")
                                .foregroundColor(.secondary)
                        }
                    }
                } header: {
                    Text("懸浮與即時顯示")
                }

                // MARK: - Lyrics & Translation
                Section {
                    NavigationLink {
                        LyricsSourcePriorityView()
                    } label: {
                        Label("自動搜尋歌詞順位", systemImage: "arrow.up.arrow.down.square")
                    }

                    Toggle("顯示雙語歌詞", isOn: $showTranslation)
                        .onChange(of: showTranslation) { _, _ in
                            musicMonitor.syncExternalEngines()
                        }

                    if showTranslation {
                        Picker("目標翻譯語言", selection: $translationService.currentTargetLanguage) {
                            ForEach(translationService.availableLanguages) { lang in
                                Text(lang.displayName).tag(lang.identifier)
                            }
                        }
                    }
                } header: {
                    Text("歌詞與翻譯")
                }

                // MARK: - System & Storage
                Section {
                    NavigationLink {
                        SystemDiagnosticsView()
                    } label: {
                        Label("系統診斷", systemImage: "waveform.path.ecg")
                    }

                    Button(role: .destructive) {
                        showResetCacheAlert = true
                    } label: {
                        HStack {
                            Image(systemName: "trash")
                            Text("清除所有歌詞快取")
                        }
                        .frame(minHeight: 36)
                    }
                } header: {
                    Text("系統與儲存")
                }

                // MARK: - About and License
                Section {
                    HStack {
                        Text("應用程式版本")
                        Spacer()
                        Text(appVersionString)
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("開源授權")
                        Spacer()
                        Text("MPL-2.0")
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("關於 AuraLyrics")
                } footer: {
                    Text("版權聲明：本應用程式為開源第三方歌詞輔助工具。所有歌詞、翻譯、音訊元資料與專輯封面之版權與商標均屬原詞曲創作者、歌手、製作人及其相應唱片公司或版權方所有。")
                }
            }
            .navigationTitle("設定")
            .alert("確定清除所有歌詞快取？", isPresented: $showResetCacheAlert) {
                Button("取消", role: .cancel) {}
                Button("確定", role: .destructive) {
                    clearAllCache()
                }
            } message: {
                Text("此操作將刪除本機儲存的所有歌詞快取，再次播放將自動重新下載。")
            }
            .overlay(alignment: .bottom) {
                if cacheClearedToast {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                        Text("成功清除本機歌詞快取")
                            .font(.subheadline)
                            .fontWeight(.medium)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .liquidGlassCapsule()
                    .padding(.bottom, 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: cacheClearedToast)
        }
    }

    private func clearAllCache() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        LyricsProviderService.shared.clearAllCache()
        cacheClearedToast = true
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            cacheClearedToast = false
        }
    }

    /// Dynamically reads App marketing version and build number.
    private var appVersionString: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.10.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) Beta (Build \(build))"
    }
}

// MARK: - System Diagnostics Destination
private struct SystemDiagnosticsView: View {
    @ObservedObject private var envDetector = RuntimeEnvironmentDetector.shared
    @ObservedObject private var pipEngine = PiPLyricsEngine.shared
    @ObservedObject private var keepAlive = BackgroundKeepAliveManager.shared

    var body: some View {
        Form {
            Section {
                // Runtime Environment
                HStack {
                    Label {
                        Text("執行環境")
                    } icon: {
                        Image(systemName: envDetector.isLiveContainer ? "shippingbox.fill" : "iphone.gen3")
                            .foregroundColor(.pink)
                    }
                    Spacer()
                    HStack(spacing: 5) {
                        Image(systemName: envDetector.isLiveContainer ? "info.circle.fill" : "checkmark.seal.fill")
                            .foregroundColor(envDetector.isLiveContainer ? .orange : .green)
                        Text(envDetector.isLiveContainer ? String(localized: "LiveContainer 沙盒") : String(localized: "原生側載"))
                            .fontWeight(.medium)
                            .foregroundColor(envDetector.isLiveContainer ? .orange : .green)
                    }
                    .font(.subheadline)
                }

                // Live Activities (ActivityKit)
                HStack {
                    Label {
                        Text("即時動態 (ActivityKit)")
                    } icon: {
                        Image(systemName: "waveform")
                            .foregroundColor(.pink)
                    }
                    Spacer()
                    HStack(spacing: 5) {
                        Image(systemName: envDetector.areLiveActivitiesAvailable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundColor(envDetector.areLiveActivitiesAvailable ? .green : .orange)
                        Text(liveActivityStatusText)
                            .fontWeight(.medium)
                            .foregroundColor(envDetector.areLiveActivitiesAvailable ? .green : .orange)
                    }
                    .font(.subheadline)
                }

                // Picture-in-Picture
                HStack {
                    Label {
                        Text("子母畫面 (PiP)")
                    } icon: {
                        Image(systemName: "pip")
                            .foregroundColor(.pink)
                    }
                    Spacer()
                    HStack(spacing: 5) {
                        Image(systemName: pipEngine.isPiPPossible ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundColor(pipEngine.isPiPPossible ? .green : .red)
                        Text(pipEngine.isPiPPossible ? String(localized: "支援") : String(localized: "不支援"))
                            .fontWeight(.medium)
                            .foregroundColor(pipEngine.isPiPPossible ? .green : .red)
                    }
                    .font(.subheadline)
                }

                // Background Keep-Alive Status
                HStack {
                    Label {
                        Text("背景保活狀態")
                    } icon: {
                        Image(systemName: "bolt.shield.fill")
                            .foregroundColor(.pink)
                    }
                    Spacer()
                    HStack(spacing: 5) {
                        Image(systemName: keepAlive.isRunning ? "checkmark.circle.fill" : "pause.circle.fill")
                            .foregroundColor(keepAlive.isRunning ? .green : .secondary)
                        Text(keepAlive.isRunning ? String(localized: "運作中") : String(localized: "已暫停"))
                            .fontWeight(.medium)
                            .foregroundColor(keepAlive.isRunning ? .green : .secondary)
                    }
                    .font(.subheadline)
                }
            } footer: {
                if envDetector.isLiveContainer {
                    Text("若處於 LiveContainer 環境中，iOS 系統可能限制 WidgetKit / ActivityKit 擴展程序的註冊。")
                } else if !envDetector.hasWidgetExtension {
                    Text("未偵測到 Widget Extension，側載安裝時可能已略過 App Extensions，請改用子母畫面 (PiP) 或保留 Extension 後重裝。")
                }
            }
        }
        .navigationTitle("系統診斷")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var liveActivityStatusText: String {
        if envDetector.areLiveActivitiesAvailable {
            return String(localized: "支援")
        }
        if !envDetector.isLiveContainer && !envDetector.hasWidgetExtension {
            return String(localized: "缺少 Extension")
        }
        return String(localized: "不支援")
    }
}
