import Foundation

// Only the Apple RTC transport is substituted here. A fresh loopback PaCore
// authorizes every offer, ticket, session, encrypted archive and file grant.
private enum OfferCase: String, CaseIterable {
    case direct, immediate, declined, cancelled, empty, forged, interrupted, restart, overQuota
    case offline, multiple, denied, queueLarge, backgroundTimeout, backgroundSmall
}

private struct BlockedOfferPath: ArchiveTransport {
    func exchange(_ request: ArchiveRequest, packet: Data?, expected: Int, fastFallback: Bool) async throws -> Data {
        throw ArchiveUnavailable(PaError.disconnected)!
    }
}

private actor StalledCopy: ArchiveTransport {
    var began = false
    var released = false
    func release() { released = true }
    func exchange(_ request: ArchiveRequest, packet: Data?, expected: Int, fastFallback: Bool) async throws -> Data {
        began = true
        guard !fastFallback, request.op == "PUT" else { throw PaError.mismatch }
        while !released { try await Task.sleep(for:.milliseconds(10)) }
        throw ArchiveUnavailable(PaError.timedOut)!
    }
}

/// Throw if the foreground link is used after a confirmed direct receipt.
private struct IsolatedCopyPath: ArchiveTransport {
    let secondary: any ArchiveTransport
    func backgroundLink() -> (any ArchiveTransport)? { secondary }
    func exchange(_ request: ArchiveRequest, packet: Data?, expected: Int, fastFallback: Bool) async throws -> Data {
        throw PaError.mismatch
    }
}

