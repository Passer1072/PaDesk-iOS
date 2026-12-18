import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Intercept the user's Paste action only for actual file/image providers. Plain text, links,
/// replacement selections, Chinese marked text and undo continue through the native editor.
final class MessageTextView: UITextView {
    var accept: (([NSItemProvider]) -> Void)?
    private var attachmentTypes: [UTType] { [.fileURL,.folder,.image,.movie,.audio,.archive,.pdf] }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), isEditable, accept != nil {
            let board = UIPasteboard.general
            if board.hasImages || board.contains(pasteboardTypes:attachmentTypes.map(\.identifier)) { return true }
        }
        return super.canPerformAction(action,withSender:sender)
    }
    override func paste(_ sender: Any?) {
        guard isEditable, let accept else { super.paste(sender); return }
        let board = UIPasteboard.general
        guard board.hasImages || board.contains(pasteboardTypes:attachmentTypes.map(\.identifier)) else {
            super.paste(sender)
            return
        }
        let providers = board.itemProviders.filter { provider in
            attachmentTypes.contains { provider.hasItemConformingToTypeIdentifier($0.identifier) }
        }
        if providers.isEmpty { super.paste(sender) }
        else { accept(providers) }
    }
}

struct ComposerField: UIViewRepresentable {
    @Binding var value: String
    let focus: FocusState<Bool>.Binding
    let lines: Int
    let accept: ([NSItemProvider]) -> Void
    @Environment(\.deskStyle) private var style

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ComposerField
        init(_ parent:ComposerField) { self.parent = parent }
        func textViewDidBeginEditing(_ textView:UITextView) { parent.focus.wrappedValue = true }
        func textViewDidEndEditing(_ textView:UITextView) {
            parent.focus.wrappedValue = false
            if parent.value != textView.text { parent.value = textView.text }
        }
        func textViewDidChange(_ textView:UITextView) {
            guard textView.markedTextRange == nil else { return }
            parent.value = textView.text
            textView.invalidateIntrinsicContentSize()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context:Context) -> MessageTextView {
        let view = MessageTextView()
        view.delegate = context.coordinator
        view.isSelectable = true
        view.isEditable = true
        view.isScrollEnabled = true
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.accessibilityLabel = "消息"
        view.accessibilityIdentifier = "messageComposer"
        view.textContainer.lineFragmentPadding = 0
        view.textContainerInset = UIEdgeInsets(top:10,left:11,bottom:10,right:11)
        view.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        view.setContentHuggingPriority(.defaultLow,for:.horizontal)
        return view
    }
    func updateUIView(_ view:MessageTextView,context:Context) {
        context.coordinator.parent = self
        view.accept = accept
        view.textColor = UIColor(style.ink)
        view.tintColor = UIColor(style.accent)
        let font = UIFont.preferredFont(forTextStyle:.body)
        if view.font != font { view.font = font }
        if view.markedTextRange == nil, view.text != value { view.text = value }
        if focus.wrappedValue, !view.isFirstResponder, view.window != nil { view.becomeFirstResponder() }
        if !focus.wrappedValue, view.isFirstResponder { view.resignFirstResponder() }
    }
    func sizeThatFits(_ proposal:ProposedViewSize,uiView:MessageTextView,context:Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        let available = max(1,width)
        let content = uiView.sizeThatFits(CGSize(width:available,height:CGFloat.greatestFiniteMagnitude))
        let lineHeight = uiView.font?.lineHeight ?? 21
        let maximum = ceil(lineHeight * CGFloat(lines)) + 20
        return CGSize(width:available,height:max(44,min(maximum,ceil(content.height))))
    }
    static func dismantleUIView(_ uiView:MessageTextView,coordinator:Coordinator) {
        uiView.delegate = nil
        uiView.accept = nil
    }
}

struct StagedTray: View {
    let desk: Desk
    let device: Device
    let attachments: [StagedAttachment]
    let sending: Bool
    @Environment(\.deskStyle) private var style
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var selected: StagedAttachment?
    var body: some View {
        ScrollView(.horizontal,showsIndicators:false) {
            LazyHStack(spacing:8) {
                ForEach(attachments) { draft in
                    let file = draft.item.attachment
                    HStack(spacing:4) {
                        Button { selected = draft } label: {
                            HStack(spacing:8) {
                                Thumbnail(desk:desk,item:draft.item,height:40,staged:true).frame(width:40)
                                VStack(alignment:.leading,spacing:3) {
                                    Text(verbatim:file.name).font(.subheadline.weight(.medium)).lineLimit(1)
                                        .truncationMode(.middle).foregroundStyle(style.ink)
                                    Text(verbatim:"待发送 · \(sizeText(file.size))").font(.caption)
                                        .lineLimit(1).foregroundStyle(style.muted).minimumScaleFactor(0.8)
                                }.frame(maxWidth:.infinity,alignment:.leading)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel("预览 \(file.name)，\(sizeText(file.size))")
                        Button {
                            desk.perform { try await desk.queue.discardDraft(draft,peer:device) }
                        } label: {
                            Image(systemName:"xmark.circle.fill").foregroundStyle(style.muted).frame(width:44,height:44)
                        }
                        .buttonStyle(.plain).accessibilityLabel("移除 \(file.name)")
                        .disabled(sending || desk.queue.editing.contains(draft.id))
                    }
                    .padding(.leading,8).padding(.vertical,4)
                    .frame(width:textSize.isAccessibilitySize ? 250 : 222)
                    .background(style.paper,in:RoundedRectangle(cornerRadius:style.radius))
                }
            }.padding(.horizontal,6)
        }
        .fixedSize(horizontal:false,vertical:true)
        .accessibilityIdentifier("stagedAttachments")
        .sheet(item:$selected) { draft in
            NavigationStack {
                List {
                    if draft.item.kind == .image {
                        Thumbnail(desk:desk,item:draft.item,height:220,staged:true).listRowBackground(style.panel)
                    }
                    Section {
                        Text(verbatim:draft.item.attachment.name).font(.headline)
                        LabeledContent("类型",value:draft.item.kind.title)
                        LabeledContent("大小",value:sizeText(draft.item.attachment.size))
                        LabeledContent("接收设备",value:desk.target(device))
                    }.listRowBackground(style.panel)
                    if draft.item.attachment.isFolder {
                        Section("文件夹内容") {
                            ForEach(Array(draft.item.attachment.entries.enumerated()),id:\.offset) { _,entry in
                                Text(verbatim:entry.path).lineLimit(3).truncationMode(.middle)
                            }
                        }.listRowBackground(style.panel)
                    }
                }.page(style).navigationTitle("待发送").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement:.confirmationAction) { Button("完成") { selected = nil } } }
            }.presentationDetents([.medium,.large])
        }
    }
}
