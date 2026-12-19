import Foundation

private struct BlockedRTC: ArchiveTransport {
    let error: PaError
    var duringOpen = true
    var suspend = false
    func exchange(_ request:ArchiveRequest,packet:Data?,expected:Int,fastFallback:Bool) async throws -> Data {
        if suspend { try await Task.sleep(for:.seconds(10)) }
        if duringOpen, let reason = ArchiveUnavailable(error) { throw reason }
        throw error
    }
}

private actor SmallFixture: ControlTransport, SmallFileTransport {
    let file: Manifest
    let owner: String
    var calls = 0
    var payload: Data?
    enum Fault { case none, digest, aead, denied }
    var fault = Fault.none
    init(file:Manifest,owner:String) { self.file = file; self.owner = owner }
    func set(_ fault:Fault) { self.fault = fault }
    func send(method:String,path:String,token:String?,body:Data?) async throws -> (Int,Data) {
        guard path == "/transfers" || path == "/transfers/\(file.id)" || path == "/transfers/\(file.id)/commit"
        else { throw PaError.mismatch }
        let committed = path != "/transfers"
        let item = Transfer(id:file.id,from:owner,to:owner,size:file.size,chunk_size:Wire.chunk,chunks:1,
                            received:committed ? [0] : [],state:committed ? "committed" : "uploading",
                            created_at:Wire.now,message_id:nil)
        return (200,try JSONEncoder().encode(item))
    }
    func smallFile(_ id:String,token:String,packet:Data?,digest:String) async throws -> (Int,Data,String) {
        guard file.id == id, Wire.isDigest(token) else { throw PaError.mismatch }
        calls += 1
        if fault == .denied { return (403,Data(),"") }
        if let packet {
            guard packet.count == SmallFallback.maxBytes + Wire.overhead,
                  Crypto.digest(packet) == digest else { throw PaError.mismatch }
            payload = packet
            return (200,Data(#"{"ok":true}"#.utf8),"")
        }
        guard var data = payload else { throw PaError.mismatch }
        if fault == .aead { data[51] ^= 1 }
        return (200,data,fault == .digest ? Crypto.digest(Data()) : Crypto.digest(data))
    }
}

func testSmallFallback(_ root: URL) async throws {
    try await openArchiveChannel(fastFallback:true) {}
    do {
        try await openArchiveChannel(fastFallback:true,budget:.milliseconds(15)) {
            try await Task.sleep(for:.seconds(1))
        }
        throw CheckFailure(line:#line)
    } catch PaError.timedOut {}
    try await openArchiveChannel(fastFallback:false,budget:.milliseconds(1)) {
        try await Task.sleep(for:.milliseconds(8))
    }
    do {
        try await openArchiveChannel(fastFallback:true) { throw PaError.noAccess }
        throw CheckFailure(line:#line)
    } catch PaError.noAccess {}
    let owner = Wire.id(), size = SmallFallback.maxBytes
    let source = try ArchiveStore(base:root.appendingPathComponent("fallback-source"))
    let target = try ArchiveStore(base:root.appendingPathComponent("fallback-target"))
    let url = root.appendingPathComponent("边界值.bin")
    let data = Data(repeating:71,count:size)
    try data.write(to:url)
    let file = try source.prepare(source:url,id:Wire.id())
    let endpoint = SmallFixture(file:file,owner:owner)
    let api = try API(endpoint).authenticated(Crypto.digest(Data("fixture".utf8)))
    let blocked = BlockedRTC(error:.timedOut)
    try expect(SmallFallback.eligible(file,kind:.file,index:0,advertised:size))
    try expect(!SmallFallback.eligible(file,kind:.video,index:0,advertised:size))
    try expect(!SmallFallback.eligible(file,kind:.image,index:1,advertised:size))
    try expect(!SmallFallback.eligible(file,kind:.file,index:0,advertised:nil))
    try expect(!SmallFallback.eligible(file,kind:.file,index:0,advertised:size+1))
    let folder = root.appendingPathComponent("media")
    try Paths.folder(folder)
    try Data([1]).write(to:folder.appendingPathComponent("short.MP4"))
    let movie = try source.prepare(source:folder,id:Wire.id())
    try expect(!SmallFallback.eligible(movie,kind:.folder,index:0,advertised:size))
    var oversized = data
    oversized.append(0)
    try oversized.write(to:url)
    let large = try source.prepare(source:url,id:Wire.id())
    try expect(!SmallFallback.eligible(large,kind:.file,index:0,advertised:size))
    try expect(ArchiveUnavailable(CancellationError()) == nil && ArchiveUnavailable(PaError.mismatch) == nil)
    for reason in [PaError.api(401,"auth"),.api(403,"denied"),.mismatch,.noAccess,.api(404,"missing")] {
        let path = TransferPipeline(api:api,link:BlockedRTC(error:reason),store:source,smallFileBytes:size)
        do { try await path.upload(file,sender:owner,to:owner) { _ in }; throw CheckFailure(line:#line) }
        catch let error as PaError { try expect(error == reason) }
    }
    let unknownAck = TransferPipeline(api:api,link:BlockedRTC(error:.disconnected,duringOpen:false),
                                      store:source,smallFileBytes:size)
    do { try await unknownAck.upload(file,sender:owner,to:owner) { _ in }; throw CheckFailure(line:#line) }
    catch PaError.disconnected {}
    let waiting = TransferPipeline(api:api,link:BlockedRTC(error:.timedOut,suspend:true),store:source,smallFileBytes:size)
    let pause = Task { try await waiting.upload(file,sender:owner,to:owner) { _ in } }
    try await Task.sleep(for:.milliseconds(10))
    pause.cancel()
    do { try await pause.value; throw CheckFailure(line:#line) } catch is CancellationError {}
    let use = TransferPipeline(api:api,link:blocked,store:source,smallFileBytes:size)
    do { try await use.upload(file,sender:owner,to:owner,kind:.video) { _ in }; throw CheckFailure(line:#line) }
    catch PaError.timedOut {}
    let bypassed = await endpoint.calls
    try expect(bypassed == 0)
    try await use.upload(file,sender:owner,to:owner,kind:.file) { _ in }
    let read = TransferPipeline(api:api,link:blocked,store:target,smallFileBytes:size)
    for error in [SmallFixture.Fault.digest,.aead,.denied] {
        await endpoint.set(error)
        do { try await read.download(file,sender:owner,to:owner) { _ in }; throw CheckFailure(line:#line) }
        catch let failure as PaError {
            try expect(failure == (error == .denied ? .api(403,"archive") : .mismatch))
        }
        try expect(!target.hasPacket(file,index:0))
    }
    await endpoint.set(.none)
    try await read.download(file,sender:owner,to:owner) { _ in }
    let exported = try target.export(file)
    defer { target.release(exported) }
    try expect(try Data(contentsOf:exported) == data)
    print("PASS bounded HTTPS fallback, fail closed on denial, invalid SHA/AEAD, pause, video, oversized and late PUT")
}

func fallbackIntegration(_ root: URL,pipe:TestHarness,from:String,to:String,aAPI:API,bAPI:API) async throws {
    let size = SmallFallback.maxBytes
    let source = try ArchiveStore(base:root.appendingPathComponent("small-up"))
    let target = try ArchiveStore(base:root.appendingPathComponent("small-down"))
    let url = root.appendingPathComponent("two-megabytes.png")
    let content = Data(repeating:114,count:size)
    try content.write(to:url)
    let file = try source.prepare(source:url,id:Wire.id())
    let upload = TransferPipeline(api:aAPI,link:BlockedRTC(error:.timedOut),store:source,smallFileBytes:size)
    let download = TransferPipeline(api:bAPI,link:BlockedRTC(error:.disconnected),store:target,smallFileBytes:size)
    try await upload.upload(file,sender:from,to:to,kind:.image) { _ in }
    try await download.download(file,sender:from,to:to,kind:.image) { _ in }
    let exported = try target.export(file)
    defer { target.release(exported) }
    try expect(try Data(contentsOf:exported) == content)
    let calls = await pipe.fallbackCalls
    try expect(calls == 2)
    try await aAPI.remove(file.id)
}
