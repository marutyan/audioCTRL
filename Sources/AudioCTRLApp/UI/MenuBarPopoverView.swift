import AppKit
import AudioCTRLCore
import SwiftUI

/// メニューバーから開くメインの Liquid Glass ポップオーバービュー。
public struct MenuBarPopoverView: View {
    @Bindable private var viewModel: AudioCTRLViewModel

    /// ViewModel を受け取ってポップオーバービューを初期化する。
    public init(viewModel: AudioCTRLViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(spacing: 10) {
                headerBar

                if viewModel.isShowingSettings {
                    SettingsView(viewModel: viewModel)
                        .transition(.opacity)
                } else {
                    mainContent
                        .transition(.opacity)
                }
            }
            .padding(12)
        }
        .frame(width: 380)
        .background(
            .regularMaterial,
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
        )
        .animation(.easeInOut(duration: 0.18), value: viewModel.isShowingSettings)
    }

    // MARK: - ヘッダー

    private var headerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "headphones")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(
                        LinearGradient(
                            colors: [Color.accentColor, Color.teal],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )

                Text("audioCTRL")
                    .font(.system(size: 14, weight: .bold))
            }

            Spacer()

            statusBadge

            Button {
                viewModel.isShowingSettings.toggle()
            } label: {
                Image(systemName: viewModel.isShowingSettings ? "xmark" : "gearshape")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
                    .glassEffect(.regular, in: Circle())
            }
            .buttonStyle(.plain)
            .help(viewModel.isShowingSettings ? "Back to Main" : "Settings")
        }
    }

    private var statusBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(viewModel.isBypassed ? Color.orange : Color.green)
                .frame(width: 7, height: 7)
            Text(viewModel.isBypassed ? "Bypassed" : "Active")
                .font(.system(size: 11, weight: .semibold))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: Capsule())
    }

    // MARK: - メインコンテンツ

    private var mainContent: some View {
        VStack(spacing: 10) {
            if !viewModel.accessibilityGranted {
                accessibilityPromptBanner
            }

            if viewModel.isBypassed {
                bypassBanner
            }

            VStack(spacing: 10) {
                modeSegmentedControl

                HStack(spacing: 8) {
                    DisplaySpeakerCard(
                        side: .left,
                        title: "Left",
                        deviceName: viewModel.deviceDisplayName(for: .left),
                        volume: Binding(
                            get: { viewModel.settings.leftVolume },
                            set: { viewModel.setVolume($0, for: .left) }
                        ),
                        isMuted: viewModel.settings.leftMuted,
                        meterLevel: viewModel.leftMeterLevel,
                        isActiveOutput: viewModel.activeOutputSide == .left,
                        onSelectSide: { viewModel.setActiveDisplaySide(.left) },
                        onToggleMute: { viewModel.toggleMute(for: .left) }
                    )

                    DisplaySpeakerCard(
                        side: .right,
                        title: "Right",
                        deviceName: viewModel.deviceDisplayName(for: .right),
                        volume: Binding(
                            get: { viewModel.settings.rightVolume },
                            set: { viewModel.setVolume($0, for: .right) }
                        ),
                        isMuted: viewModel.settings.rightMuted,
                        meterLevel: viewModel.rightMeterLevel,
                        isActiveOutput: viewModel.activeOutputSide == .right,
                        onSelectSide: { viewModel.setActiveDisplaySide(.right) },
                        onToggleMute: { viewModel.toggleMute(for: .right) }
                    )
                }
                .fixedSize(horizontal: false, vertical: true)

                masterVolumeCard
                    .opacity(viewModel.isBypassed ? 0.45 : 1.0)
                    .disabled(viewModel.isBypassed)

                appRoutingSection
                    .opacity(viewModel.isBypassed ? 0.45 : 1.0)
                    .disabled(viewModel.isBypassed)
            }

            footerBar
        }
    }

    private var bypassBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.orange)

            Text(
                viewModel.bypassReason
                    ?? "Audio control is bypassed. Audio passes directly through macOS default output."
            )
            .font(.system(size: 11))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)

            Button("Retry") {
                viewModel.onRefreshDevicesRequested?()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
            .tint(.orange)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }

    private var accessibilityPromptBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "keyboard")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.accentColor)

            Text("Allow Accessibility for keyboard volume keys.")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button {
                viewModel.onRequestAccessibilityPermission?()
            } label: {
                Text("Allow")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.accentColor, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1)
        )
    }

    private var modeSegmentedControl: some View {
        HStack(spacing: 4) {
            modeSegmentButton(
                title: "Manual",
                systemImage: "hand.tap.fill",
                mode: .stereo
            )
            modeSegmentButton(
                title: "Follow",
                systemImage: "rectangle.split.2x1.fill",
                mode: .windowFollow
            )
        }
        .padding(3)
        .background(Color.primary.opacity(0.08), in: Capsule())
    }

    private func modeSegmentButton(
        title: String,
        systemImage: String,
        mode: OperationMode
    ) -> some View {
        let isSelected = viewModel.settings.mode == mode
        return Button {
            viewModel.setMode(mode)
        } label: {
            Label(title, systemImage: systemImage)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Color.white : Color.primary.opacity(0.8))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(
                    isSelected ? Color.blue : Color.clear,
                    in: Capsule()
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var masterVolumeCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Master")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(viewModel.activeOutputSide == .left ? "Output: Left" : "Output: Right")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                MuteIconButton(
                    isMuted: viewModel.settings.masterMuted,
                    helpText: "Mute Master",
                    action: { viewModel.toggleMasterMute() }
                )

                Slider(
                    value: Binding(
                        get: { viewModel.settings.masterVolume },
                        set: { viewModel.setMasterVolume($0) }
                    ),
                    in: 0...1
                )
                .tint(Color(red: 0.0, green: 0.48, blue: 1.0))

                Text(percentageText(viewModel.settings.masterMuted ? 0 : viewModel.settings.masterVolume))
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 36, alignment: .trailing)
            }
        }
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 音声出力中アプリ一覧

    private var appRoutingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Active Apps")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Volume")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 2)

            if viewModel.activeApps.isEmpty {
                emptyAppsView
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(viewModel.activeApps) { app in
                            ActiveAppRow(
                                app: app,
                                onSelectOverride: { override in
                                    viewModel.setAppOverride(override, for: app.id)
                                },
                                onChangeVolume: { volume in
                                    viewModel.setAppVolume(volume, for: app.id)
                                },
                                onToggleMute: {
                                    viewModel.toggleAppMute(for: app.id)
                                }
                            )
                        }
                    }
                }
                .frame(maxHeight: 150)
            }
        }
    }

    private var emptyAppsView: some View {
        HStack(spacing: 8) {
            Image(systemName: "speaker.slash")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Text("No active audio apps")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - フッター

    private var footerBar: some View {
        HStack {
            Button {
                viewModel.isShowingSettings = true
            } label: {
                Text("Settings")
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .contentShape(Capsule())
                    .glassEffect(.regular, in: Capsule())
            }
            .buttonStyle(.plain)

            Spacer()

            Button(role: .destructive) {
                viewModel.onQuitRequested?()
            } label: {
                Text("Quit")
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .contentShape(Capsule())
                    .glassEffect(.regular, in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }
}

// MARK: - サブコンポーネント

/// 左右ディスプレイ単位の音量・メーター・ミュートを表示するカード。
private struct DisplaySpeakerCard: View {
    let side: DisplaySide
    let title: String
    let deviceName: String
    @Binding var volume: Double
    let isMuted: Bool
    let meterLevel: Float
    let isActiveOutput: Bool
    let onSelectSide: () -> Void
    let onToggleMute: () -> Void
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                let badgeColor: Color = side == .left ? .blue : .teal
                Text(side == .left ? "L" : "R")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(
                        isActiveOutput ? badgeColor : badgeColor.opacity(0.68),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                    Text(deviceName)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                MuteIconButton(
                    isMuted: isMuted,
                    helpText: side == .left ? "Mute Left" : "Mute Right",
                    action: onToggleMute
                )
            }

            if isActiveOutput {
                Text("Active")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.blue)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.blue.opacity(0.16), in: Capsule())
            }

            LevelMeterBar(level: isMuted ? 0 : meterLevel)

            HStack(spacing: 6) {
                Slider(value: $volume, in: 0...1)
                    .tint(Color(red: 0.0, green: 0.48, blue: 1.0))

                Text(percentageText(isMuted ? 0 : volume))
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 32, alignment: .trailing)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture {
            onSelectSide()
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityAddTraits(.isButton)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    isActiveOutput
                        ? Color.blue.opacity(0.85)
                        : (isHovered ? Color.primary.opacity(0.25) : Color.clear),
                    lineWidth: 1.5
                )
        )
    }
}

