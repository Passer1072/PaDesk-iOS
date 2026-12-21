import SwiftUI

enum DotPanel: String, Identifiable {
    case choices, usage, economy, schedules, services, email, threads
    var id: String { rawValue }
}

func dotDay(_ date: Date) -> String {
    let calendar = Calendar.current
    if calendar.isDateInToday(date) { return "今天" }
    if calendar.isDateInYesterday(date) { return "昨天" }
    let parts = calendar.dateComponents([.year,.month,.day],from:date)
    guard let y = parts.year, let m = parts.month, let d = parts.day else {
        return date.formatted(date:.abbreviated,time:.omitted)
    }
    let year = calendar.component(.year,from:.now) == y ? "" : "\(y)年"
    return year + "\(m)月\(d)日"
}

struct PetiteCodeText: View {
    @Environment(\.deskStyle) private var style
    let text: String
    var body: some View {
        Text(value).font(.system(.callout,design:.monospaced)).textSelection(.enabled)
    }
    private var value: AttributedString {
        var result = AttributedString("")
        for token in PetiteSyntax.tokens(text) {
            var part = AttributedString(token.text)
            switch token.kind {
            case .keyword: part.foregroundColor = style.accent
            case .quoted: part.foregroundColor = style.good
            case .number: part.foregroundColor = style.warning
            case .comment: part.foregroundColor = style.muted
            case .plain: part.foregroundColor = style.ink
            }
            result.append(part)
        }
        return result
    }
}

struct DotAnswerView: View {
    @Environment(\.deskStyle) private var style
    let original: String
    let answer: DotAnswer
    let markdown: DotMarkdown
    init(_ value: String) {
        original = value
        let split = DotAnswer(value)
        answer = split
        markdown = DotMarkdown(split.body)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            ForEach(markdown.blocks.indices,id:\.self) { i in
                let block = markdown.blocks[i]
                line(block).padding(.top,block.gap ? 7 : 0)
            }
            if let sources = answer.sources {
                DisclosureGroup {
                    Text(verbatim:sources).font(.footnote).textSelection(.enabled)
                        .frame(maxWidth:.infinity,alignment:.leading)
                } label: {
                    Label("资料来源",systemImage:"books.vertical").font(.subheadline)
                        .foregroundStyle(style.muted).frame(minHeight:36)
                }
            }
        }.contextMenu {
            Button("复制原文",systemImage:"doc.on.doc") {
                UIPasteboard.general.setItems([["public.utf8-plain-text":original]],options:[.localOnly:true])
            }
        }
    }

    @ViewBuilder private func line(_ block: DotMarkdown.Block) -> some View {
        if block.kind == .code {
            let text = block.runs.map(\.text).joined()
            VStack(alignment:.trailing,spacing:4) {
                Button("复制代码",systemImage:"doc.on.doc") {
                    UIPasteboard.general.setItems([["public.utf8-plain-text":text]],options:[.localOnly:true])
                }.font(.caption).buttonStyle(.borderless)
                ScrollView(.horizontal) { PetiteCodeText(text:text) }
            }.padding(10).background(style.card,in:RoundedRectangle(cornerRadius:10))
        } else {
            prose(block)
        }
    }
    private func prose(_ block: DotMarkdown.Block) -> some View {
        HStack(alignment:.firstTextBaseline,spacing:7) {
            switch block.kind {
            case .bullet:
                Text("•").font(.body.bold()).foregroundStyle(style.accent)
            case .ordered(let index):
                Text(verbatim:index + ".").monospacedDigit().foregroundStyle(style.accent)
            default: EmptyView()
            }
            Text(render(block)).textSelection(.enabled)
                .font(block.kind == .title ? .headline : .body)
                .foregroundStyle(block.kind == .quote ? style.muted : style.ink)
                .padding(.leading,block.kind == .quote ? 10 : 0)
                .overlay(alignment:.leading) {
                    if block.kind == .quote { Capsule().fill(style.accent).frame(width:3) }
                }
        }

    }

    private func render(_ block: DotMarkdown.Block) -> AttributedString {
        var result = AttributedString("")
        for run in block.runs {
            var span = AttributedString(run.style == .citation ? "〔" + run.text + "〕" : run.text)
            switch run.style {
            case .plain: break
            case .strong: span.font = Font.body.bold()
            case .code:
                span.font = Font.system(.callout,design:.monospaced)
                if block.kind != .code { span.backgroundColor = style.cardHi }
            case .citation:
                span.font = Font.caption.bold()
                span.foregroundColor = style.accent
            }
            result.append(span)
        }
        return result
    }
}

struct DotDock: View {
    enum Tab: String, CaseIterable { case activity = "活动", files = "文件", preferences = "自定义" }
    let model: DotSession
    @Binding var tab: Tab
    let busy: Bool
    let close: () -> Void
    let locate: (Int) -> Void
    let export: (DotArtifact) -> Void
    let choose: (DotPanel) -> Void
    let older: () -> Void
    @Environment(\.deskStyle) private var style
    @Environment(\.verticalSizeClass) private var height

