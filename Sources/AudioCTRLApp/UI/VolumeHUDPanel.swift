import AppKit
import AudioCTRLCore
import Observation
import SwiftUI

/// 音量 HUD の表示状態を保持する Observable モデル。
@MainActor
@Observable
private final class VolumeHUDState {
    var target: VolumeTarget = .master
    var volume: Double = 0.7
    var isMuted: Bool = false
}

/// 音量キー等の操作時に画面下部中央へ Liquid Glass カプセルを表示するコントローラ。
@MainActor
public final class VolumeHUDController {
    private let state = VolumeHUDState()
    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?

    private let panelSize = NSSize(width: 320, height: 70)

    /// フローティング HUD コントローラを初期化する（パネル生成は初回表示時まで遅延）。
    public init() {}

    /// 必要時にのみ `NSPanel` と `NSHostingView` を生成して返す。
    private func ensurePanel() -> NSPanel {
        if let existing = panel {
            return existing
        }
        let contentRect = NSRect(origin: .zero, size: panelSize)
        let created = NSPanel(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        created.level = .floating
        created.ignoresMouseEvents = true
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.hidesOnDeactivate = false
        created.collectionBehavior = [
            .canJoinAllSpaces,
            .stationary,
            .ignoresCycle,
            .fullScreenAuxiliary,
        ]

        let hostingView = NSHostingView(rootView: VolumeHUDView(state: state))
        hostingView.frame = contentRect
        hostingView.autoresizingMask = [.width, .height]
        created.contentView = hostingView

        self.panel = created
        return created
    }

    /// 指定されたターゲットと音量で HUD を 1.4 秒表示し、その後滑らかにフェードアウトする。
    public func show(target: VolumeTarget, volume: Double, isMuted: Bool) {
        dismissTask?.cancel()

        state.target = target
        state.volume = min(max(volume, 0.0), 1.0)
        state.isMuted = isMuted

        let activePanel = ensurePanel()
        positionAtBottomCenter(panel: activePanel)

        if !activePanel.isVisible {
            activePanel.alphaValue = 0.0
            activePanel.orderFrontRegardless()
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            activePanel.animator().alphaValue = 1.0
        }

        dismissTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(1.4))
            } catch {
                return
            }
            guard let self, !Task.isCancelled, let currentPanel = self.panel else { return }

            await NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                currentPanel.animator().alphaValue = 0.0
            }

            guard !Task.isCancelled else { return }
            currentPanel.orderOut(nil)
        }
    }

    /// 表示中の HUD を即座に非表示にする。
    public func hide() {
        dismissTask?.cancel()
        dismissTask = nil
        panel?.orderOut(nil)
    }

    private func positionAtBottomCenter(panel: NSPanel) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let originX = visibleFrame.midX - (panelSize.width / 2.0)
        let originY = visibleFrame.minY + 48.0
        panel.setFrame(NSRect(origin: NSPoint(x: originX, y: originY), size: panelSize), display: true)
    }
}

/// Liquid Glass カプセルを用いた音量 HUD の SwiftUI ビュー。
private struct VolumeHUDView: View {
    let state: VolumeHUDState
    private let segmentCount = 32

    var body: some View {
        GlassEffectContainer {
            HStack(spacing: 14) {
                Image(systemName: iconName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(badgeForegroundColor)
                    .frame(width: 36, height: 36)
                    .background(
                        badgeBackgroundColor,
                        in: Circle()
                    )

                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(targetTitle)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.9))
                        Spacer()
                        Text(state.isMuted ? "Muted" : "\(Int((state.volume * 100.0).rounded()))%")
                            .font(.system(size: 15, weight: .bold).monospacedDigit())
                            .foregroundStyle(state.isMuted ? Color.red : Color.white)
                    }

                    HStack(spacing: 2) {
                        let rawProgress = state.isMuted ? 0.0 : state.volume * Double(segmentCount)
                        ForEach(0..<segmentCount, id: \.self) { index in
                            let fillRatio = min(max(rawProgress - Double(index), 0.0), 1.0)
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                        .fill(state.isMuted ? Color.red.opacity(0.35) : Color.white.opacity(0.18))
                                    if fillRatio > 0.0 {
                                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                            .fill(Color.white)
                                            .frame(width: geo.size.width * fillRatio)
                                    }
                                }
                            }
                            .frame(height: 9)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(width: 320, height: 70)
            .background(.ultraThinMaterial, in: Capsule())
            .background(Color.black.opacity(0.76), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.25), lineWidth: 1)
            )
        }
    }

    private var badgeForegroundColor: Color {
        if state.isMuted { return .red }
        return .white
    }

    private var badgeBackgroundColor: Color {
        if state.isMuted { return Color.red.opacity(0.24) }
        switch state.target {
        case .leftDisplay: return Color.blue.opacity(0.85)
        case .rightDisplay: return Color.teal.opacity(0.85)
        case .master: return Color.white.opacity(0.18)
        }
    }

    private var targetTitle: String {
        switch state.target {
        case .master:
            return "Master"
        case .leftDisplay:
            return "Left Display"
        case .rightDisplay:
            return "Right Display"
        }
    }

    private var iconName: String {
        if state.isMuted {
            return "speaker.slash.fill"
        }
        switch state.target {
        case .master:
            return "speaker.wave.2.fill"
        case .leftDisplay, .rightDisplay:
            return "display"
        }
    }
}
