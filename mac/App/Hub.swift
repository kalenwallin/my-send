import AppKit
import UserNotifications

/// One transfer, in either direction, as the panel shows it.
struct Transfer: Identifiable {
    enum State: Equatable {
        case active, waiting, done, cancelled
        case failed(String)
    }

    let id: String
    let incoming: Bool
    let device, title: String
    let bytes: Int64
    var sent: Int64 = 0
    var state = State.active
    var paths: [String] = []
    var isRunning: Bool { state == .active || state == .waiting }
}

/// Holds everything the panel shows.
@MainActor
final class Hub: ObservableObject {
    @Published private(set) var devices: [Device] = []
    /// Addresses that answered lately.
    @Published private(set) var online: Set<String> = []
    /// Devices that still have to allow this Mac.
    @Published private(set) var asking: Set<String> = []
    @Published private(set) var address: String?
    @Published private(set) var transfers: [Transfer] = []
    /// Files waiting for a device to be chosen.
    @Published var staged: Selection?
    @Published var problem: String?
    /// Whether the panel is open. Devices are checked more often then.
    var visible = false { didSet { if visible { problem = nil; look() } } }

    private let receiver = Receiver()
    private let own = Own()
    private var senders: [String: Sender] = [:]
    private var looking = false
    private var lookedAt = Date.distantPast
    private var shown: [String: Date] = [:]
    private let file = Environment.folder.appending(path: "devices.json")

