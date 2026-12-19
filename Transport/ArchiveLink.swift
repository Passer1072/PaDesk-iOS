import Foundation

/// A failure discards the entire channel. The job resumes only after re-querying acknowledged slots.
actor ArchiveLink: ArchiveTransport {
    private let api: API
    private var line: RTCLine?
    private var busy = false
    private var idle: Task<Void, Never>?

    init(api: API) { self.api = api }

    nonisolated func backgroundLink() -> (any ArchiveTransport)? { ArchiveLink(api:api) }

    func stop() async { disconnect() }
    private func disconnect() {
        idle?.cancel()
        idle = nil
        line?.close()
        line = nil
    }

    private func open(fastFallback: Bool) async throws -> RTCLine {
        if let line, line.isOpen { return line }
        disconnect()
        let link = try RTCLine(remote: false)
        line = link
        // Trickle both ways so a slow STUN server cannot stall a local connection.
        // Only race setup. Once a GET/PUT has begun its acknowledgement is authoritative.
        let api = self.api
        try await openArchiveChannel(fastFallback:fastFallback) { try await link.connectBridge(api) }
        guard self.line === link, link.isOpen else { throw PaError.disconnected }
        return link
    }

    func exchange(_ request: ArchiveRequest, packet: Data?, expected: Int, fastFallback: Bool) async throws -> Data {
        guard !busy else { throw PaError.invalid("其他文件正在传输") }
        busy = true
        idle?.cancel()
        defer { busy = false }
        do {
            let link: RTCLine
            do { link = try await open(fastFallback:fastFallback) }
            catch {
                try Task.checkCancellation()
                if let unavailable = ArchiveUnavailable(error) { throw unavailable }
                throw error
            }
            try Task.checkCancellation()
            let header = try JSONEncoder().encode(request)
            try link.send(header, on: .archive)
            if let packet { try await link.sendPacket(packet) }
            let result = try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    var response = try ArchiveDecoder(expected: expected)
                    for try await frame in link.frames {
                        try Task.checkCancellation()
                        guard frame.channel == .archive else { throw PaError.mismatch }
                        if let packet = try response.feed(frame.data, binary: frame.binary) { return packet }
                    }
                    throw PaError.disconnected
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(90))
                    throw PaError.timedOut
                }
                defer { group.cancelAll() }
                guard let data = try await group.next() else { throw PaError.disconnected }
                return data
            }
            idle = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(70)) } catch { return }
                if !Task.isCancelled { await self?.stop() }
            }
            return result
        } catch {
            disconnect()
            throw error
        }
    }
}
