import AudioCTRLCore
import SwiftUI

/// ポップオーバー内で切り替えて表示する設定・初回セットアップ画面。
public struct SettingsView: View {
    @Bindable private var viewModel: AudioCTRLViewModel

    /// ViewModel を受け取って設定ビューを初期化する。
    public init(viewModel: AudioCTRLViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Settings")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    viewModel.isShowingSettings = false
                } label: {
                    Text("Done")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: Capsule())
            }

            ScrollView {
                VStack(spacing: 12) {
                    displayAssignmentSection
                    acousticTuningSection
                    generalAndPermissionsSection
                }
            }
            .frame(maxHeight: 460)
        }
    }

    // MARK: - 同一型番ディスプレイの左右割当

    private var displayAssignmentSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Displays")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button {
                    viewModel.onRefreshDevicesRequested?()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: Circle())
                .help("Refresh")
            }

            HStack(spacing: 8) {
                monitorStatusBox(
                    label: "Left",
                    deviceName: viewModel.deviceDisplayName(for: .left),
                    isTesting: viewModel.testingSide == .left
                )
                monitorStatusBox(
                    label: "Right",
                    deviceName: viewModel.deviceDisplayName(for: .right),
                    isTesting: viewModel.testingSide == .right
                )
            }

            VStack(spacing: 8) {
                devicePickerRow(
                    title: "Left Output",
                    selection: Binding(
                        get: { viewModel.settings.leftDeviceUID },
                        set: { viewModel.setDeviceUID($0, for: .left) }
                    )
                )
                devicePickerRow(
                    title: "Right Output",
                    selection: Binding(
                        get: { viewModel.settings.rightDeviceUID },
                        set: { viewModel.setDeviceUID($0, for: .right) }
                    )
                )
            }

            HStack(spacing: 8) {
                Button {
                    viewModel.onTestToneRequested?(.left)
                } label: {
                    Label("Test L", systemImage: "speaker.wave.2")
                        .font(.system(size: 11, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: Capsule())

                Button {
                    viewModel.onTestToneRequested?(.right)
                } label: {
                    Label("Test R", systemImage: "speaker.wave.2")
                        .font(.system(size: 11, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: Capsule())
            }

            Button {
                viewModel.onSwapDisplaysRequested?()
            } label: {
                Label("Swap L / R", systemImage: "arrow.left.arrow.right")
                    .font(.system(size: 11.5, weight: .medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular, in: Capsule())
        }
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func monitorStatusBox(label: String, deviceName: String, isTesting: Bool) -> some View {
        VStack(spacing: 4) {
            Text(label)
                .font(.system(size: 11.5, weight: .bold))
            Text(deviceName)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            if isTesting {
                Text("Playing...")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.accentColor, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .padding(.horizontal, 8)
        .background(
            Color.primary.opacity(0.06),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isTesting ? Color.accentColor : Color.clear, lineWidth: 1.5)
        )
    }

    private func devicePickerRow(title: String, selection: Binding<String?>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer()
            Picker(title, selection: selection) {
                Text("Unassigned").tag(String?.none)
                ForEach(viewModel.availableDevices) { device in
                    Text("\(device.name) (\(device.channelCount)ch)")
                        .tag(Optional(device.id))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: 190)
        }
    }

    // MARK: - 音響チューニング

    private var acousticTuningSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Tuning")
                .font(.system(size: 12, weight: .semibold))

            tuningSliderRow(
                title: "Stereo Width",
                valueText: "\(Int((viewModel.settings.stereoWidth * 100.0).rounded()))%",
                value: Binding(
                    get: { viewModel.settings.stereoWidth },
                    set: { viewModel.setStereoWidth($0) }
                ),
                range: 0...1,
                step: 0.01
            )

            tuningSliderRow(
                title: "Balance",
                valueText: balanceText(viewModel.settings.balance),
                value: Binding(
                    get: { viewModel.settings.balance },
                    set: { viewModel.setBalance($0) }
                ),
                range: -1...1,
                step: 0.02
            )

            tuningSliderRow(
                title: "Left Delay",
                valueText: String(format: "%.1f ms", viewModel.settings.leftDelayMs),
                value: Binding(
                    get: { viewModel.settings.leftDelayMs },
                    set: { viewModel.setDelayMs($0, for: .left) }
                ),
                range: 0...50,
                step: 0.5
            )

            tuningSliderRow(
                title: "Right Delay",
                valueText: String(format: "%.1f ms", viewModel.settings.rightDelayMs),
                value: Binding(
                    get: { viewModel.settings.rightDelayMs },
                    set: { viewModel.setDelayMs($0, for: .right) }
                ),
                range: 0...50,
                step: 0.5
            )
        }
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func tuningSliderRow(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 11.5))
                Spacer()
                Text(valueText)
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: step)
        }
    }

    private func balanceText(_ balance: Double) -> String {
        if abs(balance) < 0.02 {
            return "Center (0)"
        }
        let pct = Int((abs(balance) * 100.0).rounded())
        return balance < 0 ? "L \(pct)%" : "R \(pct)%"
    }

    // MARK: - 一般・プライバシー権限

    private var generalAndPermissionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("General")
                .font(.system(size: 12, weight: .semibold))

            Toggle(
                isOn: Binding(
                    get: { viewModel.settings.routeSystemSounds },
                    set: { viewModel.setRouteSystemSounds($0) }
                )
            ) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Route System Sounds")
                        .font(.system(size: 12))
                    Text("Screenshots, alerts & notifications")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)

            Toggle(
                "Launch at Login",
                isOn: Binding(
                    get: { viewModel.settings.launchAtLogin },
                    set: { viewModel.setLaunchAtLogin($0) }
                )
            )
            .toggleStyle(.switch)
            .font(.system(size: 12))

            Divider()

            permissionRow(
                title: "Audio Capture",
                isGranted: viewModel.audioCaptureGranted,
                onOpenSettings: { viewModel.onOpenAudioCaptureSettings?() }
            )

            permissionRow(
                title: "Accessibility",
                isGranted: viewModel.accessibilityGranted,
                onOpenSettings: { viewModel.onOpenAccessibilitySettings?() }
            )
        }
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func permissionRow(
        title: String,
        isGranted: Bool,
        onOpenSettings: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11.5))
                .lineLimit(1)

            Spacer()

            Text(isGranted ? "Granted" : "Required")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(isGranted ? Color.green : Color.orange)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    (isGranted ? Color.green : Color.orange).opacity(0.16),
                    in: Capsule()
                )

            Button("Open Settings", action: onOpenSettings)
                .font(.system(size: 10.5, weight: .medium))
                .buttonStyle(.plain)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .glassEffect(.regular, in: Capsule())
        }
    }
}
