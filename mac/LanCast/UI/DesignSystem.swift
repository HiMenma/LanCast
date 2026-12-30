import SwiftUI
import AppKit

// MARK: - Appearance

enum AppearanceTone: String, CaseIterable {
    case dark, light
}

enum AppearanceStyle: String, CaseIterable {
    case tinted, clear
}

struct PanelAppearance: Equatable {
    var tone: AppearanceTone = .dark
    var style: AppearanceStyle = .tinted
    var tintStrength: Double = 0.75
}

// MARK: - Theme (adapted from OneSwitch DesignSystem)

struct Theme {
    let appearance: PanelAppearance

    var isDark: Bool { appearance.tone == .dark }
    var isTinted: Bool { appearance.style == .tinted }
    var tint: Double { min(max(appearance.tintStrength, 0), 1) }

    var textPrimary: Color {
        isDark ? Color.white.opacity(0.96) : Color(red: 0.11, green: 0.095, blue: 0.08).opacity(0.96)
    }
    var textSecondary: Color {
        isDark ? Color.white.opacity(0.60) : Color(red: 0.11, green: 0.095, blue: 0.08).opacity(0.60)
    }
    var textTertiary: Color {
        isDark ? Color.white.opacity(0.38) : Color(red: 0.11, green: 0.095, blue: 0.08).opacity(0.38)
    }
    var accent: Color {
        isDark ? Color(red: 1.0, green: 0.69, blue: 0.30) : Color(red: 0.76, green: 0.40, blue: 0.06)
    }
    var danger: Color {
        isDark ? Color(red: 1.0, green: 0.54, blue: 0.46) : Color(red: 0.78, green: 0.24, blue: 0.16)
    }
    var success: Color {
        isDark ? Color(red: 0.48, green: 0.86, blue: 0.64) : Color(red: 0.11, green: 0.48, blue: 0.29)
    }
    var hover: Color {
        isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.055)
    }
    var controlFill: Color {
        isDark ? Color.white.opacity(0.05) : Color.white.opacity(0.24)
    }
    var trackOff: Color {
        isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.14)
    }
    var trackOn: Color { accent }
    var knobOverlay: Color {
        isDark ? Color.white.opacity(0.16) : Color.white.opacity(0.58)
    }
    var fieldBackground: Color {
        isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.06)
    }
    var panelShadow: Color {
        isDark ? Color.black.opacity(0.42) : Color.black.opacity(0.22)
    }
    var toastBackground: Color {
        isDark ? Color(red: 0.10, green: 0.085, blue: 0.07).opacity(0.93)
               : Color(red: 0.98, green: 0.965, blue: 0.94).opacity(0.95)
    }
    var panelGradient: LinearGradient {
        let t = tint
        let top: Color
        let bottom: Color
        if isDark {
            if isTinted {
                let a = lerp(0.44, 0.72, t)
                top = Color(red: 0.33, green: 0.225, blue: 0.13).opacity(a)
                bottom = Color(red: 0.085, green: 0.06, blue: 0.04).opacity(min(0.86, a + 0.08))
            } else {
                let a = lerp(0.30, 0.58, t)
                top = Color(red: 0.13, green: 0.115, blue: 0.10).opacity(a)
                bottom = Color(red: 0.025, green: 0.02, blue: 0.018).opacity(min(0.80, a + 0.08))
            }
        } else {
            if isTinted {
                let a = lerp(0.44, 0.72, t)
                top = Color(red: 1.0, green: 0.93, blue: 0.82).opacity(a)
                bottom = Color(red: 0.90, green: 0.81, blue: 0.67).opacity(min(0.86, a + 0.08))
            } else {
                let a = lerp(0.32, 0.60, t)
                top = Color.white.opacity(a)
                bottom = Color(red: 0.86, green: 0.84, blue: 0.80).opacity(min(0.82, a + 0.08))
            }
        }
        return LinearGradient(colors: [top, bottom], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    private func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
}

// MARK: - Metrics & fonts (strictly four sizes)

enum PanelMetrics {
    static let windowWidth: CGFloat = 760
    static let windowHeight: CGFloat = 540
    static let minWidth: CGFloat = 680
    static let minHeight: CGFloat = 480
    static let cornerRadius: CGFloat = 28
    static let hPadding: CGFloat = 28
    static let headerHeight: CGFloat = 56
    static let topPadding: CGFloat = 16
    static let bottomPadding: CGFloat = 20
}

enum Fonts {
    static let title = Font.system(size: 25, weight: .bold)
    static let section = Font.system(size: 21, weight: .bold)
    static let row = Font.system(size: 13.5, weight: .semibold)
    static let caption = Font.system(size: 11.5, weight: .medium)
}

// MARK: - Shapes & glass surfaces

struct Squircle: Shape {
    var radius: CGFloat
    func path(in rect: CGRect) -> Path {
        RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect)
    }
}

struct GlassSurface<S: Shape>: View {
    let shape: S
    var interactive: Bool = true
    var fill: Color = .clear

    var body: some View {
        if #available(macOS 26.0, *) {
            shape
                .fill(fill)
                .glassEffect(interactive ? Glass.clear.interactive() : Glass.clear, in: shape)
        } else {
            shape
                .fill(.ultraThinMaterial)
                .overlay { shape.fill(fill) }
                .overlay {
                    shape.stroke(
                        LinearGradient(colors: [Color.white.opacity(0.34), Color.white.opacity(0.06)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        lineWidth: 0.8
                    )
                }
                .shadow(color: .black.opacity(0.20), radius: 10, y: 4)
        }
    }
}

struct VisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material
    var blendingMode: NSVisualEffectView.BlendingMode
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.isEmphasized = false
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct ClearWindowBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ClearWindowView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
    private final class ClearWindowView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            configure()
        }
        override func layout() {
            super.layout()
            configure()
        }
        private func configure() {
            wantsLayer = true
            layer?.backgroundColor = NSColor.clear.cgColor
            guard let window = window else { return }
            window.isOpaque = false
            window.backgroundColor = .clear
            if let frameView = window.contentView?.superview {
                frameView.wantsLayer = true
                frameView.layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }
}

// MARK: - Interaction styles

struct PressScaleStyle: ButtonStyle {
    var scale: CGFloat = 0.975
    var circle: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? (circle ? 0.92 : scale) : 1.0)
            .animation(.spring(response: 0.24, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

struct HoverRow: ViewModifier {
    let theme: Theme
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(hovering ? theme.hover : Color.clear)
            )
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.14), value: hovering)
    }
}

extension View {
    func hoverRow(_ theme: Theme) -> some View { modifier(HoverRow(theme: theme)) }
}
