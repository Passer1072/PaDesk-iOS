import SwiftUI

extension Color {
    init(rgb: Int, alpha: Double = 1.0) {
        self.init(.sRGB, red: Double((rgb >> 16) & 255) / 255,
                  green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255, opacity: alpha)
    }
}

struct Preset: Identifiable {
    let id: Int
    let name: String
    let desc: String
    let palette: Int
    let layout: Int
    let particle: Int
    let surface: Int
    let tabBar: Int
    let motion: Int
}

struct PaletteSpec {
    let name: String
    let dark: Bool
    let bg: Int
    let panel: Int
    let paper: Int
    let fg: Int
    let muted: Int
    let line: Int
    let lineAlpha: Double
    let accent: Int
    let accent2: Int
    let accentInk: Int
    let outgoing: Int
    let incoming: Int
    let selected: Int
    let mesh1: Int
    let mesh2: Int
    let pR: Double
    let pG: Double
    let pB: Double
}

struct Style: Equatable {
    static let palettes: [PaletteSpec] = [
        // 0..3: 星穹折光系
        PaletteSpec(name: "霜夜", dark: true, bg: 0x070a12, panel: 0x0e1525, paper: 0x0a101d,
                    fg: 0xf1f5ff, muted: 0x93a8c8, line: 0x94b8f0, lineAlpha: 0.18,
                    accent: 0x7dd3fc, accent2: 0x818cf8, accentInk: 0x06121f,
                    outgoing: 0x183652, incoming: 0x162135, selected: 0x223550,
                    mesh1: 0x7dd3fc, mesh2: 0x818cf8, pR: 0.63, pG: 0.86, pB: 1.0),
        PaletteSpec(name: "极焰", dark: true, bg: 0x120c0a, panel: 0x1c120f, paper: 0x160e0b,
                    fg: 0xfdf4ec, muted: 0xc4a695, line: 0xf5b971, lineAlpha: 0.18,
                    accent: 0xf5b971, accent2: 0xe07a5f, accentInk: 0x1f1108,
                    outgoing: 0x472c1e, incoming: 0x271b16, selected: 0x3a261d,
                    mesh1: 0xf5b971, mesh2: 0xe07a5f, pR: 0.98, pG: 0.78, pB: 0.55),
        PaletteSpec(name: "晨雾", dark: false, bg: 0xeef3fa, panel: 0xffffff, paper: 0xe6edf7,
                    fg: 0x101b2e, muted: 0x566b88, line: 0x1e3a6e, lineAlpha: 0.12,
                    accent: 0x2563eb, accent2: 0x0ea5e9, accentInk: 0xffffff,
                    outgoing: 0xdce8fd, incoming: 0xf5f8fd, selected: 0xe3ecfc,
                    mesh1: 0x93c5fd, mesh2: 0xc4b5fd, pR: 0.22, pG: 0.45, pB: 0.92),
        PaletteSpec(name: "青瓷", dark: false, bg: 0xedf5f2, panel: 0xffffff, paper: 0xe3efe9,
                    fg: 0x10241f, muted: 0x4c6c63, line: 0x0d6452, lineAlpha: 0.13,
                    accent: 0x0d7c66, accent2: 0x22b89a, accentInk: 0xffffff,
                    outgoing: 0xd7efe7, incoming: 0xf3f9f6, selected: 0xdcf0e8,
                    mesh1: 0x99f6e4, mesh2: 0xa7f3d0, pR: 0.06, pG: 0.53, pB: 0.43),
        // 4..7: 曜石浮雕系
        PaletteSpec(name: "墨玉", dark: true, bg: 0x0e0e11, panel: 0x17171c, paper: 0x121216,
                    fg: 0xf6f4ef, muted: 0xa29d93, line: 0xe4c590, lineAlpha: 0.16,
                    accent: 0xe4c590, accent2: 0xc89f65, accentInk: 0x18130b,
                    outgoing: 0x383024, incoming: 0x212127, selected: 0x2c2720,
                    mesh1: 0xe4c590, mesh2: 0xb48c5a, pR: 0.91, pG: 0.79, pB: 0.58),
        PaletteSpec(name: "松烟", dark: true, bg: 0x0c1310, panel: 0x131e19, paper: 0x0f1814,
                    fg: 0xeef4f0, muted: 0x91ab9d, line: 0x86c9a5, lineAlpha: 0.16,
                    accent: 0x86c9a5, accent2: 0x5fa886, accentInk: 0x0a1a12,
                    outgoing: 0x203b2e, incoming: 0x192620, selected: 0x22352c,
                    mesh1: 0x86c9a5, mesh2: 0x4a8c6c, pR: 0.58, pG: 0.84, pB: 0.70),
        PaletteSpec(name: "宣纸", dark: false, bg: 0xf6f2ea, panel: 0xfffdf9, paper: 0xeee7dc,
                    fg: 0x1c1916, muted: 0x6e655b, line: 0x1c1916, lineAlpha: 0.11,
                    accent: 0xc84b31, accent2: 0xdf7053, accentInk: 0xffffff,
                    outgoing: 0xf6e0da, incoming: 0xf7f3ec, selected: 0xf3e3dd,
                    mesh1: 0xebcdaf, mesh2: 0xe6af9b, pR: 0.76, pG: 0.37, pB: 0.25),
        PaletteSpec(name: "云母", dark: false, bg: 0xf2f3f6, panel: 0xffffff, paper: 0xe7e9ef,
                    fg: 0x171923, muted: 0x61677a, line: 0x171923, lineAlpha: 0.11,
                    accent: 0x2b3467, accent2: 0x4f5d95, accentInk: 0xffffff,
                    outgoing: 0xe0e3f2, incoming: 0xf4f5f8, selected: 0xe3e7f3,
                    mesh1: 0xb9c3e1, mesh2: 0xcdd2e6, pR: 0.25, pG: 0.31, pB: 0.53),
        // 8..11: 潮汐棱镜系
        PaletteSpec(name: "深潮", dark: true, bg: 0x061219, panel: 0x0a1b24, paper: 0x08161e,
                    fg: 0xecfdf9, muted: 0x88b5be, line: 0x38e8c6, lineAlpha: 0.16,
                    accent: 0x38e8c6, accent2: 0x60a5fa, accentInk: 0x041a16,
                    outgoing: 0x113842, incoming: 0x102632, selected: 0x173a46,
                    mesh1: 0x38e8c6, mesh2: 0x60a5fa, pR: 0.33, pG: 0.94, pB: 0.82),
        PaletteSpec(name: "暮岚", dark: true, bg: 0x120c1a, panel: 0x1a1226, paper: 0x150e20,
                    fg: 0xfaf5ff, muted: 0xb7a5cb, line: 0xc4b5fd, lineAlpha: 0.17,
                    accent: 0xff9e80, accent2: 0xc4b5fd, accentInk: 0x1f1014,
                    outgoing: 0x3f283d, incoming: 0x241934, selected: 0x332347,
                    mesh1: 0xff9e80, mesh2: 0xc4b5fd, pR: 1.0, pG: 0.71, pB: 0.62),
        PaletteSpec(name: "朝露", dark: false, bg: 0xf3faf8, panel: 0xffffff, paper: 0xe6f4f0,
                    fg: 0x0f2521, muted: 0x4e716a, line: 0x0e9f82, lineAlpha: 0.13,
                    accent: 0x0e9f82, accent2: 0x38bdf8, accentInk: 0xffffff,
                    outgoing: 0xd8f3ec, incoming: 0xf4faf8, selected: 0xddf3ec,
                    mesh1: 0xa7f3d0, mesh2: 0xbae6fd, pR: 0.07, pG: 0.66, pB: 0.54),
        PaletteSpec(name: "琥珀", dark: false, bg: 0xfbf6ee, panel: 0xfffdf8, paper: 0xf3eadb,
                    fg: 0x261b0f, muted: 0x755f48, line: 0xb86b1b, lineAlpha: 0.13,
                    accent: 0xb86b1b, accent2: 0xea8c55, accentInk: 0xffffff,
                    outgoing: 0xf6e5cf, incoming: 0xfaf5ed, selected: 0xf3e6d3,
                    mesh1: 0xfed7aa, mesh2: 0xfde68a, pR: 0.76, pG: 0.47, pB: 0.16)
    ]

