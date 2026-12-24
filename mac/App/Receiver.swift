import Foundation

/// Waits for other devices and saves what they send. Each connection gets its own thread.
final class Receiver: @unchecked Sendable {
    enum Event {
        case progress(Int64)
        /// The connection dropped. The sender may pick it up again.
        case waiting
        case done(Received)
        case failed(String?)
    }

    struct Start {
        let id: String
        let address, name: String
        let title: String
        let bytes: Int64
    }

    /// A transfer that isn't finished. It outlives its connection, so it can resume.
    private final class Partial {
        let files: [Item]
        let folder: URL
        var file = 0
        var offset: Int64 = 0
        /// Held by the thread that is receiving.
        let busy = NSLock()
        var socket: Socket?
        /// Counts connections, so a timeout can tell whether the sender came back.
        var visits = 0

        init(files: [Item], folder: URL) { self.files = files; self.folder = folder }
        var bytes: Int64 { files[..<file].reduce(0) { $0 + $1.size } + offset }
    }

    /// Whether an address is one of your own devices. Called on a background thread.
    var isAllowed: (String) -> Bool = { _ in false }
    var hello: (String, Message) -> Message = { _, _ in Message(type: .hello) }
    var onStart: (Start) -> Void = { _ in }
    var onEvent: (String, Event) -> Void = { _, _ in }

    private let lock = NSLock()
    private var listener: Int32 = -1
    private var partials: [String: Partial] = [:]
    /// Finished or cancelled transfers, in case the sender missed the answer and asks again.
    private var ended: [String: Message.Kind] = [:]

    // MARK: Connections

