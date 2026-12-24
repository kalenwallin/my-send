import Foundation

let help = """
    Send files between your devices over Tailscale.

    USAGE
      mysend <file or folder>... [--to <device>] [--json]
      mysend devices [--json]
      mysend received [--limit <n>] [--json]
      mysend wait [--from <device>] [--timeout <seconds>] [--json]

    COMMANDS
      (none)      Send files. Folders are sent whole. Returns once the other device has saved everything.
      devices     List your devices and whether they can receive files now.
      received    List what arrived on this Mac, newest first.
      wait        Wait for the next files to arrive on this Mac, then print their paths. Needs the MySend app running.

    OPTIONS
      --to        A device's name, part of its name, or its Tailscale address.
                  Not needed if only one device is online.
      --from      Only wait for files from this device.
      --timeout   How long to wait. The default is 300 seconds.
      --limit     How many to list. The default is 10.
      --json      Print one JSON value. Errors are printed as {"error": "..."}.
      --version   Print the version.

    EXIT CODES
      0    Done
      1    Something went wrong, such as the device being offline
      2    The command wasn't understood
      130  Cancelled with Ctrl-C

    EXAMPLES
      mysend app-release.apk --to s22
      mysend ~/Pictures/Trip notes.txt --to "MacBook Pro"
      mysend wait --timeout 60 --json

    If a file is named like a command, write ./devices instead of devices.
    """

struct Usage: LocalizedError { let errorDescription: String? }

var arguments = Array(CommandLine.arguments.dropFirst())
let json = arguments.prefix { $0 != "--" }.contains("--json")

func fail(_ error: Error) -> Never {
    let stopped = error is CancellationError
    let text = stopped ? "Cancelled" : error.localizedDescription
    if json { output(["error": text]) } else { note("mysend: \(text)") }
    exit(stopped ? 130 : error is Usage ? 2 : 1)
}

func note(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

func output(_ value: some Encodable) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    print(String(decoding: (try? encoder.encode(value)) ?? Data(), as: UTF8.self))
}

/// Takes the options a command accepts out of the arguments. What is left is returned.
func parse(_ options: Set<String>) throws -> (values: [String: String], rest: [String]) {
    var values: [String: String] = [:], rest: [String] = []
    var i = 0
    while i < arguments.count {
        let argument = arguments[i]
        i += 1
        if argument == "--" { rest += arguments[i...]; break }
        if argument == "--json" { continue }
        guard argument.hasPrefix("-"), argument != "-" else { rest.append(argument); continue }
        let parts = argument.split(separator: "=", maxSplits: 1).map(String.init)
        guard options.contains(parts[0]) else { throw Usage(errorDescription: "Unknown option \(parts[0]). See mysend --help.") }
        if parts.count == 2 { values[parts[0]] = parts[1]; continue }
        guard i < arguments.count else { throw Usage(errorDescription: "\(argument) needs a value. See mysend --help.") }
        values[argument] = arguments[i]
        i += 1
    }
    return (values, rest)
}

struct Found: Encodable {
    let name, kind, address: String
    /// "ready", "not allowed", "not running" or "offline".
    let status: String
    let host: String
}

func find() throws -> [Found] {
    guard let peers = Tailnet.peers() else { throw Failure("Tailscale is off. Connect it and try again.") }
    let lock = NSLock()
    var answers: [String: Message] = [:]
    DispatchQueue.concurrentPerform(iterations: peers.count) { i in
        guard peers[i].online, let answer = Tailnet.greet(peers[i].device.address) else { return }
        lock.withLock { answers[peers[i].device.address] = answer }
    }
    return peers.map { peer in
        let answer = answers[peer.device.address]
        let status = !peer.online ? "offline" : answer == nil ? "not running" : answer?.allowed == false ? "not allowed" : "ready"
        return Found(
            name: answer?.name ?? peer.device.name, kind: peer.device.kind, address: peer.device.address, status: status,
            host: peer.host)
    }
}

/// Names can contain curly apostrophes, which are hard to type.
func plain(_ name: String) -> String { name.lowercased().replacingOccurrences(of: "’", with: "'") }

func choose(_ query: String?, from devices: [Found]) throws -> Found {
    let list = devices.map(\.name).joined(separator: ", ")
    guard let query else {
        let ready = devices.filter { $0.status == "ready" }
        if ready.count == 1 { return ready[0] }
        if ready.isEmpty { throw Failure("No device is ready to receive. Run mysend devices to see why.") }
        throw Usage(errorDescription: "Choose a device with --to: \(ready.map(\.name).joined(separator: ", "))")
    }
    let wanted = plain(query)
    let exact = devices.filter { [plain($0.name), $0.address, $0.host.lowercased()].contains(wanted) }
    let matches = exact.isEmpty ? devices.filter { plain($0.name).contains(wanted) || $0.host.lowercased().contains(wanted) } : exact
    guard let match = matches.first else {
        throw Failure(devices.isEmpty ? "You have no other devices on Tailscale" : "No device matches \"\(query)\". Your devices: \(list)")
    }
    guard matches.count == 1 else {
        throw Usage(errorDescription: "\"\(query)\" matches several devices: \(matches.map(\.name).joined(separator: ", "))")
    }
    switch match.status {
    case "ready": return match
    case "not allowed": throw Failure("Open MySend on \(match.name) and allow \(macName) first")
    case "not running": throw Failure("MySend isn't running on \(match.name). Open it there and try again.")
    default: throw Failure("\(match.name) is offline")
    }
}