    static let names = palettes.map(\.name)
    static let layouts = ["星穹胶囊", "潮汐双岛", "画廊网格", "浮雕底栏"]
    static let particleNames = ["星轨", "浮尘", "荧光", "无"]
    static let surfaceNames = ["通透玻璃", "温润哑光"]
    static let motionNames = ["极简", "轻盈", "完整"]
    static let tabBarNames = ["悬浮胶囊", "系统原生"]
    static let presets: [Preset] = [
        Preset(id: 0, name: "星穹折光", desc: "霜夜 · 胶囊 · 玻璃", palette: 0, layout: 0, particle: 0, surface: 0, tabBar: 0, motion: 2),
        Preset(id: 1, name: "曜石浮雕", desc: "墨玉 · 底栏 · 哑光", palette: 4, layout: 3, particle: 1, surface: 1, tabBar: 0, motion: 2),
        Preset(id: 2, name: "潮汐棱镜", desc: "深潮 · 双岛 · 荧光", palette: 8, layout: 1, particle: 2, surface: 0, tabBar: 0, motion: 2)
    ]

    let palette: Int
    let layout: Int
    let particle: Int
    let surface: Int
    let motion: Int
    let tabBar: Int
    let fxMesh: Bool
    let fxParticles: Bool
    let fxTouch: Bool
    let fxHaptic: Bool
    let fxGyro: Bool
    let fxSpring: Bool