    /// Other networks can't reach it, because it listens only on the Tailscale address.
    func listen(on address: String) -> Bool {
        stop()
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0, var target = socketAddress(address, Environment.port) else { return false }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        let bound = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            NSLog("Could not listen on \(address): \(String(cString: strerror(errno)))")
            Darwin.close(fd)
            return false
        }
        lock.withLock { listener = fd }
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(fd, nil, nil)
                if client >= 0 {
                    let socket = Socket(fd: client)
                    Thread.detachNewThread { self?.serve(socket) }
                } else if errno != EINTR, errno != ECONNABORTED {
                    break
                }
            }
        }
        return true
    }

    func stop() {
        let fd = lock.withLock { let fd = listener; listener = -1; return fd }
        if fd >= 0 { Darwin.close(fd) }
    }

    private func serve(_ socket: Socket) {
        defer { socket.close() }
        let address = socket.peer
        guard isAllowed(address) else { return socket.finish(Message(type: .denied)) }
        guard let message = try? socket.receive(limit: 32 << 20) else { return }
        switch message.type {
        case .hello: try? socket.send(hello(address, message))
        case .cancel: if let id = message.id { drop(id, reason: nil) }
        case .send:
            do { try receive(message, from: address, on: socket) } catch {
                let failure = error as? Failure
                if failure?.dropped != true {
                    let text = failure?.errorDescription ?? error.localizedDescription
                    if let id = message.id { drop(id, reason: text) }
                    socket.finish(Message(type: .error, message: text))
                }
            }
        default: break
        }
    }

    // MARK: Transfers

    /// Cancels from this side and tells the sender.
    func cancel(_ id: String) {
        let socket = lock.withLock { partials[id]?.socket }
        drop(id, reason: nil)
        if let socket {
            // The receiving thread keeps emptying the connection meanwhile, or it closes it.
            DispatchQueue.global().async { socket.finish(Message(type: .cancel)) }
        }
    }

    private func drop(_ id: String, reason: String?) {
        guard let partial = lock.withLock({ ended[id] = .cancel; return partials.removeValue(forKey: id) }) else { return }
        try? FileManager.default.removeItem(at: partial.folder)
        onEvent(id, .failed(reason))
    }

    private func receive(_ message: Message, from address: String, on socket: Socket) throws {
        guard let id = message.id, UUID(uuidString: id) != nil, let files = message.files, !files.isEmpty,
            files.allSatisfy({ $0.size >= 0 && isSafe($0.path) })
        else { throw Failure("This Mac could not read the list of files") }

        switch lock.withLock({ ended[id] }) {
        case .done:
            try socket.send(Message(type: .ready, file: files.count, offset: 0))
            return socket.finish(Message(type: .done))
        case .some: return socket.finish(Message(type: .cancel))
        case nil: break
        }

        let old = lock.withLock { partials[id] }
        // The previous connection may not have noticed that it is dead.
        old?.socket?.close()
        let partial = try old ?? start(id, message, files, from: address)
        partial.busy.lock()
        defer { partial.busy.unlock() }
        lock.withLock { partial.socket = socket; partial.visits += 1 }
        do {
            try socket.send(Message(type: .ready, file: partial.file, offset: partial.offset))
            try save(partial, id: id, from: socket)
        } catch let failure as Failure where failure.dropped {
            guard lock.withLock({ partials[id] === partial }) else { throw failure }
            onEvent(id, .waiting)
            let visits = partial.visits
            DispatchQueue.global().asyncAfter(deadline: .now() + 180) { [weak self] in
                if partial.visits == visits { self?.drop(id, reason: "The connection was lost") }
            }
            throw failure
        }
        let paths = try keep(partial)
        lock.withLock { partials[id] = nil; ended[id] = .done }
        onEvent(id, .done(Received(
            id: id, from: message.name ?? address, time: .now, paths: paths, bytes: files.reduce(0) { $0 + $1.size })))
        socket.finish(Message(type: .done))
    }

    private func start(_ id: String, _ message: Message, _ files: [Item], from address: String) throws -> Partial {
        let bytes = files.reduce(0) { $0 + $1.size }
        let downloads = Environment.downloads
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let free = try downloads.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage ?? .max
        guard bytes < free else { throw Failure("There isn't enough space on \(macName)") }
        // Unfinished files stay in a hidden folder on the same disk, so finishing is only a move.
        let folder = downloads.appending(path: ".mysend-\(id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let partial = Partial(files: files, folder: folder)
        lock.withLock { partials[id] = partial }
        onStart(Start(id: id, address: address, name: message.name ?? address, title: describe(tops(files)), bytes: bytes))
        return partial
    }

    private func save(_ partial: Partial, id: String, from socket: Socket) throws {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 524_288, alignment: 16)
        defer { buffer.deallocate() }
        var done = partial.bytes
        while partial.file < partial.files.count {
            let item = partial.files[partial.file]
            let url = partial.folder.appending(path: item.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if partial.offset == 0 { FileManager.default.createFile(atPath: url.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(partial.offset))
            while partial.offset < item.size {
                let count = try socket.read(into: .init(rebasing: buffer[..<min(buffer.count, Int(clamping: item.size - partial.offset))]))
                guard lock.withLock({ partials[id] === partial }) else { throw Failure("Cancelled", dropped: true) }
                try handle.write(contentsOf: UnsafeRawBufferPointer(rebasing: buffer[..<count]))
                partial.offset += Int64(count)
                done += Int64(count)
                onEvent(id, .progress(done))
            }
            partial.file += 1
            partial.offset = 0
        }
    }

    /// Moves finished files to Downloads without replacing anything.
    private func keep(_ partial: Partial) throws -> [String] {
        defer { try? FileManager.default.removeItem(at: partial.folder) }
        return try tops(partial.files).map { name in
            var target = Environment.downloads.appending(path: name)
            var n = 2
            while true {
                do {
                    try FileManager.default.moveItem(at: partial.folder.appending(path: name), to: target)
                    return target.path
                } catch CocoaError.fileWriteFileExists {
                    target = Environment.downloads.appending(path: numbered(name, n))
                    n += 1
                }
            }
        }
    }

    /// The files and folders that were picked, without what is inside the folders.
    private func tops(_ files: [Item]) -> [String] {
        var seen = Set<String>()
        return files.map { String($0.path.prefix { $0 != "/" }) }.filter { seen.insert($0).inserted }
    }

    /// Keeps files inside the folder they are saved to.
    private func isSafe(_ path: String) -> Bool {
        !path.contains("\0") && path.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count < 256 }
    }
}