    init() {
        try? FileManager.default.createDirectory(
            at: Environment.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        devices = (try? JSONDecoder().decode([Device].self, from: Data(contentsOf: file))) ?? []
        receiver.isAllowed = { [own] in own.contains($0) }
        receiver.hello = { [weak self] address, message in
            DispatchQueue.main.async { self?.met(address, message) }
            return Message(type: .hello, name: macName, kind: "mac", allowed: true)
        }
        receiver.onStart = { [weak self] start in
            DispatchQueue.main.async {
                self?.add(Transfer(id: start.id, incoming: true, device: start.name, title: start.title, bytes: start.bytes))
            }
        }
        receiver.onEvent = { [weak self] id, event in
            // Saved right away, so the command line tool never misses a transfer the sender saw finish.
            if case .done(let received) = event { Received.add(received) }
            DispatchQueue.main.async { self?.update(id, event) }
        }
        // Left behind if the Mac shut down during a transfer. This also asks for access to Downloads now, not mid-transfer.
        DispatchQueue.global().async {
            let left = try? FileManager.default.contentsOfDirectory(at: Environment.downloads, includingPropertiesForKeys: nil)
            for folder in left ?? [] where folder.lastPathComponent.hasPrefix(".mysend-") {
                try? FileManager.default.removeItem(at: folder)
            }
        }
        tick()
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(timer, forMode: .common)
    }

    // MARK: Devices

    private func tick() {
        // Tailscale can start after MySend, or change address.
        let found = Tailnet.address()
        if found != address {
            address = nil
            if let found, receiver.listen(on: found) { address = found } else { receiver.stop() }
        }
        // In the background, this lets a phone that just installed MySend find this Mac.
        if visible || lookedAt.addingTimeInterval(30) < .now { look() }
    }

    /// Introduces this Mac to your other devices and notes who answers.
    private func look() {
        guard !looking, address != nil else { return }
        looking = true
        lookedAt = .now
        let known = devices, own = own
        Task.detached {
            let peers = Tailnet.peers()
            if let peers { own.set(peers) }
            await withTaskGroup(of: (String, Message?).self) { group in
                for peer in peers ?? [] where peer.online {
                    group.addTask { (peer.device.address, Tailnet.greet(peer.device.address, known: known)) }
                }
                var answered = Set<String>()
                for await (address, answer) in group {
                    guard let answer else { continue }
                    answered.insert(address)
                    await self.met(address, answer)
                }
                await self.looked(peers, answered)
            }
        }
    }

    private func looked(_ peers: [Tailnet.Peer]?, _ answered: Set<String>) {
        looking = false
        online = answered
        guard let peers else { return }
        // Forget devices that were removed from the tailnet.
        let kept = devices.filter { device in peers.contains { $0.device.address == device.address } }
        if kept != devices { devices = kept; save() }
    }

    private func met(_ address: String, _ message: Message) {
        let device = Device(address: address, name: message.name ?? address, kind: message.kind ?? "android")
        online.insert(address)
        if message.allowed == false { asking.insert(address) } else { asking.remove(address) }
        if devices.contains(device) { return }
        devices.removeAll { $0.address == address }
        devices.append(device)
        devices.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        save()
    }

    private func save() {
        do { try JSONEncoder().encode(devices).write(to: file, options: .atomic) } catch {
            NSLog("Could not save devices: \(error)")
        }
    }

    // MARK: Sending

    func stage(_ urls: [URL]) {
        do {
            staged = try Selection(urls)
            problem = nil
        } catch { problem = error.localizedDescription }
    }

    func send(_ selection: Selection, to device: Device) {
        let sender = Sender(selection, to: device.address)
        senders[sender.id] = sender
        add(Transfer(id: sender.id, incoming: false, device: device.name, title: selection.title, bytes: selection.bytes))
        Thread.detachNewThread { [weak self] in
            // Otherwise the Mac could fall asleep halfway.
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Sending files")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            var last = Date.distantPast
            var state = Transfer.State.done
            do {
                try sender.run { event in
                    if case .progress = event {
                        if last.addingTimeInterval(0.1) > .now { return }
                        last = .now
                    }
                    DispatchQueue.main.async { self?.update(sender.id, event) }
                }
            } catch is CancellationError { state = .cancelled } catch { state = .failed(error.localizedDescription) }
            DispatchQueue.main.async { [state] in self?.end(sender.id, state) }
        }
    }

    func cancel(_ transfer: Transfer) {
        if transfer.incoming { receiver.cancel(transfer.id) } else { senders[transfer.id]?.cancel() }
    }

    func clear() { transfers.removeAll { !$0.isRunning } }

    // MARK: Transfers

    private func add(_ transfer: Transfer) {
        transfers.insert(transfer, at: 0)
        // Keeps the list short without hiding a transfer that is still going.
        while transfers.count > 20, let old = transfers.lastIndex(where: { !$0.isRunning }) { transfers.remove(at: old) }
    }

    private func change(_ id: String, _ edit: (inout Transfer) -> Void) {
        if let i = transfers.firstIndex(where: { $0.id == id }) { edit(&transfers[i]) }
    }

    private func update(_ id: String, _ event: Sender.Event) {
        change(id) {
            switch event {
            case .progress(let sent): $0.sent = sent; $0.state = .active
            case .waiting: $0.state = .waiting
            }
        }
    }

    private func update(_ id: String, _ event: Receiver.Event) {
        switch event {
        case .progress(let bytes):
            if let last = shown[id], last.addingTimeInterval(0.1) > .now { return }
            shown[id] = .now
            change(id) { $0.sent = bytes; $0.state = .active }
        case .waiting: change(id) { $0.state = .waiting }
        case .done(let received):
            change(id) { $0.paths = received.paths }
            end(id, .done)
            notify(received)
        case .failed(let reason): end(id, reason.map { .failed($0) } ?? .cancelled)
        }
    }

    private func end(_ id: String, _ state: Transfer.State) {
        senders[id] = nil
        shown[id] = nil
        change(id) {
            $0.state = state
            if state == .done { $0.sent = $0.bytes }
        }
    }

    private func notify(_ received: Received) {
        guard Environment.home == nil else { return }
        let content = UNMutableNotificationContent()
        content.title = describe(received.paths.map { ($0 as NSString).lastPathComponent })
        content.body = "From \(received.from). Saved to Downloads."
        content.sound = .default
        content.userInfo = ["paths": received.paths]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: received.id, content: content, trigger: nil))
    }
}

/// The addresses of your own devices, for the threads that accept connections.
private final class Own: @unchecked Sendable {
    private let lock = NSLock()
    private var addresses = Set<String>()
    private var checked = Date.distantPast

    func set(_ peers: [Tailnet.Peer]) {
        lock.withLock { addresses = Set(peers.map(\.device.address)); checked = .now }
    }

    func contains(_ address: String) -> Bool {
        let (known, recent) = lock.withLock { (addresses.contains(address), checked.addingTimeInterval(5) > .now) }
        if known || recent { return known }
        // It may have joined the tailnet a moment ago.
        guard let peers = Tailnet.peers() else { return false }
        set(peers)
        return peers.contains { $0.device.address == address }
    }
}