    init(_ palette: Int = 0, _ layout: Int = 0, particle: Int = 0, surface: Int = 0,
         motion: Int = 2, tabBar: Int = 0,
         fxMesh: Bool = true, fxParticles: Bool = true, fxTouch: Bool = true,
         fxHaptic: Bool = true, fxGyro: Bool = true, fxSpring: Bool = true) {
        self.palette = min(Self.palettes.count - 1, max(0, palette))
        self.layout = min(3, max(0, layout))
        self.particle = min(3, max(0, particle))
        self.surface = min(1, max(0, surface))
        self.motion = min(2, max(0, motion))
        self.tabBar = min(1, max(0, tabBar))
        self.fxMesh = fxMesh
        self.fxParticles = fxParticles
        self.fxTouch = fxTouch
        self.fxHaptic = fxHaptic
        self.fxGyro = fxGyro
        self.fxSpring = fxSpring
    }

    var spec: PaletteSpec { Self.palettes[palette] }
    var dark: Bool { spec.dark }
    var glass: Bool { surface == 0 }
    var floatingTab: Bool { tabBar == 0 }

    var background: Color { Color(rgb: spec.bg) }
    var panel: Color { Color(rgb: spec.panel) }
    var paper: Color { Color(rgb: spec.paper) }
    var card: Color { glass ? Color(rgb: spec.panel, alpha: dark ? 0.72 : 0.82) : panel }
    var cardHi: Color { glass ? Color(rgb: spec.selected, alpha: dark ? 0.78 : 0.90) : Color(rgb: spec.selected) }
    var ink: Color { Color(rgb: spec.fg) }
    var muted: Color { Color(rgb: spec.muted) }
    var line: Color { Color(rgb: spec.line, alpha: spec.lineAlpha) }
    var lineHi: Color { Color(rgb: spec.accent, alpha: 0.48) }
    var accent: Color { Color(rgb: spec.accent) }
    var accent2: Color { Color(rgb: spec.accent2) }
    var accentInk: Color { Color(rgb: spec.accentInk) }
    var outgoing: Color { Color(rgb: spec.outgoing) }
    var outBorder: Color { Color(rgb: spec.accent, alpha: dark ? 0.34 : 0.22) }
    var incoming: Color { Color(rgb: spec.incoming) }
    var inBorder: Color { Color(rgb: spec.line, alpha: dark ? 0.14 : 0.10) }
    var selected: Color { Color(rgb: spec.selected) }
    var glow: Color { Color(rgb: spec.accent, alpha: 0.26) }
    var mesh1: Color { Color(rgb: spec.mesh1, alpha: dark ? 0.16 : 0.35) }
    var mesh2: Color { Color(rgb: spec.mesh2, alpha: dark ? 0.16 : 0.30) }
    var bubble: CGFloat { [16, 17, 18, 20][layout] }
    var radius: CGFloat { [12, 14, 16, 18][layout] }
    var good: Color { Color(rgb: dark ? 0x5eead4 : 0x08734c) }
    var warning: Color { Color(rgb: dark ? 0xfcd34d : 0x8b430c) }
    var bad: Color { Color(rgb: dark ? 0xfda4af : 0xac283a) }
    var spring: Animation { .spring(response: 0.28, dampingFraction: 0.80) }
    var fastSpring: Animation { .spring(response: 0.20, dampingFraction: 0.78) }
}

