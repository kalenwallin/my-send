import Foundation

/// Every device listens on this port, on its Tailscale address only.
let mySendPort: UInt16 = 3031

/// Messages are one line of JSON. File contents follow a `send` message as raw bytes.
struct Message: Codable {
    enum Kind: String, Codable {
        /// Introduces a device. The answer is also a `hello`.
        case hello
        /// Starts or resumes a transfer. The answer is `ready`, and `done` once everything is saved.
        case send, ready, done
        /// Ends a transfer for good, unlike a dropped connection.
        case cancel, error
        /// The receiver doesn't know the sender yet.
        case denied
    }

    var type: Kind
    var id: String?
    var name: String?
    var kind: String?
    var files: [Item]?
    var devices: [Device]?
    /// Where to continue: an index into `files`, and a position in that file.
    var file: Int?
    var offset: Int64?
    var allowed: Bool?
    var message: String?
}

struct Item: Codable {
    /// A name, or a path starting with a folder's name.
    let path: String
    let size: Int64
}

struct Device: Codable, Identifiable, Equatable {
    /// Tailscale addresses are stable and can't be faked, so they double as identities.
    let address: String
    var name: String
    /// "mac" or "android".
    var kind: String
    var id: String { address }
}

struct Failure: LocalizedError {
    let errorDescription: String?
    /// Whether the connection broke, so trying again may help.
    var dropped = false
    init(_ text: String, dropped: Bool = false) { errorDescription = text; self.dropped = dropped }
}

/// A blocking TCP connection.
final class Socket {
    private let fd: Int32
    private let lock = NSLock()
    private var closed = false

    init(fd: Int32) {
        self.fd = fd
        set(SO_NOSIGPIPE, Int32(1))
        timeout(30)
    }

    convenience init(to address: String, port: UInt16, seconds: Int32) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure("Could not open a connection") }
        self.init(fd: fd)
        guard var target = socketAddress(address, port) else { throw Failure("\(address) isn't a valid address") }
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let result = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if result != 0 {
            guard errno == EINPROGRESS else { throw Failure("Could not connect", dropped: true) }
            var wait = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard poll(&wait, 1, seconds * 1000) == 1, getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0
            else { throw Failure("Could not connect", dropped: true) }
        }
        _ = fcntl(fd, F_SETFL, flags)
    }

    deinit { Darwin.close(fd) }

    /// Stops both directions, which also wakes a thread that is waiting on this connection.
    func close() {
        lock.withLock {
            if !closed { shutdown(fd, SHUT_RDWR) }
            closed = true
        }
    }

    func timeout(_ seconds: Int) {
        set(SO_RCVTIMEO, timeval(tv_sec: seconds, tv_usec: 0))
        set(SO_SNDTIMEO, timeval(tv_sec: seconds, tv_usec: 0))
    }

    private func set<T: BitwiseCopyable>(_ option: Int32, _ value: T) {
        var value = value
        setsockopt(fd, SOL_SOCKET, option, &value, socklen_t(MemoryLayout<T>.size))
    }

    /// The other side's address.
    var peer: String {
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &size) }
        }
        return String(cString: inet_ntoa(address.sin_addr))
    }

    /// Whether a message is waiting to be read.
    var hasMessage: Bool {
        var wait = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&wait, 1, 0) == 1
    }

    func write(_ bytes: UnsafeRawBufferPointer) throws {
        var sent = 0
        while sent < bytes.count {
            let count = Darwin.send(fd, bytes.baseAddress! + sent, bytes.count - sent, 0)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw Failure("The connection was lost", dropped: true) }
            sent += count
        }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        while true {
            let count = recv(fd, buffer.baseAddress!, buffer.count, 0)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw Failure("The connection was lost", dropped: true) }
            return count
        }
    }

    func send(_ message: Message) throws {
        var data = try JSONEncoder().encode(message)
        data.append(10)
        try data.withUnsafeBytes(write)
    }

    /// Reads one line without taking any of the bytes after it.
    func receive(limit: Int = 65536) throws -> Message {
        var line = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let seen = recv(fd, &chunk, chunk.count, MSG_PEEK)
            if seen < 0, errno == EINTR { continue }
            guard seen > 0 else { throw Failure("The connection was lost", dropped: true) }
            let end = chunk[..<seen].firstIndex(of: 10)
            let take = end.map { $0 + 1 } ?? seen
            guard recv(fd, &chunk, take, MSG_WAITALL) == take else { throw Failure("The connection was lost", dropped: true) }
            line.append(contentsOf: chunk[..<take])
            guard line.count <= limit else { throw Failure("The other device sent something unexpected") }
            if end != nil { break }
        }
        do { return try JSONDecoder().decode(Message.self, from: line) } catch {
            throw Failure("The other device sent something unexpected. Check that both run the same version of MySend.")
        }
    }

    /// Says why a transfer ends. Reads what is still arriving, because closing early would discard the message.
    func finish(_ message: Message) {
        try? send(message)
        shutdown(fd, SHUT_WR)
        timeout(2)
        let end = Date.now + 3
        withUnsafeTemporaryAllocation(byteCount: 262_144, alignment: 16) { buffer in
            while Date.now < end, recv(fd, buffer.baseAddress!, buffer.count, 0) > 0 {}
        }
        close()
    }
}

func socketAddress(_ address: String, _ port: UInt16) -> sockaddr_in? {
    var target = sockaddr_in()
    target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    target.sin_family = sa_family_t(AF_INET)
    target.sin_port = port.bigEndian
    return inet_pton(AF_INET, address, &target.sin_addr) == 1 ? target : nil
}

/// The test suite runs separate copies that use other folders, ports and devices.
enum Environment {
    static let values = ProcessInfo.processInfo.environment
    /// Listed instead of the tailnet's devices: `[{"address", "name", "kind"}]`.
    static let devices = values["MYSEND_DEVICES"].map { (try? JSONDecoder().decode([Device].self, from: Data($0.utf8))) ?? [] }
    static let address = values["MYSEND_ADDRESS"]
    static let port = values["MYSEND_PORT"].flatMap(UInt16.init) ?? mySendPort
    /// The port to connect to, when it differs from the one to listen on.
    static let peerPort = values["MYSEND_PEER_PORT"].flatMap(UInt16.init) ?? mySendPort
    static let home = values["MYSEND_HOME"].map { URL(filePath: $0) }
    static let folder = home ?? URL.applicationSupportDirectory.appending(path: "MySend")
    static let downloads = home?.appending(path: "Downloads") ?? URL.downloadsDirectory
}

let macName = Host.current().localizedName ?? "Mac"
