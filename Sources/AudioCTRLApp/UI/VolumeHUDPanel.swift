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
    private let panel: NSPanel
    private var dismissTask: Task<Void, Never>?

    private let panelSize = NSSize(width: 300, height: 64)

    /// フローティング HUD パネルを初期化する。
    public init() {
        let contentRect = NSRect(origin: .zero, size: panelSize)
        let panel = NSPanel(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .stationary,
            .ignoresCycle,
            .fullScreenAuxiliary,
        ]

        let hostingView = NSHostingView(rootView: VolumeHUDView(state: state))
        hostingView.frame = contentRect
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView

        self.panel = panel
    }

    /// 指定されたターゲットと音量で HUD を 1.4 秒表示し、その後滑らかにフェードアウトする。
    public func show(target: VolumeTarget, volume: Double, isMuted: Bool) {
        dismissTask?.cancel()

        state.target = target
        state.volume = min(max(volume, 0.0), 1.0)
        state.isMuted = isMuted

        positionAtBottomCenter()

        if !panel.isVisible {
            panel.alphaValue = 0.0
            panel.orderFrontRegardless()
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            panel.animator().alphaValue = 1.0
        }

        dismissTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(1.4))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }

            await NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                self.panel.animator().alphaValue = 0.0
            }

            guard !Task.isCancelled else { return }
            self.panel.orderOut(nil)
        }
    }

    /// 表示中の HUD を即座に非表示にする。
    public func hide() {
        dismissTask?.cancel()
        dismissTask = nil
        panel.orderOut(nil)
    }

    private func positionAtBottomCenter() {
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
    private let segmentCount = 16

    var body: some View {
        GlassEffectContainer {
            HStack(spacing: 14) {
                Image(systemName: iconName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(state.isMuted ? Color.red : Color.primary)
                    .frame(width: 34, height: 34)
                    .background(
                        Color.primary.opacity(0.08),
                        in: Circle()
                    )

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(targetTitle)
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Text(state.isMuted ? "Muted" : "\(Int((state.volume * 100.0).rounded()))%")
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(state.isMuted ? Color.red : Color.secondary)
                    }

                    HStack(spacing: 3) {
                        ForEach(0..<segmentCount, id: \.self) { index in
                            let filledCount = state.isMuted ? 0 : Int((state.volume * Double(segmentCount)).rounded())
                            let isFilled = index < filledCount

                            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                .fill(segmentColor(isFilled: isFilled))
                                .frame(height: 6)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(width: 300, height: 64)
            .glassEffect(.regular, in: Capsule())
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

    private func segmentColor(isFilled: Bool) -> Color {
        if state.isMuted {
            return Color.red.opacity(0.35)
        }
        return isFilled ? Color.primary : Color.primary.opacity(0.18)
    }
}