private struct StyleKey: EnvironmentKey { static let defaultValue = Style() }
extension EnvironmentValues {
    var deskStyle: Style {
        get { self[StyleKey.self] }
        set { self[StyleKey.self] = newValue }
    }
}

struct Help: View {
    let title, detail: String
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var open = false
    @State private var bubble = false
    private var useAlert: Bool { verticalSize == .compact || textSize >= .xxLarge }
    init(_ title: String, _ detail: String) { self.title = title; self.detail = detail }
    var body: some View {
        Button {
            if useAlert { open = true } else { bubble = true }
        } label: {
            Image(systemName: "questionmark.circle").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(Text("\(title)帮助"))
        .popover(isPresented: $bubble) {
            Text(verbatim: detail).font(.callout)
                .frame(idealWidth: 234, maxWidth: 250, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true).padding(14)
                .presentationCompactAdaptation(.popover)
        }
        .onChange(of: useAlert) { _, compact in if compact { bubble = false } }
        .alert(Text(verbatim: title), isPresented: $open) { Button("知道了", role: .cancel) {} }
        message: { Text(verbatim: detail) }
    }
}

struct DeviceBadge: View {
    @Environment(\.deskStyle) private var style
    let device: Device
    var size: CGFloat = 44
    private var symbol: String {
        switch device.platform {
        case "ios": return "iphone"
        case "windows": return "desktopcomputer"
        case "linux": return "server.rack"
        default: return "globe"
        }
    }
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(style.selected).frame(width: size, height: size)
            .overlay(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous).stroke(style.line, lineWidth: 1))
            .overlay { Image(systemName: symbol).font(.system(size: size * 0.46)).foregroundStyle(style.accent) }
            .overlay(alignment: .bottomTrailing) {
                Circle().fill(device.online ? style.good : style.muted).frame(width: 10, height: 10)
                    .overlay(Circle().stroke(style.panel, lineWidth: 2))
            }
            .accessibilityLabel(Text("\(device.platform)，\(device.online ? "在线" : "离线")"))
    }
}

struct PrimaryAction: ButtonStyle {
    @Environment(\.deskStyle) private var style
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).foregroundStyle(style.accentInk)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(
                LinearGradient(colors: [style.accent, style.accent2], startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: style.radius, style: .continuous)
            )
            .shadow(color: enabled ? style.glow : .clear, radius: 12, y: 4)
            .scaleEffect(configuration.isPressed && style.fxSpring ? 0.97 : 1.0)
            .opacity(!enabled ? 0.48 : configuration.isPressed ? 0.88 : 1)
            .animation(style.fxSpring ? style.fastSpring : nil, value: configuration.isPressed)
    }
}

struct StatusLine: View {
    let message: String
    var retry: (() -> Void)?
    @Environment(\.deskStyle) private var style
    var body: some View {
        HStack {
            Label { Text(verbatim: message) } icon: { Image(systemName: "exclamationmark.circle") }
            Spacer(minLength: 4)
            if let retry { Button("重试", action: retry).frame(minHeight: 44) }
        }.foregroundStyle(style.warning)
    }
}

func sizeText(_ size: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
}
func moment(_ stamp: Int) -> String {
    let date = Date(timeIntervalSince1970: TimeInterval(stamp))
    return date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
}

extension View {
    func page(_ style: Style, clear: Bool = false) -> some View {
        scrollContentBackground(.hidden)
            .background((clear ? Color.clear : style.background).ignoresSafeArea())
    }
    func iconButton(_ title: String) -> some View {
        frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()).accessibilityLabel(Text(verbatim: title))
    }
    func messageAlert(_ message: Binding<String?>) -> some View {
        alert("PaDesk", isPresented: Binding(get: { message.wrappedValue != nil },
                                              set: { if !$0 { message.wrappedValue = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(verbatim: message.wrappedValue ?? "") }
    }
}
