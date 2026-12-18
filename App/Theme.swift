import SwiftUI

extension Color {
    init(rgb: Int) {
        self.init(.sRGB, red: Double((rgb >> 16) & 255) / 255,
                  green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255, opacity: 1)
    }
}

struct Style {
    static let names = ["夜航","书房","画册","随行"]
    static let layouts = ["紧凑会话","设备摘要","相册切换","底部快切"]
    let palette, layout: Int
    init(_ palette: Int = 0, _ layout: Int = 0) {
        self.palette = min(3,max(0,palette))
        self.layout = min(3,max(0,layout))
    }
    var dark: Bool { palette == 0 }
    var background: Color { Color(rgb: [0x101723,0xfbfcfa,0xfcf8f2,0xffffff][palette]) }
    var panel: Color { Color(rgb: [0x171f2e,0xffffff,0xfffdfa,0xffffff][palette]) }
    var paper: Color { Color(rgb: [0x121a28,0xf2f5f1,0xf7eee2,0xf5f7fc][palette]) }
    var ink: Color { Color(rgb: [0xeff4ff,0x172722,0x302b3d,0x132238][palette]) }
    var muted: Color { Color(rgb: [0xa0b4cc,0x546861,0x695f74,0x546781][palette]) }
    var line: Color { Color(rgb: [0x2c3b4f,0xdfe7e2,0xe8dfd6,0xe2e9f2][palette]) }
    var accent: Color { Color(rgb: [0x8eccff,0x006b5b,0x604aa2,0x215acc][palette]) }
    var accentInk: Color { dark ? Color(rgb: 0x0d1d32) : .white }
    var outgoing: Color { Color(rgb: [0x1b405e,0xddf2eb,0xeee8fc,0x165bd7][palette]) }
    var incoming: Color { Color(rgb: [0x222e42,0xedf1ee,0xf3ebe1,0xeef2f7][palette]) }
    var selected: Color { Color(rgb: [0x283d54,0xdfefe7,0xf3e7da,0xe4edfe][palette]) }
    var bubble: CGFloat { [9,13,17,21][layout] }
    var radius: CGFloat { [9,11,14,18][layout] }
    var good: Color { Color(rgb: dark ? 0x65dba9 : 0x08734c) }
    var warning: Color { Color(rgb: dark ? 0xf5c175 : 0x934110) }
    var bad: Color { Color(rgb: dark ? 0xff9a9d : 0xad2538) }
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
            .overlay { Image(systemName: symbol).font(.system(size: size * 0.48)).foregroundStyle(style.accent) }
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
            .background(style.accent, in: RoundedRectangle(cornerRadius: style.radius))
            .opacity(!enabled ? 0.5 : configuration.isPressed ? 0.7 : 1)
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
    func page(_ style: Style) -> some View {
        scrollContentBackground(.hidden).background(style.background.ignoresSafeArea())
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
