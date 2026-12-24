import SwiftUI
import UIKit

enum RowAction {
    case open, activate, quote, forward, copy, retract, remove, jump, browser, removeArchive
}

/// A native table keeps the first visible message's *pixel* offset when an older page is
/// prepended. SwiftUI still owns the bubble layout, context menus and accessibility actions.
struct MessageTable: UIViewRepresentable {
    let desk: Desk
    let model: History
    let rows: [ChatRow]
    let style: Style
    let jumpID: String?
    @Binding var showLatest: Bool
    let act: (RowAction,ChatRow) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context:Context) -> UITableView {
        let table = UITableView(frame:.zero,style:.plain)
        table.backgroundColor = .clear
        table.keyboardDismissMode = .interactive
        table.separatorStyle = .none
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 104
        table.contentInset = UIEdgeInsets(top:8,left:0,bottom:8,right:0)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.register(UITableViewCell.self,forCellReuseIdentifier:"message")
        return table
    }
    func updateUIView(_ table:UITableView, context:Context) { context.coordinator.apply(self,to:table) }
    static func dismantleUIView(_ uiView:UITableView,coordinator:Coordinator) {
        coordinator.parent.model.setVisible([])
        uiView.delegate = nil
        uiView.dataSource = nil
    }

    @MainActor final class Coordinator: NSObject, UITableViewDelegate, UITableViewDataSource {
        var parent: MessageTable
        private var values: [ChatRow] = []
        private var applying = false
        private var lastJump: String?
        private var lastQuery = ""
        private var earlierRequested = false
        init(_ parent:MessageTable) { self.parent = parent }

        func tableView(_ tableView:UITableView,numberOfRowsInSection section:Int) -> Int { values.count }
        func tableView(_ tableView:UITableView,cellForRowAt indexPath:IndexPath) -> UITableViewCell {
            let cell = tableView.dequeueReusableCell(withIdentifier:"message",for:indexPath)
            let model = values[indexPath.row], desk = parent.desk, style = parent.style, act = parent.act
            cell.selectionStyle = .none
            cell.backgroundColor = .clear
            cell.contentConfiguration = UIHostingConfiguration {
                Bubble(desk:desk,row:model,act:act).id(model.id)
                    .environment(\.deskStyle,style).tint(style.accent)
            }.margins(.vertical,4).margins(.horizontal,12)
            return cell
        }

        private func visible(_ table:UITableView) {
            guard !applying else { return }
            let ids = (table.indexPathsForVisibleRows ?? []).compactMap { path -> String? in
                guard values.indices.contains(path.row) else { return nil }
                let rect = table.rectForRow(at:path)
                let intersection = table.bounds.intersection(rect)
                return intersection.height >= min(36,rect.height * 0.5) ? values[path.row].id : nil
            }
            parent.model.setVisible(Set(ids))
            let away = table.contentSize.height - table.bounds.maxY > max(table.bounds.height * 0.6,120)
            if parent.showLatest != away { parent.showLatest = away }
        }
        func scrollViewDidScroll(_ scrollView:UIScrollView) {
            guard let table = scrollView as? UITableView, !applying else { return }
            visible(table)
            guard (table.isDragging || table.isDecelerating), table.contentOffset.y <= 180,
                  !earlierRequested, parent.model.hasEarlier, !parent.model.loading,
                  parent.model.query.isEmpty else { return }
            earlierRequested = true
            let model = parent.model
            Task { [weak self] in
                await model.load(older:true)
                self?.earlierRequested = false
            }
        }
        func apply(_ next:MessageTable,to table:UITableView) {
            let old = values
            let changedStyle = next.style != parent.style
            let searchChanged = next.model.query != lastQuery
            let jump = next.jumpID != lastJump ? next.jumpID : nil
            lastQuery = next.model.query
            lastJump = next.jumpID
            parent = next
            // A compatible client may add a thumbnail later. Manifest equality intentionally
            // ignores it for file transfers, but the visible row needs to be refreshed.
            func same(_ a: ChatRow, _ b: ChatRow) -> Bool {
                a == b && a.body?.attachment?.thumb == b.body?.attachment?.thumb
            }
            guard !old.elementsEqual(next.rows,by:same) || changedStyle || jump != nil || searchChanged else { return }

            let firstPath = table.indexPathsForVisibleRows?.min()
            var anchor: (id:String, offset:CGFloat)?
            if let path = firstPath, old.indices.contains(path.row) {
                anchor = (old[path.row].id,table.rectForRow(at:path).minY - table.contentOffset.y)
            }
            let nearEnd = table.contentSize.height - table.bounds.height - table.contentOffset.y < 90
            let initial = old.isEmpty && !next.rows.isEmpty
            let prepended = !initial && next.rows.count > old.count &&
                (next.rows.first?.message.seq ?? 0) < (old.first?.message.seq ?? 0)
            applying = true
            values = next.rows
            UIView.performWithoutAnimation {
                if !changedStyle && old.count == values.count && zip(old,values).allSatisfy({ $0.id == $1.id }) {
                    let dirty = old.indices.filter { !same(old[$0],values[$0]) }.map { IndexPath(row:$0,section:0) }
                    if !dirty.isEmpty { table.reloadRows(at:dirty,with:.none) }
                } else { table.reloadData() }
                table.layoutIfNeeded()
                if let jump, let index = values.firstIndex(where: { $0.id == jump }) {
                    table.scrollToRow(at:IndexPath(row:index,section:0),at:index == values.count-1 ? .bottom : .middle,
                                      animated:false)
                } else if !values.isEmpty && (initial || searchChanged || (!prepended && nearEnd)) {
                    table.scrollToRow(at:IndexPath(row:values.count-1,section:0),at:.bottom,animated:false)
                } else if let anchor, let index = values.firstIndex(where: { $0.id == anchor.id }) {
                    let y = table.rectForRow(at:IndexPath(row:index,section:0)).minY - anchor.offset
                    table.setContentOffset(CGPoint(x:0,y:y),animated:false)
                }
            }
            applying = false
            DispatchQueue.main.async { [weak table,weak self] in
                guard let table,let self else { return }
                // Switching from a file grid to its original message creates
                // a fresh table. A deferred scroll-to-bottom must not undo it.
                if initial, jump == nil, self.lastJump == nil, !self.values.isEmpty, !table.isDragging {
                    table.scrollToRow(at:IndexPath(row:self.values.count - 1,section:0),at:.bottom,animated:false)
                }
                self.visible(table)
            }
        }
    }
}

