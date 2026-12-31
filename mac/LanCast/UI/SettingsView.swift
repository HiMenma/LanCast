import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    let theme: Theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                GlassIconButton(symbol: "chevron.left", theme: theme, help: String(localized: "Back")) {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { model.closeSettings() }
                }
                Text("Settings")
                    .font(Fonts.section)
                    .foregroundStyle(theme.textPrimary)
                Spacer(minLength: 0)
            }
            .padding(.bottom, 12)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    sectionLabel(String(localized: "Appearance"))
                    HStack(spacing: 8) {
                        appearanceButton(title: String(localized: "Dark Tinted"), appearance: PanelAppearance(tone: .dark, style: .tinted))
                        appearanceButton(title: String(localized: "Dark Clear"), appearance: PanelAppearance(tone: .dark, style: .clear))
                        appearanceButton(title: String(localized: "Frosted Light"), appearance: PanelAppearance(tone: .light, style: .tinted))
                        Spacer(minLength: 0)
                    }
                    .padding(.bottom, 6)

                    sectionLabel(String(localized: "Menu Bar"))
                    ToggleRow(symbol: "menubar.rectangle", title: String(localized: "Hide to Menu Bar When Closing Main Window"),
                              subtitle: String(localized: "On by default: stays in the menu bar after closing the window; reopen or quit from the tray"),
                              isOn: Binding(get: { model.closeToTray }, set: { model.closeToTray = $0 }), theme: theme)
                        .padding(.horizontal, -10)

                    sectionLabel(String(localized: "Scaling & Color"))
                    Text("Scaling kernel is fixed to Mitchell-Netravali (B=C=1/3); BT.709 limited range converts to full-range RGB; letterbox bars are pure black.")
                        .font(Fonts.caption)
                        .foregroundStyle(theme.textSecondary)
                        .padding(.bottom, 4)
                    ToggleRow(symbol: "wand.and.stars", title: String(localized: "Extra CAS Sharpening"),
                              subtitle: String(localized: "Off by default to keep blacks, whites and colors most stable (Windows receiver only in v1)"),
                              isOn: Binding(get: { model.casEnabled }, set: { model.casEnabled = $0 }), theme: theme)
                        .padding(.horizontal, -10)
                    ToggleRow(symbol: "bolt.fill", title: String(localized: "Windows Receiver Tearing"),
                              subtitle: String(localized: "Disable vsync to reduce display latency (off by default)"),
                              isOn: Binding(get: { model.tearingEnabled }, set: { model.tearingEnabled = $0 }), theme: theme)
                        .padding(.horizontal, -10)

                    sectionLabel(String(localized: "Decoder Preference (Windows Receiver)"))
                    CapsuleSegmented(options: [("auto", String(localized: "Auto")), ("mf", "MF"), ("ffmpeg", "FFmpeg")],
                                     selection: Binding(get: { model.decoderPref }, set: { model.decoderPref = $0 }), theme: theme)
                        .padding(.bottom, 4)

                    sectionLabel(String(localized: "Mac Receiver Rendering"))
                    CapsuleSegmented(options: [("layer", String(localized: "Native Layer")), ("metal", String(localized: "Metal Upscaling (Later)"))],
                                     selection: Binding(get: { model.rendererPref }, set: { model.rendererPref = $0 }), theme: theme)
                        .padding(.bottom, 4)
                    Text("Currently using AVSampleBufferDisplayLayer (hardware decode direct output, pure black letterbox); Metal Mitchell is planned for a later enhancement.")
                        .font(Fonts.caption)
                        .foregroundStyle(theme.textTertiary)
                        .padding(.bottom, 4)

                    sectionLabel(String(format: String(localized: "Paired Devices (%d)"), model.pairedPeers.count))
                    if model.pairedPeers.isEmpty {
                        Text("No paired devices yet; enter the 6-digit pairing code in the receiver window on first connection to pair.")
                            .font(Fonts.caption)
                            .foregroundStyle(theme.textSecondary)
                    } else {
                        ForEach(model.pairedPeers, id: \.fingerprint) { p in
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.shield.fill")
                                    .font(Fonts.row)
                                    .foregroundStyle(theme.accent)
                                Text(verbatim: "\(p.name) · \(p.platform) · \(p.fingerprint.prefix(10))…")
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
            GlassButtonLabel(title: selected ? String(format: String(localized: "%@ ✓"), title) : title, theme: theme, prominent: selected)
        }
        .buttonStyle(PressScaleStyle())
    }
}
