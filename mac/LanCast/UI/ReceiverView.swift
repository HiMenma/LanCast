import SwiftUI

struct ReceiverView: View {
    @EnvironmentObject private var model: AppModel
    let theme: Theme

    private var titleText: String {
        switch model.receiverState {
        case .receiving(let name, _): return String(format: String(localized: "Receiving screen from %@"), name)
        case .pairing: return String(localized: "Pairing Request Received")
        case .failed(let msg): return String(format: String(localized: "Listening Failed: %@"), msg)
        default: return String(localized: "Waiting for Cast")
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
                    Text(String(format: String(localized: "Local IP: %@ (click to copy)"), model.localIPv4Addresses().joined(separator: "  /  ")))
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
                Text(String(format: String(localized: "%.1f FPS · %.1f Mbps · Decode %.1f ms · %d×%d · %@ · %@"),
                            s.fps, s.rxMbps, s.decodeMsAvg, s.srcW, s.srcH, s.codec.uppercased(),
                            s.hwAccel ? String(localized: "Hardware Decode") : String(localized: "Software Decode")))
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
                    GlassButtonLabel(title: String(format: String(localized: "Receiver Display: %@"), receiverDisplayName), theme: theme)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                Spacer(minLength: 0)
            }
            ToggleRow(symbol: "checkmark.shield.fill", title: String(localized: "Allow Paired Devices to Connect Automatically"),
                      subtitle: String(localized: "Paired devices cast directly without a pairing code"), isOn: Binding(get: { model.autoAcceptPaired }, set: { model.autoAcceptPaired = $0 }), theme: theme)
                .padding(.horizontal, -10)
            HStack(spacing: 12) {
                GlassButton(title: String(localized: "Enter Fullscreen Waiting Mode"), theme: theme, prominent: true) {
                    if model.macReceiverIsRunning { model.enterFullscreenWaiting() } else { model.startReceiving(); model.enterFullscreenWaiting() }
                }
                if case .receiving = model.receiverState {
                    GlassButton(title: String(localized: "Disconnect Cast"), theme: theme, destructive: true) { model.receiverDisconnect() }
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 4)
            Text("Macs on the same LAN can enter this IP under Cast Screen; on Windows, run receiver.exe.")
                .font(Fonts.caption)
                .foregroundStyle(theme.textTertiary)
                .lineLimit(2)
        }
    }

    private var receiverDisplayName: String {
        model.displays.first { $0.id == model.receiverScreenID }?.name ?? model.displays.first?.name ?? String(localized: "Main Display")
    }

    private func pairingBlock(deviceName: String, pin: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(format: String(localized: "Pairing request from %@"), deviceName))
                .font(Fonts.row)
                .foregroundStyle(theme.textPrimary)
            Text(spacedPIN(pin))
                .font(.system(size: 25, weight: .bold, design: .monospaced))
                .foregroundStyle(theme.accent)
                .lineLimit(1)
            Text(String(format: String(localized: "Enter the 6-digit pairing code above on the sender · %ds remaining"), model.pairingSecondsLeft))
                .font(Fonts.caption)
                .foregroundStyle(theme.textSecondary)
            HStack(spacing: 12) {
                GlassButton(title: String(localized: "Decline"), theme: theme, destructive: true) { model.rejectPairing() }
                GlassButton(title: String(localized: "Accept & Cast"), theme: theme, prominent: true) { model.confirmPairing() }
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 6)
    }

    private func spacedPIN(_ pin: String) -> String {
        pin.map { String($0) }.joined(separator: " ")
    }
}
