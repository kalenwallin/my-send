import SwiftUI

let coral = Color(red: 1, green: 0.42, blue: 0.31)

struct Panel: View {
    @ObservedObject var hub: Hub

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text("MySend").font(.headline)
                    Text(hub.address == nil ? "Tailscale is off" : "Ready to receive").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    Button("Open Downloads") { NSWorkspace.shared.open(Environment.downloads) }
                    Divider()
                    Button("Quit MySend") { NSApp.terminate(nil) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().tint(.secondary)
                .accessibilityLabel("More")
            }

            if hub.address == nil { Notice(icon: "network.slash", text: "Connect Tailscale to send and receive files.") }
            if let problem = hub.problem { Notice(icon: "exclamationmark.triangle", text: problem) }
            if let staged = hub.staged { Staged(selection: staged) { hub.staged = nil } }

            if hub.devices.isEmpty {
                Text("Open MySend on your phone or another Mac. It appears here once both are connected to Tailscale.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
            } else {
                VStack(spacing: 0) {
                    ForEach(devices) { device in
                        if device.id != devices.first?.id { Divider().padding(.leading, 44) }
                        Row(hub: hub, device: device)
                    }
                }
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
                .clipShape(.rect(cornerRadius: 12))
                if hub.staged == nil {
                    Text("Drop files on a device, or click it to choose files.").font(.caption).foregroundStyle(.secondary)
                }
            }

            if !hub.transfers.isEmpty {
                HStack {
                    Text("Recent").font(.subheadline.weight(.semibold))
                    Spacer()
                    if hub.transfers.contains(where: { !$0.isRunning }) {
                        Button("Clear") { hub.clear() }.buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                    }
                }
                VStack(spacing: 10) { ForEach(hub.transfers.prefix(5)) { TransferRow(hub: hub, transfer: $0) } }
            }
        }
        .padding(14)
        .frame(width: 320)
        .tint(coral)
        // Files dropped beside the devices wait until one is picked.
        .dropDestination(for: URL.self) { urls, _ in hub.stage(urls); return true }
    }

    /// Online ones first.
    private var devices: [Device] {
        hub.devices.filter { hub.online.contains($0.address) } + hub.devices.filter { !hub.online.contains($0.address) }
    }
}

private struct Staged: View {
    let selection: Selection
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: selection.files.count > 1 ? "doc.on.doc.fill" : "doc.fill").foregroundStyle(coral)
            VStack(alignment: .leading, spacing: 1) {
                Text("Send \(selection.title)").lineLimit(1).truncationMode(.middle)
                Text("\(size(selection.bytes)). Choose a device below.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button(action: cancel) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Don't send")
        }
        .padding(10).background(coral.opacity(0.16), in: .rect(cornerRadius: 12))
    }
}

private struct Row: View {
    @ObservedObject var hub: Hub
    let device: Device
    @State private var targeted = false
    @State private var hovering = false

    private var ready: Bool { hub.online.contains(device.address) && !hub.asking.contains(device.address) }

    var body: some View {
        Button(action: pick) {
            HStack(spacing: 10) {
                Image(systemName: device.kind == "mac" ? "laptopcomputer" : "smartphone")
                    .font(.system(size: 17)).frame(width: 24).foregroundStyle(ready ? coral : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.name).lineLimit(1)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if ready {
                    Image(systemName: hub.staged == nil ? "plus" : "paperplane.fill")
                        .foregroundStyle(hovering || hub.staged != nil ? coral : .secondary)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 9)
            .contentShape(.rect)
            .background(coral.opacity(targeted ? 0.3 : hovering && ready ? 0.1 : 0))
        }
        .buttonStyle(.plain)
        .disabled(!ready)
        .onHover { hovering = $0 }
        .dropDestination(for: URL.self) { urls, _ in
            guard ready else { return false }
            hub.stage(urls)
            send()
            return true
        } isTargeted: { targeted = $0 && ready }
        .accessibilityHint(hub.staged == nil ? "Chooses files to send" : "Sends the files")
    }

    private var detail: String {
        if hub.asking.contains(device.address) { return "Open MySend there and tap Allow" }
        return ready ? "Online" : "Offline"
    }

    private func send() {
        guard let staged = hub.staged else { return }
        hub.staged = nil
        hub.send(staged, to: device)
    }

    private func pick() {
        if hub.staged != nil { return send() }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.prompt = "Send"
        panel.message = "Choose files or folders to send to \(device.name)"
        NSApp.activate()
        // Closing the panel clears what is staged, so this doesn't go through it.
        guard panel.runModal() == .OK else { return }
        do { hub.send(try Selection(panel.urls), to: device) } catch { hub.problem = error.localizedDescription }
    }
}

private struct TransferRow: View {
    let hub: Hub
    let transfer: Transfer

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).frame(width: 24).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(transfer.title).lineLimit(1).truncationMode(.middle)
                if transfer.isRunning {
                    ProgressView(value: Double(transfer.sent), total: Double(max(1, transfer.bytes))).controlSize(.small)
                }
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if transfer.isRunning {
                Button { hub.cancel(transfer) } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Cancel \(transfer.title)")
            } else if !transfer.paths.isEmpty {
                Button { reveal(transfer.paths) } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Show in Finder")
                    .accessibilityLabel("Show \(transfer.title) in Finder")
            }
        }
        .padding(.horizontal, 10)
    }

    private var icon: String {
        if case .failed = transfer.state { return "exclamationmark.triangle.fill" }
        return transfer.incoming ? "arrow.down.circle.fill" : "arrow.up.circle.fill"
    }

    private var tint: Color { transfer.state == .done || transfer.isRunning ? coral : .secondary }

    private var detail: String {
        let other = "\(transfer.incoming ? "From" : "To") \(transfer.device)"
        return switch transfer.state {
        case .active: "\(other). \(size(transfer.sent)) of \(size(transfer.bytes))"
        case .waiting: "\(other). Reconnecting…"
        case .done: "\(other). \(size(transfer.bytes))"
        case .cancelled: "\(other). Cancelled"
        case .failed(let reason): reason
        }
    }
}

private struct Notice: View {
    let icon, text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout).padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(coral.opacity(0.16), in: .rect(cornerRadius: 10))
    }
}

private func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }
