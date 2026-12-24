import Foundation

/// Files picked to send, with folders expanded.
struct Selection {
    let urls: [URL]
    private(set) var files: [(url: URL, item: Item)] = []
    var bytes: Int64 { files.reduce(0) { $0 + $1.item.size } }

    init(_ urls: [URL]) throws {
        self.urls = urls
        var names = Set<String>()
        for url in urls {
            let url = url.standardizedFileURL
            var top = url.lastPathComponent
            // Two files from different folders can share a name.
            var n = 2
            while !names.insert(top.lowercased()).inserted {
                top = numbered(url.lastPathComponent, n)
                n += 1
            }
            var folder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &folder) else {
                throw Failure("\(url.path) doesn't exist")
            }
            if !folder.boolValue { try add(url, as: top); continue }
            guard let list = FileManager.default.enumerator(atPath: url.path) else { throw Failure("Could not read \(url.path)") }
            for case let path as String in list where (path as NSString).lastPathComponent != ".DS_Store" {
                // Links could lead outside the folder, so they are left out.
                if list.fileAttributes?[.type] as? FileAttributeType == .typeRegular {
                    try add(url.appending(path: path), as: "\(top)/\(path)")
                }
            }
        }
        if files.isEmpty { throw Failure(urls.count == 1 ? "That folder is empty" : "There are no files to send") }
    }

    private mutating func add(_ url: URL, as path: String) throws {
        guard FileManager.default.isReadableFile(atPath: url.path),
            let size = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]).fileSize
        else { throw Failure("Could not read \(url.path)") }
        files.append((url, Item(path: path, size: Int64(size))))
    }

    /// Such as "photo.jpg" or "photo.jpg and 2 more".
    var title: String { describe(urls.map(\.lastPathComponent)) }
}

func describe(_ names: [String]) -> String {
    names.count < 2 ? names.first ?? "" : "\(names[0]) and \(names.count - 1) more"
}

/// "photo.jpg" becomes "photo 2.jpg".
func numbered(_ name: String, _ n: Int) -> String {
    let base = (name as NSString).deletingPathExtension, type = (name as NSString).pathExtension
    return type.isEmpty ? "\(name) \(n)" : "\(base) \(n).\(type)"
}

/// Sends one selection to one device. Picks up where it left off if the connection drops.
final class Sender: @unchecked Sendable {
    enum Event {
        case progress(Int64)
        /// The connection dropped and MySend is trying again.
        case waiting
    }

    let id = UUID().uuidString
    private let selection: Selection
    private let address: String
    private let lock = NSLock()
    private var socket: Socket?
    private var cancelled = false
    /// Finished once the other device knows that this was cancelled.
    let told = DispatchGroup()
    /// How long to keep trying after the last byte that arrived.
    private let patience: TimeInterval = 120

    init(_ selection: Selection, to address: String) {
        self.selection = selection
        self.address = address
    }

    /// Blocks until the other device has saved everything.
    func run(_ report: (Event) -> Void) throws {
        var reached = false
        var failures = 0
        var progress = Date.now
        while true {
            do {
                return try attempt {
                    if case .progress = $0 { reached = true; failures = 0; progress = .now }
                    report($0)
                }
            } catch let failure as Failure {
                if lock.withLock({ cancelled }) { throw CancellationError() }
                guard failure.dropped else { throw failure }
                failures += 1
                if !reached, failures == 2 { throw Failure("Could not reach MySend on the other device. Check that it's online and has MySend open.") }
                if progress.addingTimeInterval(patience) < .now { throw failure }
                report(.waiting)
                Thread.sleep(forTimeInterval: min(5, Double(failures)))
            }
        }
    }

    func cancel() {
        let socket = lock.withLock {
            cancelled = true
            return self.socket
        }
        socket?.close()
        // The receiver would otherwise wait for this transfer to resume.
        told.enter()
        DispatchQueue.global().async { [self] in
            defer { told.leave() }
            guard let socket = try? Socket(to: address, port: Environment.peerPort, seconds: 4) else { return }
            socket.finish(Message(type: .cancel, id: id))
        }
    }

    private func attempt(_ report: (Event) -> Void) throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
        let socket = try Socket(to: address, port: Environment.peerPort, seconds: 10)
        defer { socket.close() }
        lock.withLock {
            self.socket = socket
            if cancelled { socket.close() }
        }
        let files = selection.files
        try socket.send(Message(type: .send, id: id, name: macName, kind: "mac", files: files.map(\.item)))
        let ready = try answer(socket)
        guard ready.type == .ready, let first = ready.file, let offset = ready.offset, (0...files.count).contains(first), offset >= 0
        else { throw Failure("The other device sent something unexpected") }

        var done = files[..<first].reduce(0) { $0 + $1.item.size } + offset
        report(.progress(done))
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 524_288, alignment: 16)
        defer { buffer.deallocate() }
        for index in first..<files.count {
            let (url, item) = files[index]
            let start = index == first ? offset : 0
            guard let handle = try? FileHandle(forReadingFrom: url) else { throw abort(socket, "Could not read \(url.lastPathComponent)") }
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(start))
            var left = item.size - start
            while left > 0 {
                let count = Darwin.read(handle.fileDescriptor, buffer.baseAddress!, min(buffer.count, Int(left)))
                guard count > 0 else { throw abort(socket, "\(url.lastPathComponent) changed while it was being sent") }
                // The receiver only writes now if it wants to stop.
                if socket.hasMessage { _ = try answer(socket) }
                try socket.write(UnsafeRawBufferPointer(rebasing: buffer[..<count]))
                left -= Int64(count)
                done += Int64(count)
                report(.progress(done))
            }
        }
        // The last bytes can still be on their way, or being saved.
        socket.timeout(90)
        guard try answer(socket).type == .done else { throw Failure("The other device sent something unexpected") }
    }

    /// Ends the transfer on both sides.
    private func abort(_ socket: Socket, _ text: String) -> Failure {
        socket.close()
        cancel()
        lock.withLock { cancelled = false }
        return Failure(text)
    }

    private func answer(_ socket: Socket) throws -> Message {
        let message = try socket.receive()
        switch message.type {
        case .denied: throw Failure("Open MySend on the other device and allow this Mac first")
        case .cancel: throw Failure("Cancelled on the other device")
        case .error: throw Failure(message.message ?? "The other device could not save the files")
        default: return message
        }
    }
}
