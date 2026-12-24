import Foundation

func testPetiteReplies() throws {
    typealias Feed = PetiteReplies
    let scope = Feed.Scope(device:"desktop",project:"app",session:"one")
    let first = Feed.Key(scope:scope,taskID:"a")
    let second = Feed.Key(scope:scope,taskID:"b")
    func job(_ id: String, _ status: String = "executing", _ result: String = "",
             session: String = "one", text: String = "hello") throws -> PetiteWorkspace.Job {
        let fields: [String:Any] = ["id":id,"device_id":"desktop","project_id":"app","session_id":session,
                                    "status":status,"text":text,"result":result,"question_id":"",
                                    "temporary":false,"created_at":100]
        return try JSONDecoder().decode(PetiteWorkspace.Job.self,from:JSONSerialization.data(withJSONObject:fields))
    }
    func event(_ id: Int, _ kind: String, _ title: String = "", _ text: String = "", _ status: String = "executing") -> PetiteTrace {
        PetiteTrace(id:id,created_at:101,kind:kind,title:title,text:text,status:status)
    }
    func row(_ id: Int, _ ref: String, _ role: String, _ text: String, _ steps: [PetiteTrace]? = nil) -> Feed.Message {
        Feed.Message(id:id,role:role,text:text,ref:ref,created_at:101,quote:nil,attachments:nil,trace:steps)
    }

    var feed = Feed()
    let a = try job("a"), b = try job("b",text:"another")
    feed.sync(scope:scope,jobs:[a,b],history:[])
    try expect(feed.watching == [first,second])
    let ids = feed.items.map(\.id)
    try expect(ids == ["prompt-a","reply-a","prompt-b","reply-b"])
    try expect(!feed.append([event(99,"reply_delta","0","other")],
                            for:Feed.Key(scope:.init(device:"laptop",project:"app",session:"one"),taskID:"a")))
    try expect(!feed.append([event(99,"reply_delta","0","other")],
                            for:Feed.Key(scope:.init(device:"desktop",project:"other",session:"one"),taskID:"a")))
    feed.append([event(25,"reply_delta","3","文"),event(11,"reply_start"),
                 event(10,"progress","准备"),event(21,"tool","查阅")],for:first)
    try expect(feed.items[1].message.text.isEmpty && feed.after(first) == 25)
    feed.append([event(11,"reply_delta","0","B")],for:second)
    feed.append([event(12,"reply_delta","0","中🙂"),event(12,"reply_delta","0","重复"),
                 event(26,"reply_delta","1","🙂文!"),event(27,"reply_delta","-1","错"),
                 event(28,"reply_delta","04","错"),event(29,"reply_delta","4194304","错")],for:first)
    try expect(feed.items[1].message.text == "中🙂文!" && feed.items[3].message.text == "B")
    try expect(feed.items[1].message.trace?.map(\.kind) == ["progress","tool"])
    try expect(feed.after(first) == 29 && feed.after(second) == 11)
    let done = try job("a","done","中🙂")
    feed.sync(scope:scope,jobs:[done,b],history:[])
    try expect(feed.items[1].message.text == "中🙂文!" && !feed.items[1].live && feed.items[3].live)
    try expect(feed.watching == [second])
    let prompt = row(1,"prompt-a","user","hello")
    let answer = row(2,"reply-a","assistant","正式")
    let part = row(3,"reply-a-part-2","assistant","回复")
    let part3 = row(4,"reply-a-part-3","assistant","。")
    feed.sync(scope:scope,jobs:[done,b],history:[prompt,answer,part,part3])
    try expect(feed.items.map(\.id) == ids && feed.items[1].message.text == "正式回复。")
    try expect(feed.items[1].message.id == 2 && !feed.items[1].provisional)
    try expect(!feed.append([event(30,"reply_delta","0","迟到")],for:first))
    feed.append([event(40,"status","","","done")],for:second)
    try expect(feed.items[1].message.trace?.count == 2 && feed.ended(second))
    try expect(feed.watching.isEmpty)
    try expect(Feed.joinParts([part,part3]).first?.id == 3)
    let oldNumbering = row(5,"reply-a-part-1","assistant","回复")
    try expect(Feed.joinParts([answer,oldNumbering]).first?.text == "正式回复")
    try expect(Feed.joinParts([answer,part3]).count == 2)

    // The first task can run before a new session is assigned.
    let fresh = Feed.Scope(device:"desktop",project:"app",session:"")
    let waiting = Feed.Key(scope:fresh,taskID:"new")
    feed.sync(scope:fresh,jobs:[try job("new",session:"")],history:[])
    feed.append([event(1,"reply_delta","0","先到")],for:waiting)
    feed.sync(scope:scope,jobs:[try job("new")],history:[])
    try expect(feed.items.last?.message.text == "先到")
    try expect(!feed.append([event(2,"reply_delta","2","旧轮询")],for:waiting))
    let committed = row(9,"reply-new","assistant","最终",[event(1,"reply_start"),event(2,"tool","保存")])
    feed.sync(scope:scope,jobs:[try job("new")],history:[committed])
    try expect(feed.items.count == 1 && feed.items[0].message.trace?.first?.kind == "tool")
    try expect(feed.watching.isEmpty && feed.items[0].message.text == "最终")

    var legacy = Feed()
    let before = [row(1,"old-user","user","hello"),row(2,"old-reply","assistant","上轮")]
    var fast = Feed()
    fast.sync(scope:scope,jobs:[done],history:before)
    try expect(fast.watching.isEmpty && fast.items.last?.message.text == "中🙂")
    fast.sync(scope:scope,jobs:[done],history:before + [row(3,"prompt-a","user","hello"),row(4,"reply-a","assistant","正式")])
    try expect(fast.items.count == 4 && fast.items.last?.id == "reply-a" && fast.items.last?.message.text == "正式")
    legacy.sync(scope:scope,jobs:[a],history:before)
    legacy.append([event(3,"tool","查阅")],for:first)
    let older = before + [row(3,"random-id","user","hello"),row(4,"random-answer","assistant","这轮")]
    legacy.sync(scope:scope,jobs:[done],history:older)
    try expect(legacy.items.count == 4 && legacy.items[1].message.text == "上轮")
    try expect(legacy.items[3].id == "reply-a" && legacy.items[3].message.trace?.count == 1)
    try expect(legacy.watching.isEmpty)
    let other = Feed.Scope(device:"desktop",project:"app",session:"two")
    legacy.sync(scope:other,jobs:[a],history:[])
    try expect(legacy.items.isEmpty && legacy.watching.isEmpty)
    print("PASS Petite parallel UTF-16 streams, stable history handoff, retained progress, legacy pairing and multipart replies")
}
