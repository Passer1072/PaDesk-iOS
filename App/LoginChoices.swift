import SwiftUI

struct LoginChoices: View {
    @Binding var remember: Bool
    @Binding var automatic: Bool

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            Toggle("记住我",isOn:Binding(get:{ remember },set:{ value in
                remember = value
                if !value { automatic = false }
            }))
            Toggle("自动登录",isOn:Binding(get:{ automatic },set:{ value in
                automatic = value
                if value { remember = true }
            }))
            Text(remember ? (automatic ? "仅在此 iPhone 上恢复有效登录，不保存密码。" :
                "下次启动时，轻点登录即可继续。退出或被下线后需重新输入密码。") :
                "下次启动需输入密码。本机设备身份和聊天记录保留。")
                .font(.footnote).foregroundStyle(.secondary)
        }.padding(.vertical,5)
    }
}

struct DeviceLoginSettings: View {
    @Environment(Access.self) private var access
    @Environment(\.deskStyle) private var style
    @State private var remember = false
    @State private var automatic = false
    @State private var message = ""
    @State private var failure = false

    var body: some View {
        Form {
            Section("登录选项") {
                LoginChoices(remember:$remember,automatic:$automatic)
                Button("保存到此设备") {
                    do {
                        try access.loginPreference(remember:remember,auto:automatic)
                        failure = false
                        message = "登录选项已保存"
                    } catch { failure = true; message = friendly(error) }
                }.disabled(remember == access.remembered && automatic == access.automatic)
                if !message.isEmpty {
                    Text(verbatim:message).foregroundStyle(failure ? style.warning : style.muted)
                }
            }.listRowBackground(style.card)
        }.navigationTitle("本机登录").page(style,clear:true)
        .onAppear { remember = access.remembered; automatic = access.automatic }
        .onChange(of:remember) { _,_ in message = "" }
        .onChange(of:automatic) { _,_ in message = "" }
    }
}