    var body: some View {
        VStack(spacing:8) {
            HStack {
                DotMark()
                Text("PaDot").font(.headline).foregroundStyle(style.ink)
                Spacer()
                Button(action:close) { Image(systemName:"xmark").iconButton("收起 PaDot 侧栏") }
                    .foregroundStyle(style.muted)
            }.padding(.top,height == .compact ? 0 : 8)
            Picker("PaDot 侧栏",selection:$tab) {
                ForEach(Tab.allCases,id:\.self) { item in Text(verbatim:item.rawValue).tag(item) }
            }.pickerStyle(.segmented)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:0) {
                    if tab == .preferences {
                        option("会话管理","bubble.left.and.bubble.right",.threads)
                        option("模型与预设","slider.horizontal.3",.choices)
                        option("服务授权","person.badge.key",.services)
                        option("Token 与费用","chart.bar",.economy)
                        option("用量与并发","gauge.with.dots.needle.33percent",.usage)
                        option("定时任务","calendar.badge.clock",.schedules)
                    } else { entries }
                }.padding(.bottom,14)
            }.id(tab)
        }
        .padding(.horizontal,14).background(style.panel)
        .overlay(alignment:.leading) { style.line.frame(width:1) }
        .accessibilityAction(.escape) { close() }
    }

    @ViewBuilder private var entries: some View {
        let groups = tab == .activity ? model.index.activity : model.index.files
        if groups.isEmpty {
            if model.loading { ProgressView().frame(maxWidth:.infinity).padding() }
            else {
                Label(tab == .activity ? "暂无活动" : "暂无文件",systemImage:tab == .activity ? "clock" : "folder")
                    .foregroundStyle(style.muted).frame(maxWidth:.infinity).padding(.vertical,36)
            }
        }
        ForEach(groups) { group in
            Text(verbatim:dotDay(group.id)).font(.subheadline.bold()).foregroundStyle(style.muted)
                .padding(.top,17).padding(.bottom,4).accessibilityAddTraits(.isHeader)
            ForEach(group.rows) { row in
                if tab == .activity {
                    activity(row)
                } else {
                    ForEach(row.last.task.artifacts) { file in
                        Button { export(file) } label: {
                            tile(icon:symbol(file),title:file.name,detail:sizeText(file.size),
                                 stamp:row.stamp,failed:false)
                        }.buttonStyle(.plain).disabled(busy)
                        .accessibilityHint("存储到文件")
                        Divider()
                    }
                }
            }
        }
        if model.more {
            Button("加载更早记录",action:older).frame(maxWidth:.infinity,minHeight:44).disabled(model.loading)
        }
    }

    private func symbol(_ file: DotArtifact) -> String {
        switch (file.name as NSString).pathExtension.lowercased() {
        case "jpg","jpeg","png","webp","heic": return "photo"
        default: return "doc.text"
        }
    }

    @ViewBuilder private func activity(_ row: DotRoomIndex.Activity) -> some View {
        let task = row.last.task
        let icon = task.artifacts.first.map(symbol) ?? (task.reference_name != nil ? "folder" :
                      (task.status == "done" ? "sparkles" : "clock"))
        let detail = row.detail
        let text = DotTask.label(task.status) + (detail.isEmpty ? "" : " · " + detail)
        Button { locate(row.first.id) } label: {
            tile(icon:icon,title:row.title,detail:text,stamp:row.stamp,failed:task.status == "failed")
        }.buttonStyle(.plain).accessibilityHint("定位到对话中的任务")
        Divider()
    }

    private func tile(icon: String,title: String,detail: String,stamp: Int,failed: Bool) -> some View {
        HStack(spacing:10) {
            Image(systemName:icon).foregroundStyle(failed ? style.warning : style.accent)
                .frame(width:36,height:40).background(style.cardHi,in:RoundedRectangle(cornerRadius:11))
                .accessibilityHidden(true)
            VStack(alignment:.leading,spacing:4) {
                HStack(spacing:4) {
                    Text(verbatim:title).font(.subheadline.bold()).lineLimit(1)
                        .truncationMode(tab == .files ? .middle : .tail).foregroundStyle(style.ink)
                    Spacer(minLength:0)
                    Text(Date(timeIntervalSince1970:Double(stamp)),style:.time)
                        .font(.caption2).foregroundStyle(style.muted).lineLimit(1)
                }
                Text(verbatim:detail).lineLimit(2).font(.footnote).foregroundStyle(style.muted)
            }
        }.padding(.vertical,12).contentShape(Rectangle())
    }

    @ViewBuilder private func option(_ title: String,_ icon: String,_ panel: DotPanel) -> some View {
        Button { choose(panel) } label: {
            HStack {
                Image(systemName:icon).foregroundStyle(style.accent).frame(width:28)
                Text(verbatim:title).foregroundStyle(style.ink)
                Spacer()
                Image(systemName:"chevron.right").font(.caption).foregroundStyle(style.muted)
            }.frame(minHeight:54).contentShape(Rectangle())
        }.buttonStyle(.plain)
        Divider()
    }
}
