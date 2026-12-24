import Foundation

/// Finds your other devices. Only ones signed in to the same Tailscale account as this Mac count.
enum Tailnet {
    struct Peer {
        var device: Device
        let online: Bool
        /// The name Tailscale uses, such as "kalens-s22-ultra".
        let host: String
    }

    private struct Status: Decodable {
        struct Node: Decodable {
            let OS: String
            let UserID: Int
            let Online: Bool
            let HostName: String
            let DNSName: String
            let TailscaleIPs: [String]?
            var address: String? { TailscaleIPs?.first { !$0.contains(":") } }
        }
        let BackendState: String
        let `Self`: Node
        let Peer: [String: Node]?
    }

    /// Your other Macs and Android devices, or nil while Tailscale is off.
    static func peers() -> [Peer]? {
        if let devices = Environment.devices { return devices.map { Peer(device: $0, online: true, host: $0.name) } }
        guard let data = run("status", "--json"), let status = try? JSONDecoder().decode(Status.self, from: data),
            status.BackendState == "Running"
        else { return nil }
        return (status.Peer ?? [:]).values.compactMap { node in
            guard node.UserID == status.`Self`.UserID, node.OS == "android" || node.OS == "macOS", let address = node.address
            else { return nil }
            return Peer(
                device: Device(address: address, name: node.HostName, kind: node.OS == "macOS" ? "mac" : "android"),
                online: node.Online, host: String(node.DNSName.prefix { $0 != "." }))
        }
        .sorted { $0.device.name.localizedStandardCompare($1.device.name) == .orderedAscending }
    }

    /// This Mac's address on the tailnet, or nil while Tailscale is off.
    static func address() -> String? {
        if let address = Environment.address { return address }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        for entry in sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap({ $0?.pointee }) {
            // Tailscale's interface is a tunnel. Some internet providers use the same addresses elsewhere.
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                String(cString: entry.ifa_name).hasPrefix("utun")
            else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            // Tailscale gives every device an address in 100.64.0.0/10.
            if UInt32(bigEndian: ip.s_addr) >> 22 == 100 << 2 | 1 { return String(cString: inet_ntoa(ip)) }
        }
        return nil
    }

    /// Introduces this Mac to a device. Returns its answer, or nil if MySend isn't running there.
    static func greet(_ address: String, known: [Device] = []) -> Message? {
        guard let socket = try? Socket(to: address, port: Environment.peerPort, seconds: 4) else { return nil }
        defer { socket.close() }
        socket.timeout(4)
        try? socket.send(Message(type: .hello, name: macName, kind: "mac", devices: known.filter { $0.address != address }))
        guard let answer = try? socket.receive(), answer.type == .hello else { return nil }
        return answer
    }

    private static func run(_ arguments: String...) -> Data? {
        let places = [
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale",
        ]
        guard let path = places.first(where: FileManager.default.isExecutableFile) else { return nil }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        // The app doubles as the command line tool.
        process.environment = ProcessInfo.processInfo.environment.merging(["TAILSCALE_BE_CLI": "1"]) { $1 }
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { if process.isRunning { process.terminate() } }
        let data = try? pipe.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }
}
