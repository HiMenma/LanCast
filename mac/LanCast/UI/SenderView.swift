import SwiftUI

struct SenderView: View {
    @EnvironmentObject private var model: AppModel
    let theme: Theme

    private var statsLine: String {
        guard model.isSending else {
            return model.permissionGranted ? String(localized: "Select a device to start casting")
                : String(localized: "Screen Recording permission is required to cast")
        }
        let s = model.senderStats
        if case .failed(let msg) = model.senderState { return msg }
        if case .needsPIN = model.senderState { return String(localized: "Enter the 6-digit pairing code shown on the receiver") }
        if s.framesSent == 0 && s.state != "streaming" { return String(format: String(localized: "Connecting to %@…"), model.targetHost) }
        return String(format: String(localized: "%.0f FPS · %.1f Mbps · Encode %.1f ms · RTT %.1f ms · Pipeline P50 %.0f ms"),
                      s.txFps, s.txMbps, s.encodeMsAvg, s.rttMs, s.pipelineP50Ms)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 1. Target devices
            Text("Target Device")
                .font(Fonts.caption)
                .foregroundStyle(theme.textSecondary)
                .padding(.bottom, 6)
            deviceList
            HStack(spacing: 8) {
                GlassTextField(placeholder: String(localized: "Enter receiver IP, e.g. 192.168.2.106"),
                               text: Binding(get: { model.manualIP }, set: { model.manualIP = $0 }), theme: theme, width: 300)
                GlassButton(title: String(localized: "Connect"), theme: theme) { model.connectManual() }
                Text("Enter the IP manually if discovery finds no device")
                    .font(Fonts.caption)
                    .foregroundStyle(theme.textTertiary)
                    .lineLimit(1)
            }
            .padding(.top, 4)

            // 2. Quality & codec
            Text("Quality & Codec")
                .font(Fonts.caption)
                .foregroundStyle(theme.textSecondary)
                .padding(.top, 18)
                .padding(.bottom, 6)
            HStack(spacing: 12) {
                CapsuleSegmented(options: QualityTier.allCases.map { ($0, $0.title) },
                                 selection: Binding(get: { model.quality }, set: { model.quality = $0 }), theme: theme)
                CapsuleSegmented(options: [("auto", String(localized: "Auto")), ("hevc", "HEVC"), ("h264", "H.264")],
                                 selection: Binding(get: { model.codecPref }, set: { model.codecPref = $0 }), theme: theme)
                Spacer(minLength: 0)
            }

            // 3. Capture source
            Text("Capture Source")
                .font(Fonts.caption)
                .foregroundStyle(theme.textSecondary)
                .padding(.top, 18)
                .padding(.bottom, 6)
            HStack(spacing: 10) {
                Menu {
                    ForEach(model.displays) { d in
                        Button(d.title) { model.selectedDisplayID = d.id; model.captureMode = .display }
                    }
                } label: {
                    GlassButtonLabel(title: captureTitle, theme: theme)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                GlassButton(title: String(localized: "Choose with System Picker"), theme: theme) {
                    PickerCoordinator.shared.present()
                }
                Button {
                    model.captureMode = (model.captureMode == .testWindow) ? .display : .testWindow
                } label: {
                    GlassButtonLabel(title: model.captureMode == .testWindow ? String(localized: "Test Pattern ✓") : String(localized: "Test Pattern"),
                                     theme: theme, prominent: model.captureMode == .testWindow)
                }
                .buttonStyle(PressScaleStyle())
                Spacer(minLength: 0)
            }

            if !model.permissionGranted {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(Fonts.row)
                        .foregroundStyle(theme.accent)
                    Text("Screen Recording Permission Not Granted")
                        .font(Fonts.caption)
                        .foregroundStyle(theme.accent)
                    GlassButton(title: String(localized: "Grant Screen Recording"), theme: theme, prominent: true) {
                        CaptureController.requestScreenRecordingPermission()
                        CaptureController.openScreenRecordingSettings()
                    }
                }
                .padding(.top, 10)
            }

            Spacer(minLength: 8)

            // 4. Bottom action bar
            HStack(spacing: 14) {
                Button {
                    if model.isSending { model.stopSending() } else { model.startSending() }
                } label: {
                    Text(model.isSending ? String(localized: "Stop Casting") : String(localized: "Start Casting"))
                        .font(Fonts.row)
                        .foregroundStyle(model.isSending ? theme.danger : (theme.isDark ? Color(red: 0.12, green: 0.09, blue: 0.05) : Color.white))
                        .frame(width: 170, height: 40)
                        .background {
                            if model.isSending {
                                GlassSurface(shape: Capsule(style: .continuous), interactive: true, fill: theme.controlFill)
                            } else {
                                Capsule(style: .continuous).fill(theme.accent)
                            }
                        }
                }
                .buttonStyle(PressScaleStyle())
                Text(statsLine)
                    .font(Fonts.caption)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, PanelMetrics.hPadding)
        .padding(.top, 8)
        .padding(.bottom, PanelMetrics.bottomPadding)
    }

    private var captureTitle: String {
        switch model.captureMode {
        case .picker:
            let kind = model.senderStats.host.isEmpty ? String(localized: "Screen/Window") : String(localized: "Selected")
            return String(format: String(localized: "System Picker Content (%@)"), kind)
        case .testWindow: return String(localized: "Built-in Test Pattern Window")
        case .display: return model.selectedDisplay?.title ?? String(localized: "Select Display")
        }
    }

    private var deviceList: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 2) {
                if model.devices.isEmpty {
                    HStack(spacing: 9) {
                        Image(systemName: "wifi")
                            .font(Fonts.row)
                            .foregroundStyle(theme.textTertiary)
                            .frame(width: 24, height: 24)
                        Text("Searching for devices on the LAN… or enter an IP to connect manually")
                            .font(Fonts.caption)
                            .foregroundStyle(theme.textSecondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 44)
                }
                ForEach(model.devices) { d in
                    deviceRow(d)
                }
            }
        }
        .frame(maxHeight: 96)
    }

    private func deviceRow(_ d: DiscoveredDevice) -> some View {
        let selected = model.selectedDeviceID == d.id
        return Button {
            model.selectDevice(d)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: d.platform == "windows" ? "display" : "laptopcomputer")
                    .font(Fonts.row)
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(selected ? theme.accent : theme.textPrimary.opacity(0.78))
                    .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(d.name)
                        .font(Fonts.row)
                        .foregroundStyle(theme.textPrimary.opacity(0.92))
                        .lineLimit(1)
                    Text(d.subtitle)
                        .font(Fonts.caption)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(Fonts.row)
                        .symbolRenderingMode(.monochrome)
                        .foregroundStyle(theme.accent)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverRow(theme)
    }
}
