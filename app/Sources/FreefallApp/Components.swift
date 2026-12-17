import FreefallClient
import FreefallCore
import SwiftUI

typealias P = Theme.Palette
typealias T = Theme.Typography

/// The Drop as a brand mark.
struct DropMark: View {
    var size: CGFloat = 16
    var body: some View {
        DropShape().fill(Theme.Gradient.body(for: .idle))
            .overlay(DropShape().stroke(.white.opacity(0.9), lineWidth: 1))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct Keycap: View {
    let text: String
    var lit = false
    var body: some View {
        Text(text)
            .font(T.mono)
            .foregroundStyle(P.ink2)
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(RoundedRectangle(cornerRadius: 5).fill(P.surface))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(lit ? P.canopy : P.hairlineStrong, lineWidth: lit ? 1.5 : 0.5))
    }
}

/// Dry-run | Background | Drive | Guide, styled like the mock (white selected segment on a sunken track).
struct ModeSegments: View {
    @Binding var mode: InputMode
    @Binding var driveAllowed: Bool
    /// Drive was picked before it was allowed: ask here instead of doing nothing.
    @ViewState var asksDrive = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            segments
            if asksDrive && !driveAllowed {
                HStack(spacing: 8) {
                    Text("Drive uses your real mouse and keyboard, and pauses when you touch them.")
                        .font(T.callout).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Allow Drive") {
                        driveAllowed = true
                        mode = .drive
                        asksDrive = false
                    }
                    .buttonStyle(SecondaryButton())
                }
            }
        }
    }

    var segments: some View {
        HStack(spacing: 2) {
            ForEach(InputMode.allCases, id: \.self) { m in
                let disabled = m == .drive && !driveAllowed
                Button {
                    asksDrive = disabled
                    if !disabled { mode = m }
                } label: {
                    Text(m.title)
                        .font(.system(size: 12, weight: mode == m ? .semibold : .regular))
                        .foregroundStyle(disabled ? P.ink3 : P.ink)
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .background {
                            if mode == m {
                                RoundedRectangle(cornerRadius: Theme.Radius.segment).fill(P.surface)
                                    .shadow(color: .black.opacity(0.08), radius: 1.5, y: 1)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(disabled ? "Asks you to allow it first. \(m.note)" : m.note)
                .accessibilityLabel(m.title)
                .accessibilityAddTraits(mode == m ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 9).fill(P.surfaceSunken))
        .animation(Theme.Motion.snappy, value: mode)
    }
}

extension InputMode {
    var title: String {
        switch self {
        case .dryRun: return "Dry-run"
        case .background: return "Background"
        case .drive: return "Drive"
        case .guide: return "Guide"
        }
    }
    var note: String {
        switch self {
        case .dryRun: return "Shows what it would do. Nothing is clicked."
        case .background: return "Acts in your apps while you keep working. Your pointer stays put."
        case .drive: return "Uses your real mouse and keyboard. Move to take over."
        case .guide: return "Explains, points and draws. You do the clicking; it never acts."
        }
    }
}

/// 16 pt status glyph for a step or task.
struct StepGlyph: View {
    let status: Step.Status
    var time: Double = 0
    var body: some View {
        ZStack {
            switch status {
            case .done:
                Circle().fill(P.canopySoft)
                Image(systemName: "checkmark").font(.system(size: 7.5, weight: .bold)).foregroundStyle(P.canopy)
            case .active:
                Circle().fill(P.canopySoft)
                Circle().fill(P.canopy).frame(width: 6, height: 6)
                    .opacity(Theme.Motion.reduce ? 1 : 0.5 + 0.5 * cos(time * 4))
            case .waiting:
                Circle().stroke(P.hold, lineWidth: 2).padding(2)
            case .todo:
                Circle().stroke(P.ink3, lineWidth: 1).padding(1.5)
            case .failed:
                Circle().fill(P.cutaway.opacity(0.14))
                Image(systemName: "xmark").font(.system(size: 7, weight: .bold)).foregroundStyle(P.cutaway)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}

struct SectionHeader: View {
    let text: String
    var trailing: AnyView? = nil
    var body: some View {
        HStack {
            Text(text).font(T.caption).foregroundStyle(P.ink3)
            Spacer()
            trailing
        }
    }
}

struct PrimaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.button)
                .fill(LinearGradient(colors: [P.canopyHi, configuration.isPressed ? P.canopyDeep : P.canopy], startPoint: .top, endPoint: .bottom)))
            .shadow(color: P.canopy.opacity(0.35), radius: 4, y: 2)
    }
}

struct SecondaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(P.ink)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.button).fill(P.surface))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.button).stroke(P.hairlineStrong, lineWidth: 0.5))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct LinkButton: ButtonStyle {
    var color: Color = P.ink2
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(T.callout).foregroundStyle(color).opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// Switch tinted Canopy in every window state (the system switch greys out
/// in inactive windows, which reads as "off").
struct CanopySwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer()
            Button { configuration.isOn.toggle() } label: {
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule().fill(configuration.isOn ? P.canopy : P.ink.opacity(0.12)).frame(width: 32, height: 19)
                    Circle().fill(.white).shadow(color: .black.opacity(0.2), radius: 1, y: 0.5).frame(width: 17, height: 17).padding(1)
                }
                .animation(Theme.Motion.snappy, value: configuration.isOn)
            }
            .buttonStyle(.plain)
        }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
        }
    }
}

