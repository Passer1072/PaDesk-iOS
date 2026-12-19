import SwiftUI

struct AppearanceView: View {
    @AppStorage("palette") private var palette = 0
    @AppStorage("layout") private var layout = 0
    @AppStorage("particle") private var particle = 0
    @AppStorage("surface") private var surface = 0
    @AppStorage("motion") private var motion = 2
    @AppStorage("tabBar") private var tabBar = 0
    @AppStorage("fxMesh") private var fxMesh = true
    @AppStorage("fxParticles") private var fxParticles = true
    @AppStorage("fxTouch") private var fxTouch = true
    @AppStorage("fxHaptic") private var fxHaptic = true
    @AppStorage("fxGyro") private var fxGyro = true
    @AppStorage("fxSpring") private var fxSpring = true

    @Environment(\.deskStyle) private var style
    @State private var hapticTick = 0

    private var customMotion: Bool {
        !matchesMotion(2) && !matchesMotion(1) && !matchesMotion(0)
    }

    var body: some View {
        Form {
            Section("风格预设") {
                ForEach(Style.presets) { preset in
                    let chosen = palette == preset.palette && layout == preset.layout
                        && particle == preset.particle && surface == preset.surface
                        && tabBar == preset.tabBar && matchesMotion(preset.motion)
                    Button {
                        applyPreset(preset)
                    } label: {
                        HStack(spacing: 12) {
                            let spec = Style.palettes[preset.palette]
                            Circle()
                                .fill(LinearGradient(colors: [Color(rgb: spec.bg), Color(rgb: spec.accent)],
                                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                                .frame(width: 28, height: 28)
                                .overlay(Circle().stroke(style.line, lineWidth: 1))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: preset.name).font(.headline).foregroundStyle(style.ink)
                                Text(verbatim: preset.desc).font(.caption).foregroundStyle(style.muted)
                            }
                            Spacer()
                            if chosen { Image(systemName: "checkmark").foregroundStyle(style.accent) }
                        }.frame(minHeight: 46)
                    }
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }.listRowBackground(style.card)

            Section("配色 · 深色系") {
                paletteRows([0, 1, 4, 5, 8, 9])
            }.listRowBackground(style.card)

            Section("配色 · 浅色系") {
                paletteRows([2, 3, 6, 7, 10, 11])
            }.listRowBackground(style.card)

            Section("会话布局") {
                Picker("布局", selection: $layout) {
                    ForEach(0..<Style.layouts.count, id: \.self) { index in
                        Text(verbatim: Style.layouts[index]).tag(index)
                    }
                }.pickerStyle(.inline).labelsHidden()
            }.listRowBackground(style.card)

            Section("底部导航与材质") {
                Picker("底部导航", selection: $tabBar) {
                    ForEach(0..<Style.tabBarNames.count, id: \.self) { index in
                        Text(verbatim: Style.tabBarNames[index]).tag(index)
                    }
                }.pickerStyle(.segmented)
                Picker("表面材质", selection: $surface) {
                    ForEach(0..<Style.surfaceNames.count, id: \.self) { index in
                        Text(verbatim: Style.surfaceNames[index]).tag(index)
                    }
                }.pickerStyle(.segmented)
            }.listRowBackground(style.card)

            Section("粒子样式") {
                Picker("粒子", selection: $particle) {
                    ForEach(0..<Style.particleNames.count, id: \.self) { index in
                        Text(verbatim: Style.particleNames[index]).tag(index)
                    }
                }.pickerStyle(.segmented)
            }.listRowBackground(style.card)

            Section {
                Picker("动效强度", selection: Binding(
                    get: { customMotion ? -1 : motion },
                    set: { level in if level >= 0 { applyMotion(level) } }
                )) {
                    Text("完整").tag(2)
                    Text("轻盈").tag(1)
                    Text("极简").tag(0)
                }.pickerStyle(.segmented)

                Toggle("背景流光", isOn: $fxMesh)
                Toggle("环境微粒", isOn: $fxParticles)
                Toggle("触控涟漪", isOn: $fxTouch)
                Toggle("触觉反馈", isOn: $fxHaptic)
                Toggle("陀螺仪视差", isOn: $fxGyro)
                Toggle("弹性过渡", isOn: $fxSpring)
            } header: {
                HStack {
                    Text("动效与独立特效")
                    if customMotion {
                        Text("自定义").font(.caption2).foregroundStyle(style.accent)
                    }
                }
            }.listRowBackground(style.card)

            Section {
                Button("恢复默认") {
                    applyPreset(Style.presets[0])
                }.frame(maxWidth: .infinity, minHeight: 44)
            }.listRowBackground(style.card)
        }
        .page(style, clear: true)
        .navigationTitle("外观工坊")
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.55), trigger: hapticTick) { _, _ in fxHaptic }
    }

    @ViewBuilder
    private func paletteRows(_ indices: [Int]) -> some View {
        ForEach(indices, id: \.self) { index in
            let spec = Style.palettes[index]
            Button {
                palette = index
                hapticTick += 1
            } label: {
                HStack(spacing: 12) {
                    Circle()
                        .fill(LinearGradient(colors: [Color(rgb: spec.bg), Color(rgb: spec.accent)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 26, height: 26)
                        .overlay(Circle().stroke(style.line, lineWidth: 1))
                    Text(verbatim: spec.name).foregroundStyle(style.ink)
                    Spacer()
                    if palette == index { Image(systemName: "checkmark").foregroundStyle(style.accent) }
                }.frame(minHeight: 44)
            }.accessibilityAddTraits(palette == index ? .isSelected : [])
        }
    }

    private func matchesMotion(_ level: Int) -> Bool {
        if level == 2 { return fxMesh && fxParticles && fxTouch && fxHaptic && fxGyro && fxSpring }
        if level == 1 { return fxMesh && fxParticles && !fxTouch && fxHaptic && !fxGyro && fxSpring }
        return !fxMesh && !fxParticles && !fxTouch && !fxHaptic && !fxGyro && !fxSpring
    }

    private func applyMotion(_ level: Int) {
        motion = level
        if level == 2 {
            fxMesh = true; fxParticles = true; fxTouch = true; fxHaptic = true; fxGyro = true; fxSpring = true
        } else if level == 1 {
            fxMesh = true; fxParticles = true; fxTouch = false; fxHaptic = true; fxGyro = false; fxSpring = true
        } else {
            fxMesh = false; fxParticles = false; fxTouch = false; fxHaptic = false; fxGyro = false; fxSpring = false
        }
        hapticTick += 1
    }

    private func applyPreset(_ preset: Preset) {
        palette = preset.palette
        layout = preset.layout
        particle = preset.particle
        surface = preset.surface
        tabBar = preset.tabBar
        applyMotion(preset.motion)
    }
}
