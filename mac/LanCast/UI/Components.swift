import SwiftUI
import AppKit

struct GlassButtonLabel: View {
    let title: String
    let theme: Theme
    var prominent: Bool = false
    var destructive: Bool = false

    var body: some View {
        Text(title)
            .font(Fonts.row)
            .foregroundStyle(prominent ? theme.accent : (destructive ? theme.danger : theme.textPrimary.opacity(0.86)))
            .lineLimit(1)
            .padding(.horizontal, 18)
            .frame(height: 36)
            .background {
                GlassSurface(shape: Capsule(style: .continuous), interactive: true, fill: theme.controlFill)
            }
    }
}

struct GlassButton: View {
    let title: String
    let theme: Theme
    var prominent: Bool = false
    var destructive: Bool = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            GlassButtonLabel(title: title, theme: theme, prominent: prominent, destructive: destructive)
        }
        .buttonStyle(PressScaleStyle())
    }
}

struct GlassIconButton: View {
    let symbol: String
    let theme: Theme
    var help: String? = nil
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                GlassSurface(shape: Circle(), interactive: true, fill: theme.controlFill)
                Image(systemName: symbol)
                    .font(Fonts.row)
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(theme.textPrimary.opacity(0.86))
            }
            .frame(width: 32, height: 32)
        }
        .buttonStyle(PressScaleStyle(circle: true))
        .help(help ?? "")
    }
}

struct CapsuleSegmented<T: Hashable>: View {
    let options: [(T, String)]
    @Binding var selection: T
    let theme: Theme
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { option in
                let selected = option.0 == selection
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        selection = option.0
                    }
                } label: {
                    Text(option.1)
                        .font(Fonts.row)
                        .foregroundStyle(selected ? (theme.isDark ? Color(red: 0.12, green: 0.09, blue: 0.05) : Color.white) : theme.textPrimary.opacity(0.72))
                        .lineLimit(1)
                        .padding(.horizontal, 14)
                        .frame(height: 30)
                        .background {
                            if selected {
                                Capsule(style: .continuous)
                                    .fill(theme.accent)
                                    .matchedGeometryEffect(id: "seg", in: ns)
                            }
                        }
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background {
            GlassSurface(shape: Capsule(style: .continuous), interactive: true, fill: theme.controlFill)
        }
    }
}

struct ToggleCapsule: View {
    let isOn: Bool
    let theme: Theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule(style: .continuous)
                .fill(isOn ? theme.trackOn : theme.trackOff)
                .frame(width: 42, height: 25)
            ZStack {
                GlassSurface(shape: Circle(), interactive: true, fill: theme.knobOverlay)
                Circle()
                    .fill(LinearGradient(colors: [Color.white.opacity(0.42), Color.white.opacity(0.02)],
                                         startPoint: .top, endPoint: .bottom))
            }
            .frame(width: 21, height: 21)
            .padding(2)
            .shadow(color: Color.black.opacity(theme.isDark ? 0.38 : 0.20), radius: 3, y: 1)
        }
        .frame(width: 42, height: 25)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82), value: isOn)
        .allowsHitTesting(false)
    }
}

struct ToggleRow: View {
    let symbol: String
    let title: String
    var subtitle: String? = nil
    @Binding var isOn: Bool
    let theme: Theme

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: 9) {
                Image(systemName: symbol)
                    .font(Fonts.row)
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(isOn ? theme.accent : theme.textPrimary.opacity(0.78))
                    .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(Fonts.row)
                        .foregroundStyle(theme.textPrimary.opacity(0.92))
                        .lineLimit(1)
                    if let subtitle = subtitle {
                        Text(subtitle)
                            .font(Fonts.caption)
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 2)
                ToggleCapsule(isOn: isOn, theme: theme)
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverRow(theme)
    }
}

struct ToastView: View {
    let text: String
    let theme: Theme
    var body: some View {
        Text(text)
            .font(Fonts.caption)
            .foregroundStyle(theme.isDark ? Color.white.opacity(0.92) : Color(red: 0.11, green: 0.095, blue: 0.08).opacity(0.92))
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(theme.toastBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.white.opacity(theme.isDark ? 0.10 : 0.20), lineWidth: 0.6)
            )
    }
}

struct GlassTextField: View {
    let placeholder: String
    @Binding var text: String
    let theme: Theme
    var width: CGFloat? = nil

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(Fonts.row)
            .foregroundStyle(theme.textPrimary)
            .padding(.horizontal, 14)
            .frame(height: 34)
            .frame(width: width)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(theme.fieldBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.white.opacity(theme.isDark ? 0.10 : 0.18), lineWidth: 0.6)
            )
    }
}

struct StatusDot: View {
    let color: Color
    var body: some View {
        Circle().fill(color).frame(width: 7, height: 7)
    }
}
