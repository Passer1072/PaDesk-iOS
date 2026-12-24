import Foundation

func testMessagingParity() throws {
    let me = Wire.id(), peer = Wire.id(), id = Wire.id()
    func file(_ kind: Kind, _ name: String) -> DriveItem {
        let key = Wire.id()
        let manifest = Manifest(id:key,key:"",name:name,size:0,entries:[])
        return DriveItem(id:key,kind:kind,attachment:manifest)
    }
    let image = file(.file,"Test.HEIC"), voice = file(.voice,"语音.m4a")
    let video = file(.video,"recording.mov"), document = file(.file,"记录.docx")
    try expect(ChatFileFilter.images.includes(image))
    try expect(ChatFileFilter.videos.includes(file(.file,"clip.MP4")))
    try expect(ChatFileFilter.voice.includes(voice))
    try expect(ChatFileFilter.other.includes(document))
    for item in [image,voice,video,document] {
        try expect(ChatFileFilter.allCases.filter { $0.includes(item) }.count == 2)
    }
    try expect(FileSearch.matches(" heic ", item:image,devices:[]))
    try expect(FileSearch.matches("linux",item:nil,devices:["书房 Linux"]))
    try expect(FileSearch.matches("语音",item:voice,devices:[]))
    try expect(!FileSearch.matches("书房",item:document,devices:["卧室"]))

    var ticket = Ticket(upload:true,sender:me,recipient:peer,item:video,message:nil,entry:nil)
    try expect(TransferFilter.pending.includes(ticket,removed:false,backgroundCopy:false))
    try expect(!TransferFilter.pending.includes(ticket,removed:false,backgroundCopy:true))
    try expect(TransferFilter.unfinishedStorage.includes(ticket,removed:false,backgroundCopy:true))
    ticket.completed = true
    try expect(TransferFilter.media.includes(ticket,removed:false,backgroundCopy:false))
    try expect(!TransferFilter.files.includes(ticket,removed:false,backgroundCopy:false))
    try expect(!TransferFilter.cloud.includes(ticket,removed:true,backgroundCopy:false))
    ticket.offer = FileOffer(id:video.id,message_id:id,from:me,to:peer,size:0,stage:.received,
                             accepted:true,delivered:true,direct:false,can_cloud:false,peer_online:true,updated_at:1)
    try expect(!TransferFilter.cloud.includes(ticket,removed:false,backgroundCopy:false))

    let index = IndexRow(id:id,seq:7,from:me,to:peer,created_at:120,transfer_id:nil,read_at:nil,
                         retracted:false,archived:true,available:true,chat_bytes:800)
    let body = Payload(id:id,from:me,to:peer,kind:.text,text:"会议记录",quote:"Session 21")
    let cached = ChatRow(message:index.packet,body:body)
    func link(_ value: String) -> URL? {
        ChatRow(message:index.packet,body:Payload(id:id,from:me,to:peer,kind:.text,text:value)).browserLink
    }
    try expect(link(" https://example.org/abc ")?.host == "example.org")
    try expect(link("javascript:alert(1)") == nil && link("file:///tmp/demo") == nil)
    try expect(link("https://a@example.org/") == nil && link("https://example.org more") == nil)
    var filter = LocalSelection(peer:peer,since:100,until:130,kind:.text,minBytes:700,query:"session")
    try expect(filter.includes(cached,bytes:800))
    try expect(!filter.includes(cached,bytes:600))
    try expect(try filter.cloudRow(index,cached:cached,me:me)?.summary == "会议记录")
    try expect(try filter.cloudRow(index,cached:nil,me:me) == nil)
    var changed = index
    changed.original_from = Wire.id()
    try expect(try filter.cloudRow(changed,cached:cached,me:me) == nil)
    changed = index
    changed.chat_bytes = 300
    try expect(try filter.cloudRow(changed,cached:cached,me:me) == nil)
    try reject { _ = try filter.cloudScope() }
    try reject { _ = try LocalSelection(minBytes:1).cloudScope() }
    try reject { _ = try LocalSelection(kind:.voice).cloudScope() }
    try reject { _ = try LocalSelection(query:"普通").cloudScope() }
    try reject { _ = try LocalSelection(ids:[]).cloudScope() }
    try reject { _ = try LocalSelection(ids:Set((0..<41).map { _ in Wire.id() })).cloudScope() }
    filter.ids = [id]
    let exact = try filter.cloudScope()
    try expect(exact.ids == [id] && exact.peer == nil && exact.since == nil && exact.until == nil)
    let range = try LocalSelection(peer:peer,since:100,until:130).cloudScope()
    try expect(range.ids == nil && range.peer == peer && range.since == 100 && range.until == 130)
    print("PASS iOS conversation file filters, transfer storage, local-only search and bounded cloud cleanup")
}

