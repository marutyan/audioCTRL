import AudioCTRLCore
import SwiftUI

/// ディスプレイ割当・テスト音・音響チューニング・権限管理を行う設定ビュー（2タブ・スクロール不要）。
public struct SettingsView: View {
    private enum SettingsTab: String, CaseIterable {
        case displays = "Displays"
        case audio = "Audio"
    }

    @Bindable private var viewModel: AudioCTRLViewModel
    @State private var selectedTab: SettingsTab = .displays

    /// ViewModel を受け取って設定ビューを初期化する。
    public init(viewModel: AudioCTRLViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            settingsHeader

            tabBar

            switch selectedTab {
            case .displays:
                displaysAndGeneralTab
            case .audio:
                tuningSection
            }
        }
    }

    // MARK: - ヘッダー & タブ

    private var settingsHeader: some View {
        HStack {
            Text("Settings")
                .font(.system(size: 13, weight: .semibold))
            Spacer()
            Button {
                viewModel.isShowingSettings = false
            } label: {
                Text("Done")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 4)
                    .background(Color.blue, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(SettingsTab.allCases, id: \.self) { tab in
                let isSelected = selectedTab == tab
                Button {
                    selectedTab = tab
                } label: {
                    Text(tab.rawValue)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .white : .primary.opacity(0.72))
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
        }
        .padding(3)
        .background(Color.primary.opacity(0.08), in: Capsule())
    }

    // MARK: - Displays & General タブ

    private var displaysAndGeneralTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            displayAssignmentSection
            generalAndPermissionsSection
        }
    }

    private var displayAssignmentSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Monitor Output")
                    .font(.system(size: 11.5, weight: .semibold))
                Spacer()
                Button {
                    viewModel.onRefreshDevicesRequested?()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }

            devicePickerRow(
                title: "Left (L)",
                badgeColor: .blue,
                selection: Binding(
                    get: { viewModel.settings.leftDeviceUID },
                    set: { viewModel.setDeviceUID($0, for: .left) }
                )
            )

            devicePickerRow(
                title: "Right (R)",
                badgeColor: .teal,
                selection: Binding(
                    get: { viewModel.settings.rightDeviceUID },
                    set: { viewModel.setDeviceUID($0, for: .right) }
                )
            )

            HStack(spacing: 6) {
                testToneButton(side: .left, label: "Test L", color: .blue)
                testToneButton(side: .right, label: "Test R", color: .teal)

                Button {
                    viewModel.onSwapDisplaysRequested?()
                } label: {
                    Label(
                        viewModel.justSwapped ? "Swapped!" : "Swap L ↔ R",
                        systemImage: viewModel.justSwapped ? "checkmark" : "arrow.left.arrow.right"
                    )
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(viewModel.justSwapped ? .white : .primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(
                        viewModel.justSwapped ? Color.green : Color.primary.opacity(0.1),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
            }

            if let error = viewModel.testToneError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
            }
        }
        .padding(10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func testToneButton(side: DisplaySide, label: String, color: Color) -> some View {
        let isTesting = viewModel.testingSide == side
        return Button {
            viewModel.onTestToneRequested?(side)
        } label: {
            Label(
                isTesting ? "Playing..." : label,
                systemImage: isTesting ? "speaker.wave.3.fill" : "speaker.wave.2"
            )
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(isTesting ? .white : color)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(
                isTesting ? color : color.opacity(0.14),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
    }

    private func devicePickerRow(
        title: String,
        badgeColor: Color,
        selection: Binding<String?>
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(badgeColor)
                .frame(width: 52, alignment: .leading)

            Picker(title, selection: selection) {
                Text("Unassigned").tag(String?.none)
                ForEach(viewModel.availableDevices) { device in
                    Text("\(device.name) (\(device.channelCount)ch)")
                        .tag(Optional(device.id))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var generalAndPermissionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(
                isOn: Binding(
                    get: { viewModel.settings.routeSystemSounds },
                    set: { viewModel.setRouteSystemSounds($0) }
                )
            ) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Route System Sounds")
                        .font(.system(size: 11.5, weight: .medium))
                    Text("Screenshots, alerts & notifications")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(HighContrastBlueSwitchStyle())

            Toggle(
                "Launch at Login",
                isOn: Binding(
                    get: { viewModel.settings.launchAtLogin },
                    set: { viewModel.setLaunchAtLogin($0) }
                )
            )
            .toggleStyle(HighContrastBlueSwitchStyle())
            .font(.system(size: 11.5, weight: .medium))

            Divider()

            permissionRow(
                title: "Audio Capture",
                isGranted: viewModel.audioCaptureGranted,
                primaryActionTitle: "Open",
                onPrimaryAction: { viewModel.onOpenAudioCaptureSettings?() }
            )

            permissionRow(
                title: "Accessibility",
                isGranted: viewModel.accessibilityGranted,
                primaryActionTitle: viewModel.accessibilityGranted ? "Open" : "Allow",
                onPrimaryAction: {
                    if viewModel.accessibilityGranted {
                        viewModel.onOpenAccessibilitySettings?()
                    } else {
                        viewModel.onRequestAccessibilityPermission?()
                    }
                }
            )
        }
        .padding(10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func permissionRow(
        title: String,
        isGranted: Bool,
        primaryActionTitle: String,
        onPrimaryAction: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11))
                .lineLimit(1)

            Spacer()

            Text(isGranted ? "Granted" : "Required")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(isGranted ? .green : .orange)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(
                    (isGranted ? Color.green : Color.orange).opacity(0.16),
                    in: Capsule()
                )

            Button {
                onPrimaryAction()
            } label: {
                Text(primaryActionTitle)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isGranted ? Color.secondary : Color.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(
                        isGranted ? Color.primary.opacity(0.1) : Color.blue,
                        in: Capsule()
                    )
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Audio タブ

    private var tuningSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Audio Tuning")
                .font(.system(size: 11.5, weight: .semibold))

            tuningSliderRow(
                title: "Balance (L / R inside monitor)",
                valueText: balanceText(viewModel.settings.balance),
                value: Binding(
                    get: { viewModel.settings.balance },
                    set: { viewModel.setBalance($0) }
                ),
                range: -1...1,
                step: 0.05
            )
        }
        .padding(10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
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
                    .font(.system(size: 11))
                Spacer()
                Text(valueText)
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: step)
                .controlSize(.small)
        }
    }

    private func balanceText(_ balance: Double) -> String {
        if abs(balance) < 0.02 {
            return "Center (0)"
        }
        let pct = Int((abs(balance) * 100.0).rounded())
        return balance < 0 ? "L \(pct)%" : "R \(pct)%"
    }
}

/// 暗い/明るいマテリアル背景上でも視認性が高い鮮やかな青のスイッチスタイル。
private struct HighContrastBlueSwitchStyle: ToggleStyle {
    private static let activeBlue = Color(red: 0.0, green: 0.48, blue: 1.0)

    func makeBody(configuration: Configuration) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                configuration.isOn.toggle()
            }
        } label: {
            HStack {
                configuration.label
                Spacer(minLength: 8)
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(configuration.isOn ? Self.activeBlue : Color.primary.opacity(0.32))
                        .frame(width: 34, height: 20)
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    configuration.isOn ? Self.activeBlue.opacity(0.9) : Color.primary.opacity(0.28),
                                    lineWidth: 0.8
                                )
                        )

                    Circle()
                        .fill(Color.white)
                        .frame(width: 16, height: 16)
                        .shadow(color: Color.black.opacity(0.25), radius: 1.5, x: 0, y: 1)
                        .padding(2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(configuration.isOn ? "On" : "Off")
    }
}