func send() throws {
    let (options, paths) = try parse(["--to"])
    if paths.isEmpty { throw Usage(errorDescription: "Name at least one file. See mysend --help.") }
    let selection = try Selection(paths.map { URL(filePath: ($0 as NSString).expandingTildeInPath) })
    let device = try choose(options["--to"], from: find())
    let sender = Sender(selection, to: device.address)

    // Ctrl-C also tells the other device to discard what it has.
    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    interrupt.setEventHandler {
        sender.cancel()
        // Normally `run` ends first and says so.
        Thread.sleep(forTimeInterval: 5)
        exit(130)
    }
    interrupt.resume()

    let live = !json && isatty(STDERR_FILENO) == 1
    let began = Date.now
    var shown = Date.distantPast
    let clear = "\r\u{1B}[K"
    defer { if live { FileHandle.standardError.write(Data(clear.utf8)) } }
    let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Sending files")
    defer { ProcessInfo.processInfo.endActivity(activity) }
    defer { sender.told.wait() }
    try sender.run { event in
        guard live else { return }
        switch event {
        case .waiting: FileHandle.standardError.write(Data("\(clear)Reconnecting to \(device.name)…".utf8))
        case .progress(let sent):
            if shown.addingTimeInterval(0.1) > .now { return }
            shown = .now
            let percent = selection.bytes == 0 ? 100 : sent * 100 / selection.bytes
            FileHandle.standardError.write(Data("\(clear)Sending to \(device.name): \(percent)%".utf8))
        }
    }
    if live { FileHandle.standardError.write(Data(clear.utf8)) }
    let seconds = Date.now.timeIntervalSince(began)
    struct Sent: Encodable { let sent: [String]; let to: String; let files: Int; let bytes: Int64; let seconds: Double }
    if json {
        output(Sent(
            sent: selection.urls.map(\.standardizedFileURL.path), to: device.name, files: selection.files.count, bytes: selection.bytes,
            seconds: (seconds * 100).rounded() / 100))
    } else {
        print("Sent \(selection.title) to \(device.name) (\(selection.bytes.formatted(.byteCount(style: .file))))")
    }
}

func devices() throws {
    guard try parse([]).rest.isEmpty else { throw Usage(errorDescription: "devices takes no arguments. See mysend --help.") }
    let found = try find()
    if json { return output(found) }
    if found.isEmpty { return note("You have no other Macs or Android devices on Tailscale.") }
    let width = found.map(\.name.count).max() ?? 0
    for device in found {
        let status = [
            "ready": "Ready", "offline": "Offline", "not running": "MySend isn't running",
            "not allowed": "Open MySend there and tap Allow",
        ][device.status]!
        print("\(device.name.padding(toLength: width, withPad: " ", startingAt: 0))  \(device.address.padding(toLength: 15, withPad: " ", startingAt: 0))  \(status)")
    }
}

func received() throws {
    let (options, rest) = try parse(["--limit"])
    guard rest.isEmpty, let limit = Int(options["--limit"] ?? "10"), limit > 0 else {
        throw Usage(errorDescription: "--limit needs a number above 0. See mysend --help.")
    }
    let list = Array(Received.all().prefix(limit))
    if json { return output(list) }
    if list.isEmpty { return note("Nothing has arrived yet.") }
    for entry in list {
        print("\(entry.time.formatted(date: .abbreviated, time: .shortened)) from \(entry.from)")
        for path in entry.paths { print("  \(path)") }
    }
}

func wait() throws {
    let (options, rest) = try parse(["--from", "--timeout"])
    guard rest.isEmpty, let seconds = Double(options["--timeout"] ?? "300"), seconds > 0 else {
        throw Usage(errorDescription: "--timeout needs a number of seconds. See mysend --help.")
    }
    let known = Set(Received.all().map(\.id))
    if !json { note("Waiting for files…") }
    let end = Date.now + seconds
    while Date.now < end {
        // The list is newest first, and the oldest new entry is the next one.
        let next = Received.all().last { entry in
            !known.contains(entry.id) && (options["--from"].map { plain(entry.from).contains(plain($0)) } ?? true)
        }
        if let next {
            if json { output(next) } else { next.paths.forEach { print($0) } }
            return
        }
        Thread.sleep(forTimeInterval: 0.25)
    }
    throw Failure("Nothing arrived within \(Int(seconds)) seconds")
}

setvbuf(stdout, nil, _IOLBF, 0)
do {
    switch arguments.first {
    case nil, "help", "--help", "-h": print(help)
    case "--version": print("1.0.0")
    case "devices": arguments.removeFirst(); try devices()
    case "received": arguments.removeFirst(); try received()
    case "wait": arguments.removeFirst(); try wait()
    case "send": arguments.removeFirst(); try send()
    default: try send()
    }
} catch { fail(error) }
