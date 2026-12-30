import SwiftUI

struct SenderView: View {
    @EnvironmentObject private var model: AppModel
    let theme: Theme

    private var statsLine: String {
        guard model.isSending else {
            return model.permissionGranted ? "选择设备后开始投屏" : "需要屏幕录制权限才能投出屏幕"
        }
        let s = model.senderStats
        if case .failed(let msg) = model.senderState { return msg }
        if case .needsPIN = model.senderState { return "等待输入接收端显示的 6 位配对码" }
        if s.framesSent == 0 && s.state != "streaming" { return "正在连接 \(model.targetHost)…" }
        return String(format: "%.0f FPS · %.1f Mbps · 编码 %.1f ms · RTT %.1f ms · 管线延迟 P50 %.0f ms",
                      s.txFps, s.txMbps, s.encodeMsAvg, s.rttMs, s.pipelineP50Ms)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 1. Target devices
            Text("目标设备")
                .font(Fonts.caption)
                .foregroundStyle(theme.textSecondary)
                .padding(.bottom, 6)
            deviceList
            HStack(spacing: 8) {
                GlassTextField(placeholder: "输入接收端 IP，如 192.168.2.106",
                               text: Binding(get: { model.manualIP }, set: { model.manualIP = $0 }), theme: theme, width: 300)
                GlassButton(title: "直连", theme: theme) { model.connectManual() }
                Text("广播找不到设备时可手动直连")
                    .font(Fonts.caption)
                    .foregroundStyle(theme.textTertiary)
                    .lineLimit(1)
            }
            .padding(.top, 4)

            // 2. Quality & codec
            Text("画质与编码")
                .font(Fonts.caption)
                .foregroundStyle(theme.textSecondary)
                .padding(.top, 18)
                .padding(.bottom, 6)
            HStack(spacing: 12) {
                CapsuleSegmented(options: QualityTier.allCases.map { ($0, $0.title) },
                                 selection: Binding(get: { model.quality }, set: { model.quality = $0 }), theme: theme)
                CapsuleSegmented(options: [("auto", "自动"), ("hevc", "HEVC"), ("h264", "H.264")],
                                 selection: Binding(get: { model.codecPref }, set: { model.codecPref = $0 }), theme: theme)
                Spacer(minLength: 0)
            }

            // 3. Capture source
            Text("采集源")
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
                GlassButton(title: "系统选择器选屏", theme: theme) {
                    PickerCoordinator.shared.present()
                }
                Button {
                    model.captureMode = (model.captureMode == .testWindow) ? .display : .testWindow
                } label: {
                    GlassButtonLabel(title: model.captureMode == .testWindow ? "测试图案 ✓" : "测试图案",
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
                    Text("未授予屏幕录制权限")
                        .font(Fonts.caption)
                        .foregroundStyle(theme.accent)
                    GlassButton(title: "去授权屏幕录制", theme: theme, prominent: true) {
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
                    Text(model.isSending ? "停止投屏" : "开始投屏")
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
        case .picker: return "系统选择器内容 (\(model.senderStats.host.isEmpty ? "屏幕/窗口" : "已选"))"
        case .testWindow: return "内置测试图案窗口"
        case .display: return model.selectedDisplay?.title ?? "选择显示器"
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
                        Text("正在搜索局域网设备… 也可以手动输入 IP 直连")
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
