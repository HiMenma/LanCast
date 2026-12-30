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
            Text("LanCast")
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
            CapsuleSegmented(options: [(Role.send, "投出屏幕"), (Role.receive, "接收投屏")],
                             selection: Binding(get: { model.role }, set: { model.setRole($0) }), theme: theme)
            GlassIconButton(symbol: "gearshape.fill", theme: theme, help: "设置") {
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
            case .idle: return "未连接"
            case .connecting: return "连接中"
            case .needsPIN: return "等待配对码"
            case .connected(let codec, _): return "投屏中 · \(codec.uppercased())"
            case .failed: return "连接失败"
            case .closed: return "未连接"
            }
        case .receive:
            switch model.receiverState {
            case .idle: return "未监听"
            case .listening: return "监听中"
            case .pairing: return "等待配对确认"
            case .receiving(let name, let codec): return "接收中 · \(name) · \(codec.uppercased())"
            case .ended: return "已结束"
            case .failed: return "监听失败"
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
                    Text("输入配对码")
                        .font(Fonts.section)
                        .foregroundStyle(theme.textPrimary)
                    Text("来自 \(model.pinPromptDevice) 的 6 位配对码")
                        .font(Fonts.caption)
                        .foregroundStyle(theme.textSecondary)
                    GlassTextField(placeholder: "6 位数字", text: Binding(get: { model.pinEntry }, set: { model.pinEntry = $0 }), theme: theme, width: 180)
                        .onSubmit { model.submitPIN() }
                    HStack(spacing: 12) {
                        GlassButton(title: "取消", theme: theme, destructive: true) { model.cancelPIN() }
                        GlassButton(title: "确认配对", theme: theme, prominent: true) { model.submitPIN() }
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
