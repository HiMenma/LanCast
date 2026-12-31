import SwiftUI
import AppKit

struct MainView: View {
    @EnvironmentObject private var model: AppModel
    @Namespace private var glassNamespace

    private var theme: Theme { Theme(appearance: model.appearance) }

    var body: some View {
        Group {
            if #available(macOS 26.0, *) {
                glassRoot
            } else {
                legacyRoot
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ClearWindowBackground())
    }

    @available(macOS 26.0, *)
    private var glassRoot: some View {
        ZStack(alignment: .topLeading) {
            Squircle(radius: PanelMetrics.cornerRadius).fill(theme.panelGradient)
            content
            toastOverlay
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glassEffect(.regular, in: Squircle(radius: PanelMetrics.cornerRadius))
        .glassEffectID("slab", in: glassNamespace)
        .clipShape(Squircle(radius: PanelMetrics.cornerRadius))
        .overlay(
            Squircle(radius: PanelMetrics.cornerRadius)
                .stroke(LinearGradient(colors: [Color.white.opacity(theme.isDark ? 0.22 : 0.55), Color.white.opacity(0.04)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8)
        )
    }

    private var legacyRoot: some View {
        ZStack(alignment: .topLeading) {
            VisualEffectView(material: .hudWindow, blendingMode: .behindWindow)
            Squircle(radius: PanelMetrics.cornerRadius).fill(theme.panelGradient)
            content
            toastOverlay
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipShape(Squircle(radius: PanelMetrics.cornerRadius))
        .overlay(
            Squircle(radius: PanelMetrics.cornerRadius)
                .stroke(LinearGradient(colors: [Color.white.opacity(0.26), Color.white.opacity(0.04)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8)
        )
        .shadow(color: theme.panelShadow, radius: 28, y: 12)
    }

    private var content: some View {
        VStack(spacing: 0) {
            header
            Group {
                switch model.route {
                case .sender: SenderView(theme: theme)
                case .receiver: ReceiverView(theme: theme)
                case .settings: SettingsView(theme: theme)
                }
            }
            .id(model.route)
            .transition(.asymmetric(insertion: .opacity.combined(with: .scale(scale: 0.985, anchor: .top)), removal: .opacity))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .overlay { pinPromptOverlay }
    }

    private var header: some View {
        HStack(spacing: 12) {
            // Leading inset leaves room for the window traffic lights (red at ~20pt).
            Spacer().frame(width: 44)
            Text(verbatim: "LanCast")
                .font(Fonts.title)
                .foregroundStyle(theme.textPrimary)
            HStack(spacing: 6) {
                StatusDot(color: statusColor)
                Text(statusText)
                    .font(Fonts.caption)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            CapsuleSegmented(options: [(Role.send, String(localized: "Cast Screen")), (Role.receive, String(localized: "Receive Cast"))],
                             selection: Binding(get: { model.role }, set: { model.setRole($0) }), theme: theme)
            GlassIconButton(symbol: "gearshape.fill", theme: theme, help: String(localized: "Settings")) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    if model.route == .settings { model.closeSettings() } else { model.openSettings() }
                }
            }
            Spacer().frame(width: 0)
        }
        .padding(.leading, 14)
        .padding(.trailing, PanelMetrics.hPadding)
        .frame(height: PanelMetrics.headerHeight)
        .padding(.top, PanelMetrics.topPadding)
    }

    private var statusText: String {
        switch model.role {
        case .send:
            switch model.senderState {
            case .idle: return String(localized: "Not Connected")
            case .connecting: return String(localized: "Connecting")
            case .needsPIN: return String(localized: "Waiting for Pairing Code")
            case .connected(let codec, _): return String(format: String(localized: "Casting · %@"), codec.uppercased())
            case .failed: return String(localized: "Connection Failed")
            case .closed: return String(localized: "Not Connected")
            }
        case .receive:
            switch model.receiverState {
            case .idle: return String(localized: "Not Listening")
            case .listening: return String(localized: "Listening")
            case .pairing: return String(localized: "Waiting for Pairing Confirmation")
            case .receiving(let name, let codec): return String(format: String(localized: "Receiving · %@ · %@"), name, codec.uppercased())
            case .ended: return String(localized: "Ended")
            case .failed: return String(localized: "Listening Failed")
            }
        }
    }

    private var statusColor: Color {
        switch model.role {
        case .send:
            switch model.senderState {
            case .connected: return theme.accent
            case .connecting, .needsPIN: return theme.accent
            case .failed: return theme.danger
            default: return theme.textTertiary
            }
        case .receive:
            switch model.receiverState {
            case .listening, .pairing, .receiving: return theme.accent
            case .failed: return theme.danger
            default: return theme.textTertiary
            }
        }
    }

    @ViewBuilder
    private var toastOverlay: some View {
        if let toast = model.toast {
            ToastView(text: toast, theme: theme)
                .padding(.horizontal, 22)
                .padding(.bottom, 18)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(20)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var pinPromptOverlay: some View {
        if model.pinPromptVisible {
            ZStack {
                Color.black.opacity(0.28).ignoresSafeArea()
                VStack(spacing: 14) {
                    Text("Enter Pairing Code")
                        .font(Fonts.section)
                        .foregroundStyle(theme.textPrimary)
                    Text(String(format: String(localized: "6-digit pairing code from %@"), model.pinPromptDevice))
                        .font(Fonts.caption)
                        .foregroundStyle(theme.textSecondary)
                    GlassTextField(placeholder: String(localized: "6 digits"), text: Binding(get: { model.pinEntry }, set: { model.pinEntry = $0 }), theme: theme, width: 180)
                        .onSubmit { model.submitPIN() }
                    HStack(spacing: 12) {
                        GlassButton(title: String(localized: "Cancel"), theme: theme, destructive: true) { model.cancelPIN() }
                        GlassButton(title: String(localized: "Confirm Pairing"), theme: theme, prominent: true) { model.submitPIN() }
                    }
                }
                .padding(26)
                .background(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(theme.toastBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(Color.white.opacity(theme.isDark ? 0.14 : 0.3), lineWidth: 0.8)
                )
                .shadow(color: theme.panelShadow, radius: 24, y: 10)
            }
            .transition(.opacity)
            .zIndex(18)
        }
    }
}