@MainActor
func offerIntegration(_ root: URL, pipe: TestHarness, sender: Account, key: Identity, api: API, drive: DriveKey,
                      receiver: Account, otherKey: Identity, otherAPI: API, sibling: API) async throws {
    for mode in OfferCase.allCases {
        let temp = root.appendingPathComponent("offers-" + mode.rawValue)
        try Paths.folder(temp)
        let a = sender.device, b = receiver.device
        let archive = TestArchive(pipe,sender.token!)
        let incoming = TestArchive(pipe,receiver.token!)
        let (up,down) = TestPipe.pair(mode == .forged ? .forged : (mode == .interrupted ? .interrupted : .normal))
        let source = try LocalVault(root:temp,me:a,identity:key)
        let target = try LocalVault(root:temp,me:b,identity:otherKey)
        let stalled = StalledCopy()
        func makeSender(block: Bool = false) -> TransferQueue {
            let link: any ArchiveTransport
            switch mode {
            case .backgroundTimeout: link = IsolatedCopyPath(secondary:stalled)
            case .backgroundSmall: link = IsolatedCopyPath(secondary:BlockedOfferPath())
            default: link = block ? BlockedOfferPath() : archive
            }
            let queue = TransferQueue(me:a,identity:key,api:api,vault:source,link:link,directFactory:{ requester in
                guard !requester else { throw PaError.mismatch }
                return up
            },smallFileBytes:SmallFallback.maxBytes,transferOffers:true)
            queue.drive = drive
            return queue
        }
        var send = makeSender(block:mode == .queueLarge)
        let receive = TransferQueue(me:b,identity:otherKey,api:otherAPI,vault:target,link:incoming,directFactory:{ requester in
            guard requester else { throw PaError.mismatch }
            return down
        },transferOffers:true)
        defer { send.shutdown(); receive.shutdown() }
        try await api.heartbeat(fileDirect:true)
        try await otherAPI.heartbeat(fileDirect:true)
        let left = Dictionary(uniqueKeysWithValues:try await api.devices().map { ($0.id,$0) })
        let right = Dictionary(uniqueKeysWithValues:try await otherAPI.devices().map { ($0.id,$0) })
        send.devices(left)
        receive.devices(right)
        send.setActive(true)
        receive.setActive(true)
        try expect(send.direct?.eligible(b.id) == false && receive.direct?.eligible(a.id) == false)
        func adjust(_ quota: Int, from old: Int, reset: Bool) async throws {
            let payload = try JSONSerialization.data(withJSONObject:[
                "quota_bytes":quota,"expected_quota_bytes":old,"reset":reset
            ] as [String:Any])
            let (code,_) = try await pipe.send(method:"POST",path:"/admin/users/\(a.user_id)/quota",
                                               token:receiver.token,body:payload)
            try expect(code == 200)
        }
        if mode == .overQuota { try await adjust(1_000_000,from:sender.user.quota_bytes,reset:false) }
        let size: Int
        switch mode {
        case .empty: size = 0
        case .overQuota: size = 1_000_001
        case .queueLarge, .backgroundTimeout: size = SmallFallback.maxBytes + 1
        case .backgroundSmall: size = SmallFallback.maxBytes
        case .multiple: size = Wire.chunk + 1
        default: size = 50_000
        }
        let bytes = Data(repeating:0x39,count:size)
        let url = temp.appendingPathComponent("测试文件 \(mode.rawValue).bin")
        try bytes.write(to:url)
        let initial = try await api.library()
        let sends = await pipe.sends
        let oldSignals = await pipe.signals
        let oldFallback = await pipe.fallbackCalls
        if mode == .restart { await pipe.loseNextOfferAck() }
        try await send.stage(for:b) { store,id in try store.prepare(source:url,id:id) }
        try expect(send.jobs.isEmpty && send.drafts(for:b).count == 1)
        let beforeTap = await pipe.sends
        try expect(sends == beforeTap)
        try await send.enqueueDraft(send.drafts(for:b)[0],to:b,caption:Draft(text:"文件留言"))
        guard let first = send.jobs.first else { throw CheckFailure(line:#line) }
        try await waitOffer { send.current == nil && (first.pending || first.phase == .failed) }
        if mode == .restart {
            try expect(first.phase == .retrying && first.ticket.offer == nil)
            send.shutdown()
            send = makeSender()
            try await send.restore()
            send.devices(left)
            send.setActive(true)
            try await waitOffer { send.current == nil && send.find(first.id)?.pending == true }
        }
        guard let task = send.find(first.id), let value = task.ticket.offer,
              let mid = task.ticket.message?.id else { throw CheckFailure(line:#line) }
        let id = task.id
        let plain = task.ticket.file
        let invitation = try await otherAPI.message(mid,history:true)
        let raw = try otherKey.read(invitation,me:b.id,peer:a)
        let pending = try await api.library()
        let posted = await pipe.sends
        let signals = await pipe.signals
        try expect(posted == sends + 1 && signals == oldSignals)
        try expect(raw.attachment == plain && raw.text == "文件留言" && invitation.offer?.id == id)
        try expect(value.stage == .waiting && !value.accepted && !value.delivered && value.peer_online)
        try expect(value.can_cloud == (mode != .overQuota))
        try expect(receive.jobs.isEmpty && !target.files.hasPacket(plain,index:0))
        try expect(initial.used_bytes == pending.used_bytes && initial.reserved_bytes == pending.reserved_bytes)
        let remote = try await api.transfer(id)
        try expect(remote.state == "offered" && remote.received.isEmpty && remote.message_id == mid)
        do { _ = try await sibling.fileOffer(id,action:.accept); throw CheckFailure(line:#line) }
        catch PaError.api(let code,_) where code == 403 || code == 404 {}
        if mode == .declined || mode == .cancelled || mode == .restart {
            if mode == .declined { try await receive.stopOffer(value) }
            else { try await send.stopOffer(value) }
            let latest = try await api.fileOffer(id)
            let reads = await incoming.gets, writes = await archive.puts
            try expect(latest.stage == (mode == .declined ? .declined : .cancelled))
            try expect(reads == 0 && writes == 0 && up.sent == 0)
            continue
        }
        if mode == .queueLarge {
            let before = await pipe.fallbackCalls
            try await send.sendNow(task)
            try await waitOffer { !task.phase.active && send.current == nil }
            let fallback = await pipe.fallbackCalls
            let uploading = try await api.transfer(id)
            try expect(task.phase == .retrying && before == fallback && uploading.state == "uploading")
            try expect(uploading.received.isEmpty && receive.jobs.isEmpty)
            send.pause(task)
            for _ in 0..<20 {
                if try await source.load(Ticket.self,.transfers,id)?.offerPaused == true { break }
                try await Task.sleep(for:.milliseconds(10))
            }
            send.shutdown()
            send = makeSender()
            try await send.restore()
            send.devices(left)
            send.setActive(true)
            guard let saved = send.find(id) else { throw CheckFailure(line:#line) }
            try expect(saved.phase == .paused && saved.ticket.offerPaused == true)
            send.resume(saved)
            try await waitOffer { !saved.busy }
            let delivered = try await api.fileOffer(id)
            let posts = await pipe.sends
            try expect(saved.phase == .done && delivered.stage == .cloud && !delivered.delivered && posts == sends+1)
            try await api.remove(id)
            continue
        }
        if mode == .immediate || mode == .offline {
            if mode == .offline {
                await pipe.reportOfflineOnce()
                send.setActive(false)
                send.devices(left)
                send.setActive(true)
            } else { try await send.sendNow(task) }
            try await waitOffer { !task.busy }
            let state = try await otherAPI.fileOffer(id)
            let reads = await incoming.gets
            try expect(task.phase == .done && state.stage == .cloud && !state.accepted && !state.delivered)
            try expect(reads == 0 && receive.jobs.isEmpty && !target.files.hasPacket(plain,index:0))
        }
        var posA = try await api.threads().event_cursor
        var posB = try await otherAPI.threads().event_cursor
        var frames = [String]()
        func pump(_ sending: Bool) async throws {
            let endpoint = sending ? api : otherAPI
            let queue = sending ? send : receive
            let page = try await endpoint.events(after:sending ? posA : posB,waitMS:0)
            for notice in page.events {
                if notice.type == "offer", notice.id == id { try await queue.offerChanged(notice) }
                if notice.type != "signal" { continue }
                let signal: SessionSignal
                if let inline = notice.signal { signal = inline }
                else { signal = try await endpoint.signal(notice.id) }
                let event = try FileSignal.read(notice,signal:signal,me:sending ? a : b,
                                                peer:sending ? b : a,identity:sending ? key : otherKey)
                try expect(signal.transfer_id == id && event.tid == id && event.mid == mid)
                var forged = signal
                forged.transfer_id = Wire.id()
                try reject {
                    _ = try FileSignal.read(notice,signal:forged,me:sending ? a : b,
                                            peer:sending ? b : a,identity:sending ? key : otherKey)
                }
                frames.append(event.t)
                await queue.receiveSignal(notice,envelope:signal)
            }
            if sending { posA = page.cursor } else { posB = page.cursor }
        }
        if mode == .denied { await pipe.denyNextGrant() }
        try await receive.download(task.ticket.item,sender:a.id,recipient:b.id,message:mid,offer:invitation.offer)
        guard let read = receive.find(id) else { throw CheckFailure(line:#line) }
        for _ in 0..<200 {
            try await Task.sleep(for:.milliseconds(35))
            try await pump(true)
            try await pump(false)
            if mode == .backgroundTimeout, await stalled.began, read.phase == .done { break }
            if read.phase == .failed || task.phase == .failed || (!read.busy && !task.busy) { break }
        }
        let reads = await incoming.gets, writes = await archive.puts
        let state = try await api.fileOffer(id)
        let count = await pipe.sends
        try expect(count == sends + 1)
        if mode == .forged || mode == .denied {
            try expect(read.phase == .failed && state.directNow && !state.delivered)
            try expect(reads == 0 && writes == 0 && !target.files.hasPacket(plain,index:0))
            if mode == .denied { try expect(frames.contains("end") && down.requested.isEmpty) }
            try await receive.stopOffer(state)
            continue
        }
        if mode == .backgroundTimeout {
            let started = await stalled.began
            try expect(started && read.phase == .done && state.delivered && state.accepted)
            try target.files.verify(plain)
            try expect(task.backgroundCopy && !task.attention && !task.showsProgress && task.localReady)
            try expect(send.current == nil && task.label == "对方已接收")
            // A following message must reach the other endpoint before the backup is released.
            try await send.upload(to:b) { store,id in try store.prepare(source:url,id:id) }
            guard let next = send.jobs.first, next.id != task.id else { throw CheckFailure(line:#line) }
            try await waitOffer { next.pending && send.current == nil }
            guard let nextState = next.ticket.offer else { throw CheckFailure(line:#line) }
            try expect(nextState.stage == .waiting)
            try await send.stopOffer(nextState)
            await stalled.release()
            try await waitOffer { task.phase == .retrying }
            let charged = await pipe.fallbackCalls
            try expect(charged == oldFallback && task.reason != nil && task.label == "对方已接收")
            try expect(!task.attention && task.backgroundCopy)
            send.pause(task)
            try expect(task.phase == .paused && task.localReady && task.label == "对方已接收")
            try await api.remove(id)
            continue
        }
        try expect(read.phase == .done && task.phase == .done && state.accepted && state.delivered)
        try expect(task.label == "对方已接收" && !task.backgroundCopy && !task.attention)
        try target.files.verify(plain)
        let saved = try target.files.export(plain)
        try expect(try Data(contentsOf:saved) == bytes)
        target.files.release(saved)
        if mode == .immediate || mode == .empty || mode == .offline {
            try expect(frames.isEmpty && down.requested.isEmpty)
        } else {
            try expect(frames.sorted() == ["answer","ice","ice","offer"] && down.requested == Array(0..<plain.chunks))
        }
        try expect(reads == ((mode == .immediate || mode == .offline || mode == .interrupted) ? 1 : 0))
        try expect(send.direct?.eligible(b.id) == false && receive.direct?.eligible(a.id) == false)
        if mode == .overQuota {
            let summary = try await api.library()
            try expect(state.stage == .received && !state.can_cloud && writes == 0 && !send.quotaFull)
            try expect(summary.reserved_bytes == initial.reserved_bytes && summary.used_bytes == initial.used_bytes)
            try await adjust(sender.user.quota_bytes,from:1_000_000,reset:true)
        } else {
            let calls = await pipe.fallbackCalls
            let offlineCopy = mode == .backgroundSmall
            try expect(state.stage == .cloud && writes == (offlineCopy ? 0 : plain.chunks))
            if offlineCopy { try expect(calls == oldFallback+1) }
            let entry = try await api.driveEntry(id)
            try expect(try drive.open(entry,expected:id) == task.ticket.item)
            try await api.remove(id)
        }
    }
}

@MainActor private func waitOffer(_ predicate: () -> Bool) async throws {
    for _ in 0..<400 {
        if predicate() { return }
        try await Task.sleep(for:.milliseconds(10))
    }
    throw PaError.timedOut
}