/// 8 セグメントで構成される出力レベルメーター。
private struct LevelMeterBar: View {
    let level: Float
    private let segmentCount = 8

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<segmentCount, id: \.self) { index in
                let threshold = Float(index + 1) / Float(segmentCount)
                let isLit = level >= threshold - 0.05
                let isPeak = index >= segmentCount - 2

                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(segmentColor(isLit: isLit, isPeak: isPeak))
                    .frame(height: 4)
            }
        }
    }

    private func segmentColor(isLit: Bool, isPeak: Bool) -> Color {
        guard isLit else {
            return Color.primary.opacity(0.14)
        }
        return isPeak ? Color.orange : Color.green
    }
}

/// アプリケーションごとのルーティング設定と個別音量を表示する行。
private struct ActiveAppRow: View {
    let app: ActiveAppItem
    let onSelectOverride: (AppRoutingOverride) -> Void
    let onChangeVolume: (Double) -> Void
    let onToggleMute: () -> Void

    private var hasMediaInfo: Bool {
        app.artwork != nil || app.mediaTitle != nil
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if hasMediaInfo {
                    nowPlayingThumbnailView

                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.mediaTitle ?? app.name)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Text(app.mediaSubtitle ?? app.name)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                } else {
                    appIconView(size: 24, cornerRadius: 6)

                    Text(app.name)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Circle()
                        .fill(app.isPlaying ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 6, height: 6)
                    Text(app.isPlaying ? "Playing" : "Idle")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(app.isPlaying ? Color.primary : Color.secondary)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    (app.isPlaying ? Color.green : Color.secondary).opacity(0.14),
                    in: Capsule()
                )
            }

            HStack(spacing: 8) {
                MuteIconButton(
                    isMuted: app.isMuted,
                    helpText: "Mute \(app.name)",
                    action: onToggleMute
                )

                Slider(
                    value: Binding(
                        get: { app.volume },
                        set: { onChangeVolume($0) }
                    ),
                    in: 0...1
                )
                .tint(Color(red: 0.0, green: 0.48, blue: 1.0))

                Text(percentageText(app.isMuted ? 0 : app.volume))
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 32, alignment: .trailing)
            }
        }
        .padding(10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// 16:9 アスペクト比の Now Playing サムネイルと右下アプリアイコンオーバーレイを構築する。
    @ViewBuilder
    private var nowPlayingThumbnailView: some View {
        ZStack(alignment: .bottomTrailing) {
            if let artwork = app.artwork {
                Image(nsImage: artwork)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 46, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                appIconView(size: 13, cornerRadius: 3)
                    .overlay(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.25), lineWidth: 0.5)
                    )
                    .padding(2)
            } else {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.08))
                    .frame(width: 46, height: 26)
                    .overlay {
                        appIconView(size: 18, cornerRadius: 4)
                    }
            }
        }
        .frame(width: 46, height: 26)
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
        )
    }

    /// 指定サイズでアプリアイコン（未取得時は頭文字バッジ）を表示する。
    @ViewBuilder
    private func appIconView(size: CGFloat, cornerRadius: CGFloat) -> some View {
        if let icon = app.icon {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            Text(String(app.name.prefix(1)).uppercased())
                .font(.system(size: max(8, size * 0.46), weight: .bold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(
                    Color.accentColor.opacity(0.8),
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
        }
    }
}

/// ミュート切替用の小型アイコンボタン。
private struct MuteIconButton: View {
    let isMuted: Bool
    let helpText: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isMuted ? Color.red : Color.primary)
                .frame(width: 24, height: 24)
                .background(
                    isMuted ? Color.red.opacity(0.16) : Color.primary.opacity(0.08),
                    in: Circle()
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(helpText)
    }
}

/// 0.0〜1.0 の音量をパーセント表記へ変換する。
private func percentageText(_ value: Double) -> String {
    let clamped = min(max(value, 0.0), 1.0)
    return "\(Int((clamped * 100.0).rounded()))%"
}