private struct Bubble: View {
    let desk: Desk
    let row: ChatRow
    let act: (RowAction,ChatRow) -> Void
    @Environment(\.deskStyle) private var style
    @Environment(\.verticalSizeClass) private var verticalSize
    private var mine: Bool { row.message.from == desk.me.id }
    private var attachment: Bool { row.body?.attachment != nil }
    private var ink: Color { style.ink }
    var body: some View {
        if row.message.retracted {
            Text("消息已撤回").font(.subheadline).foregroundStyle(style.muted)
                .frame(maxWidth:.infinity,minHeight:40)
        } else {
            HStack(alignment:.bottom,spacing:4) {
                if mine {
                    Spacer(minLength:18)
                    if !attachment { menu }
                }
                VStack(alignment:.leading,spacing:7) {
                    if let body = row.body {
                        if let quote = body.quote, !quote.isEmpty {
                            Button { act(.jump,row) } label: {
                                HStack(spacing:8) {
                                    Capsule().fill(ink.opacity(0.55)).frame(width:3)
                                    Text(verbatim:quote).lineLimit(3).multilineTextAlignment(.leading)
                                }.frame(minHeight:44)
                            }.buttonStyle(.plain)
                        }
                        if let file = AttachmentRef(row) {
                            let offer = file.current(desk.queue)
                            let local = file.item.localPhoto(in:desk.queue)
                            let photo = local || file.item.inlineThumb != nil
                            Button { act(.activate,row) } label: {
                                VStack(alignment:.leading,spacing:5) {
                                    if photo {
                                        Thumbnail(desk:desk,item:file.item,height:verticalSize == .compact ? 122 : 180,
                                                  hideOnFailure:true)
                                    } else {
                                        FileCard(desk:desk,item:file.item,thumbnailCaption:false,offer:offer)
                                    }
                                }
                                .frame(maxWidth:photo ? 270 : nil,alignment:.leading)
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            .accessibilityHint(Text(verbatim:file.tap(in:desk.queue).rawValue))
                            .accessibilityAction(named:Text("查看附件")) { act(.open,row) }
                            if let offer {
                                OfferButtons(queue:desk.queue,value:offer,file:file)
                            }
                        }
                        if !body.text.isEmpty { Text(verbatim:body.text).textSelection(.enabled) }
                    } else { Label("内容校验失败",systemImage:"exclamationmark.shield") }
                    HStack(spacing:4) {
                        Text(verbatim:moment(row.message.created_at))
                        if mine { Text(row.message.read_at == nil ? "已发送" : "已读") }
                        if row.message.archived == true {
                            Image(systemName:"checkmark.icloud").accessibilityLabel("云端已同步")
                        } else if row.message.archive_state == "pending" {
                            Image(systemName:"icloud.and.arrow.up").accessibilityLabel("待同步")
                        } else if row.message.archived == false {
                            Image(systemName:"icloud.slash").accessibilityLabel("仅本机保留")
                        }
                    }.font(.caption).foregroundStyle(ink.opacity(0.8))
                }
                .padding(.horizontal,13).padding(.vertical,10)
                .foregroundStyle(ink)
                .background(
                    mine ? style.outgoing : style.incoming,
                    in: UnevenRoundedRectangle(
                        topLeadingRadius: style.bubble,
                        bottomLeadingRadius: mine ? style.bubble : 6,
                        bottomTrailingRadius: mine ? 6 : style.bubble,
                        topTrailingRadius: style.bubble,
                        style: .continuous
                    )
                )
                .overlay(
                    UnevenRoundedRectangle(
                        topLeadingRadius: style.bubble,
                        bottomLeadingRadius: mine ? style.bubble : 6,
                        bottomTrailingRadius: mine ? 6 : style.bubble,
                        topTrailingRadius: style.bubble,
                        style: .continuous
                    ).stroke(mine ? style.outBorder : style.inBorder, lineWidth: 1)
                )
                .contextMenu { actions }
                .accessibilityActions { actions }
                if !mine {
                    if !attachment { menu }
                    Spacer(minLength:18)
                }
            }
        }
    }
    private var menu: some View {
        Menu { actions } label: {
            Image(systemName:"ellipsis").foregroundStyle(style.muted).iconButton("消息操作")
        }
    }
    @ViewBuilder private var actions: some View {
        if let body = row.body {
            Button("复制",systemImage:"doc.on.doc") { act(.copy,row) }
            if row.browserLink != nil {
                Button("用浏览器打开链接",systemImage:"safari") { act(.browser,row) }
            }
            Button("引用",systemImage:"arrowshape.turn.up.left") { act(.quote,row) }
            Button("转发",systemImage:"arrowshape.turn.up.right") { act(.forward,row) }
            if body.attachment != nil { Button("查看附件",systemImage:"doc") { act(.open,row) } }
            if mine, let file = body.attachment, let job = desk.queue.find(file.id), job.ticket.file == file,
               job.canRemoveArchive(sender:desk.me.id) {
                Button("删除云端副本",systemImage:"icloud.slash",role:.destructive) { act(.removeArchive,row) }
            }
        }
        if mine { Button("撤回",systemImage:"arrow.uturn.backward",role:.destructive) { act(.retract,row) } }
        Button("本机删除",systemImage:"trash",role:.destructive) { act(.remove,row) }
    }
}
