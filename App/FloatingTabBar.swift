import SwiftUI

struct FloatingTabBar: View {
    @Binding var selection: Home.Page
    let hidden: Bool
    let unread: Int
    let activeJobs: Int
    let approvals: Int

    @Environment(\.deskStyle) private var style
    @Namespace private var pillNS

    private struct Item {
        let page: Home.Page
        let title: String
        let symbol: String
        let badge: Int
    }

    private var items: [Item] {
        [
            Item(page: .conversations, title: "会话", symbol: "bubble.left.and.bubble.right", badge: unread),
            Item(page: .drive, title: "云盘", symbol: "externaldrive", badge: 0),
            Item(page: .tasks, title: "传输", symbol: "arrow.up.arrow.down", badge: activeJobs),
            Item(page: .account, title: "我的", symbol: "person.crop.circle", badge: approvals)
        ]
    }

    var body: some View {
        HStack(spacing: 4) {
            ForEach(items, id: \.page) { item in
                let active = selection == item.page
                Button {
                    if style.fxSpring {
                        withAnimation(style.fastSpring) { selection = item.page }
                    } else {
                        selection = item.page
                    }
                } label: {
                    VStack(spacing: 3) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: item.symbol)
                                .font(.system(size: 18, weight: active ? .semibold : .regular))
                            if item.badge > 0 {
                                Text(verbatim: item.badge > 99 ? "99+" : String(item.badge))
                                    .font(.system(size: 9.5, weight: .bold))
                                    .monospacedDigit()
                                    .padding(.horizontal, 4)
                                    .frame(minWidth: 16, minHeight: 16)
                                    .background(Color(rgb: 0xe11d48), in: Capsule())
                                    .foregroundStyle(.white)
                                    .offset(x: 11, y: -5)
                            }
                        }
                        Text(item.title)
                            .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                    }
                    .foregroundStyle(active ? style.accent : style.muted)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background {
                        if active {
                            Capsule(style: .continuous)
                                .fill(style.accent.opacity(0.16))
                                .matchedGeometryEffect(id: "tabPill", in: pillNS)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(item.badge > 0 ? "\(item.title)，\(item.badge) 项" : item.title))
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(6)
        .background {
            if style.glass {
                Capsule(style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(Capsule(style: .continuous).fill(style.card.opacity(0.45)))
            } else {
                Capsule(style: .continuous).fill(style.panel)
            }
        }
        .overlay(Capsule(style: .continuous).stroke(style.line, lineWidth: 1))
        .shadow(color: Color.black.opacity(style.dark ? 0.42 : 0.12), radius: 18, y: 8)
        .padding(.horizontal, 18)
        .padding(.bottom, 6)
        .offset(y: hidden ? 120 : 0)
        .opacity(hidden ? 0 : 1)
        .allowsHitTesting(!hidden)
        .animation(style.fxSpring ? style.spring : nil, value: hidden)
        .sensoryFeedback(.selection, trigger: selection) { _, _ in style.fxHaptic }
    }
}
