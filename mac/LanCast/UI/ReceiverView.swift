import SwiftUI

struct ReceiverView: View {
    @EnvironmentObject private var model: AppModel
    let theme: Theme

    private var titleText: String {
        switch model.receiverState {
        case .receiving(let name, _): return "正在接收来自 \(name) 的画面"
        case .pairing: return "收到配对请求"
        case .failed(let msg): return "监听失败：\(msg)"
        default: return "正在等待投屏"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(titleText)
                .font(Fonts.section)
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            Button {
                model.copyLocalIPs()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "network")
                        .font(Fonts.caption)
                        .foregroundStyle(theme.textSecondary)
                    Text("本机 IP：\(model.localIPv4Addresses().joined(separator: "  /  "))（点击复制）")
                        .font(Fonts.caption)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 6)

            if case .pairing(let deviceName, let pin, _) = model.receiverState {
                pairingBlock(deviceName: deviceName, pin: pin)
                    .padding(.top, 10)
            } else {
                listeningBlock
                    .padding(.top, 10)
            }

            Spacer(minLength: 8)

            if case .receiving = model.receiverState {
                let s = model.receiverStats
                Text(String(format: "%.1f FPS · %.1f Mbps · 解码 %.1f ms · %d×%d · %@ · %@",
                            s.fps, s.rxMbps, s.decodeMsAvg, s.srcW, s.srcH, s.codec.uppercased(),
                            s.hwAccel ? "硬件解码" : "软件解码"))
                    .font(Fonts.caption)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                    .padding(.bottom, 10)
            }
        }
        .padding(.horizontal, PanelMetrics.hPadding)
        .padding(.top, 8)
        .padding(.bottom, PanelMetrics.bottomPadding)
    }

    private var listeningBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Menu {
                    ForEach(model.displays) { d in
                        Button(d.title) { model.receiverScreenID = d.id }
                    }
                } label: {
                    GlassButtonLabel(title: "接收显示器：\(receiverDisplayName)", theme: theme)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                Spacer(minLength: 0)
            }
            ToggleRow(symbol: "checkmark.shield.fill", title: "允许已配对设备自动连接",
                      subtitle: "已配对设备免配对码直接投屏", isOn: Binding(get: { model.autoAcceptPaired }, set: { model.autoAcceptPaired = $0 }), theme: theme)
                .padding(.horizontal, -10)
            HStack(spacing: 12) {
                GlassButton(title: "立即进入全屏等待", theme: theme, prominent: true) {
                    if model.macReceiverIsRunning { model.enterFullscreenWaiting() } else { model.startReceiving(); model.enterFullscreenWaiting() }
                }
                if case .receiving = model.receiverState {
                    GlassButton(title: "断开本次投屏", theme: theme, destructive: true) { model.receiverDisconnect() }
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 4)
            Text("同一局域网内的 Mac 可在「投出屏幕」中手动输入本机 IP；Windows 接收端请运行 receiver.exe。")
                .font(Fonts.caption)
                .foregroundStyle(theme.textTertiary)
                .lineLimit(2)
        }
    }

    private var receiverDisplayName: String {
        model.displays.first { $0.id == model.receiverScreenID }?.name ?? model.displays.first?.name ?? "主显示器"
    }

    private func pairingBlock(deviceName: String, pin: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("来自 \(deviceName) 的配对请求")
                .font(Fonts.row)
                .foregroundStyle(theme.textPrimary)
            Text(spacedPIN(pin))
                .font(.system(size: 25, weight: .bold, design: .monospaced))
                .foregroundStyle(theme.accent)
                .lineLimit(1)
            Text("请在发送端输入以上 6 位配对码 · 剩余 \(model.pairingSecondsLeft)s")
                .font(Fonts.caption)
                .foregroundStyle(theme.textSecondary)
            HStack(spacing: 12) {
                GlassButton(title: "拒绝", theme: theme, destructive: true) { model.rejectPairing() }
                GlassButton(title: "同意并投屏", theme: theme, prominent: true) { model.confirmPairing() }
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 6)
    }

    private func spacedPIN(_ pin: String) -> String {
        pin.map { String($0) }.joined(separator: " ")
    }
}
