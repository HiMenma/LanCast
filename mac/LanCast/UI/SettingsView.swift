import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    let theme: Theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                GlassIconButton(symbol: "chevron.left", theme: theme, help: "返回") {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { model.closeSettings() }
                }
                Text("设置")
                    .font(Fonts.section)
                    .foregroundStyle(theme.textPrimary)
                Spacer(minLength: 0)
            }
            .padding(.bottom, 12)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    sectionLabel("外观")
                    HStack(spacing: 8) {
                        appearanceButton(title: "墨镜 Dark Tinted", appearance: PanelAppearance(tone: .dark, style: .tinted))
                        appearanceButton(title: "Dark Clear", appearance: PanelAppearance(tone: .dark, style: .clear))
                        appearanceButton(title: "雾面 Light", appearance: PanelAppearance(tone: .light, style: .tinted))
                        Spacer(minLength: 0)
                    }
                    .padding(.bottom, 6)

                    sectionLabel("菜单栏")
                    ToggleRow(symbol: "menubar.rectangle", title: "关闭主窗口时收进菜单栏",
                              subtitle: "默认开启：关闭窗口后仍在菜单栏常驻，可从托盘重新打开窗口或退出",
                              isOn: Binding(get: { model.closeToTray }, set: { model.closeToTray = $0 }), theme: theme)
                        .padding(.horizontal, -10)

                    sectionLabel("缩放与色彩")
                    Text("缩放核固定 Mitchell-Netravali（B=C=1/3），BT.709 有限范围转全范围 RGB，黑边纯黑。")
                        .font(Fonts.caption)
                        .foregroundStyle(theme.textSecondary)
                        .padding(.bottom, 4)
                    ToggleRow(symbol: "wand.and.stars", title: "额外 CAS 锐化",
                              subtitle: "默认关闭，保持黑白场与色彩最稳（首版仅 Windows 接收端）",
                              isOn: Binding(get: { model.casEnabled }, set: { model.casEnabled = $0 }), theme: theme)
                        .padding(.horizontal, -10)
                    ToggleRow(symbol: "bolt.fill", title: "Windows 接收端 Tearing",
                              subtitle: "关闭垂直同步以降低显示延迟（默认关闭）",
                              isOn: Binding(get: { model.tearingEnabled }, set: { model.tearingEnabled = $0 }), theme: theme)
                        .padding(.horizontal, -10)

                    sectionLabel("解码器偏好（Windows 接收端）")
                    CapsuleSegmented(options: [("auto", "自动"), ("mf", "MF"), ("ffmpeg", "FFmpeg")],
                                     selection: Binding(get: { model.decoderPref }, set: { model.decoderPref = $0 }), theme: theme)
                        .padding(.bottom, 4)

                    sectionLabel("Mac 接收渲染")
                    CapsuleSegmented(options: [("layer", "原生层极速"), ("metal", "Metal 高清缩放（后续）")],
                                     selection: Binding(get: { model.rendererPref }, set: { model.rendererPref = $0 }), theme: theme)
                        .padding(.bottom, 4)
                    Text("当前使用 AVSampleBufferDisplayLayer（硬解直出、黑边纯黑）；Metal Mitchell 列为后续增强。")
                        .font(Fonts.caption)
                        .foregroundStyle(theme.textTertiary)
                        .padding(.bottom, 4)

                    sectionLabel("已配对设备（\(model.pairedPeers.count)）")
                    if model.pairedPeers.isEmpty {
                        Text("暂无已配对设备；首次连接时在接收端窗口输入 6 位配对码即可配对。")
                            .font(Fonts.caption)
                            .foregroundStyle(theme.textSecondary)
                    } else {
                        ForEach(model.pairedPeers, id: \.fingerprint) { p in
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.shield.fill")
                                    .font(Fonts.row)
                                    .foregroundStyle(theme.accent)
                                Text("\(p.name) · \(p.platform) · \(p.fingerprint.prefix(10))…")
                                    .font(Fonts.caption)
                                    .foregroundStyle(theme.textPrimary.opacity(0.88))
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .frame(height: 28)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, PanelMetrics.hPadding)
        .padding(.top, 2)
        .padding(.bottom, PanelMetrics.bottomPadding)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(Fonts.caption)
            .foregroundStyle(theme.textSecondary)
            .padding(.top, 5)
            .padding(.bottom, 3)
    }

    private func appearanceButton(title: String, appearance: PanelAppearance) -> some View {
        let selected = model.appearance.tone == appearance.tone && model.appearance.style == appearance.style
        return Button {
            model.appearance = appearance
        } label: {
            GlassButtonLabel(title: selected ? "\(title) ✓" : title, theme: theme, prominent: selected)
        }
        .buttonStyle(PressScaleStyle())
    }
}