/// A fixed list beside its page (Settings, History). The system's split view
/// floats its sidebar and a toolbar over the content on macOS 26, which cut
/// rows off in windows of a fixed size. Both columns start below the bar with
/// the window's buttons.
struct TwoPane<Side: View, Page: View>: View {
    let sideWidth: CGFloat
    let size: CGSize
    @ViewBuilder let side: () -> Side
    @ViewBuilder let page: () -> Page

    static var bar: CGFloat { 36 }

    var body: some View {
        HStack(spacing: 0) {
            side()
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .padding(.top, Self.bar)
                .frame(width: sideWidth)
                .frame(maxHeight: .infinity, alignment: .top)
                .background(P.surfaceSunken)
            Rectangle().fill(P.hairline).frame(width: 1)
            page()
                .padding(.top, Self.bar)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: size.width, height: size.height)
        .background(P.surface)
        .tint(P.canopy)
    }
}

extension View {
    /// A text field in a settings row: typed text starts at the left, where
    /// the example text does (a form pushes both to the right).
    func settingsField(_ width: CGFloat? = nil) -> some View {
        textFieldStyle(.roundedBorder).multilineTextAlignment(.leading).labelsHidden().frame(width: width)
    }
}

/// Freefall's cursor colour: a few that read well on any screen, or any other.
struct CursorColorPicker: View {
    @Binding var hex: String
    static let presets = [("", "Orange"), ("2F80ED", "Blue"), ("8B5CF6", "Purple"), ("EC4899", "Pink"), ("16A34A", "Green"), ("6B7280", "Gray")]

    var body: some View {
        HStack(spacing: 9) {
            BuddyView(state: .idle).frame(width: 28, height: 28).id(hex).padding(.trailing, 4).accessibilityHidden(true)
            ForEach(Self.presets, id: \.0) { value, name in
                Button { hex = value } label: {
                    Circle().fill(Self.color(value)).frame(width: 18, height: 18)
                        .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1))
                        .padding(3)
                        .overlay(Circle().stroke(hex == value ? P.ink : .clear, lineWidth: 1.5))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(name)
                .accessibilityLabel(name)
                .accessibilityAddTraits(hex == value ? .isSelected : [])
            }
            ColorPicker("Other color", selection: Binding(get: { Self.color(hex) }, set: { hex = Self.hex($0) }), supportsOpacity: false)
                .labelsHidden()
                .help("Any other color")
        }
    }

    static func color(_ hex: String) -> Color {
        guard hex.count == 6, let v = UInt32(hex, radix: 16) else { return P.canopy }
        return Color(.sRGB, red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }

    static func hex(_ color: Color) -> String {
        guard let c = NSColor(color).usingColorSpace(.sRGB) else { return "" }
        return [c.redComponent, c.greenComponent, c.blueComponent]
            .map { String(format: "%02X", Int((min(1, max(0, $0)) * 255).rounded())) }.joined()
    }
}

struct FormHeader: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(T.caption).foregroundStyle(P.ink3) }
}

func formatDuration(_ s: Double) -> String {
    if s < 10 { return String(format: "%.1f s", s) }
    if s < 60 { return String(format: "%.0f s", s) }
    if s < 3600 { return String(format: "%.0f min", s / 60) }
    return String(format: "%.0f h", s / 3600)
}
