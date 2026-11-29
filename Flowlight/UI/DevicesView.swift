import SwiftUI

/// The channels that aren't the network.
///
/// A Mac sends and receives over more than TCP and UDP, and Flowlight was blind to the rest. This screen covers
/// what it can honestly cover: which devices are paired or attached, which apps are built to use them, and when
/// that changed. It does not report bytes, because macOS does not account for these per app and a number invented
/// here would be worse than no number.
struct DevicesView: View {
    var embedded = false
    @EnvironmentObject var monitor: TrafficMonitor

    var body: some View {
        DevicesContent(store: monitor.devices, embedded: embedded)
    }
}

private struct DevicesContent: View {
    @ObservedObject var store: DeviceStore
    var embedded: Bool
    @State private var showBluetoothApps = false

    @ViewBuilder var body: some View {
        if embedded {
            VStack(alignment: .leading, spacing: 12) {
                embeddedControls
                deviceContent
            }
        } else {
            deviceContent.mainPageActions(for: .sources) {
                if store.isWatchingAnything { refreshButton }
                channelMenu
            }
        }
    }

    @ViewBuilder
    private var deviceContent: some View {
        if store.isWatchingAnything {
            if embedded {
                sections
            } else {
                ScrollView { sections.padding(Measure.gutter) }
            }
        } else {
            offer
        }
    }

    private var embeddedControls: some View {
        HStack(spacing: 8) {
            channelMenu
            if store.isWatchingAnything { refreshButton }
            Spacer(minLength: 0)
        }
        .controlSize(.small)
    }

    private var refreshButton: some View {
        Button { store.refresh() } label: { Label(L("Refresh"), systemImage: "arrow.clockwise") }
            .keyboardShortcut("r", modifiers: .command)
            .help(L("Read the device list again now (⌘R)"))
    }

    private var channelMenu: some View {
        Menu {
            Toggle(L("Watch Bluetooth"), isOn: Binding(get: { store.watchingBluetooth },
                                                    set: { store.watchingBluetooth = $0 }))
            Toggle(L("Watch USB and external storage"), isOn: Binding(get: { store.watchingUSB },
                                                                   set: { store.watchingUSB = $0 }))
            Toggle(L("Watch camera activity"), isOn: Binding(get: { store.watchingCamera },
                                                            set: { store.watchingCamera = $0 }))
        } label: {
            Label(L("Channels"), systemImage: "switch.2")
        }
        .help(L("Choose which channels Flowlight watches"))
    }

    /// Nothing is on yet. The offer says what each channel can and can't tell you before it is switched on, rather
    /// than after.
    private var offer: some View {
        ContentUnavailableView {
            Label(L("Nothing but the network is being watched"), systemImage: "dot.radiowaves.left.and.right")
        } description: {
            Text(L("Bluetooth, USB and camera activity are off until you turn them on. They need no new permission — they're off because watching them widens what Flowlight looks at, and that should be your decision rather than something an update did.\n\nBluetooth and USB show what is connected. Camera activity shows whether each camera is active, not which app is using it. Flowlight never opens the camera or reads frames."))
        } actions: {
            Button(L("Watch Bluetooth")) { store.watchingBluetooth = true }
            Button(L("Watch USB and external storage")) { store.watchingUSB = true }
            Button(L("Watch camera activity")) { store.watchingCamera = true }
        }
    }

    // MARK: The screen

    private var sections: some View {
        LazyVStack(alignment: .leading, spacing: 18) {
            accounting
            if store.watchingBluetooth { bluetoothSection }
            if store.watchingUSB { usbSection }
            if store.watchingCamera { cameraSection }
            if !store.events.isEmpty { historySection }
        }
    }

    /// The limit both channels share, said once at the top rather than twice further down. Someone arriving here
    /// from a screen full of byte counts will look for them, and the first thing the screen should do is explain
    /// why there aren't any.
    private var accounting: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "number").font(.caption)
            Text(L("No payloads or invented attribution. Bluetooth and USB show attachment, while camera monitoring reads only each device's active state. macOS exposes no public camera-owner identity here, so Flowlight names the camera, never guesses the app, and never reads frames."))
                .font(.caption)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
    }

    // MARK: Bluetooth

    private var bluetoothSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            heading(bluetoothHeading)
            card {
                if store.bluetooth.isEmpty {
                    placeholder(L("Nothing paired, or the list hasn't been read yet."))
                } else {
                    ForEach(Array(store.bluetooth.enumerated()), id: \.element.id) { index, device in
                        if index > 0 { Divider().padding(.leading, 50) }
                        DeviceRow(device: device).entrance()
                    }
                }
                if !store.bluetoothApps.isEmpty {
                    Divider()
                    bluetoothApps
                }
            }
            footnote(L("Paired devices and whether they're connected, read from the system every half minute. The byte-level traces that would give a throughput number need Apple's PacketLogger profile, which an app can't read."))
        }
    }

    private var bluetoothHeading: String {
        guard !store.bluetooth.isEmpty else { return L("Bluetooth") }
        return L("Bluetooth · %lld connected of %lld paired", store.bluetooth.filter(\.connected).count, store.bluetooth.count)
    }

    /// Who is built to use the radio. It sits folded away because it is a long list of apps that are merely
    /// capable — the devices above are the ones actually doing something.
    private var bluetoothApps: some View {
        VStack(alignment: .leading, spacing: 0) {
            FullWidthDisclosureHeader(isExpanded: $showBluetoothApps, horizontalPadding: 12, verticalPadding: 10) {
                Text(L("%lld apps are built to use Bluetooth", store.bluetoothApps.count))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if showBluetoothApps {
                bluetoothAppsList
            }
        }
    }

    private var bluetoothAppsList: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(store.bluetoothApps) { app in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(app.name).font(.callout).lineLimit(1)
                    Text(app.bluetoothPurpose ?? "")
                        .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                }
            }
            Text(L("This is each app saying so in its own Info.plist — who asked for Bluetooth, not who macOS granted it to. That second list lives in a database an app can't read, and Flowlight would rather name the difference than blur it."))
                .font(.caption2).foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
        }
        .padding(.leading, 12 + 10 + Spacing.s)
        .padding(.trailing, 12)
        .padding(.bottom, 10)
    }

    // MARK: USB

    private var usbSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            heading(store.usb.isEmpty || store.usbScanAvailable == false ? L("USB and external storage")
                                      : L("USB and external storage · %lld attached", store.usb.count))
            if store.usbScanAvailable == false {
                footnote(L("USB scan unavailable. USB entries are from the last successful scan. Mounted volumes still update."))
            }
            card {
                if store.usb.isEmpty {
                    placeholder(L("Nothing attached, or the list hasn't been read yet."))
                } else {
                    ForEach(Array(store.usb.enumerated()), id: \.element.id) { index, device in
                        if index > 0 { Divider().padding(.leading, 50) }
                        DeviceRow(device: device).entrance()
                    }
                }
            }
            footnote(L("Devices attached over USB and volumes that appear, with the moment each arrived and left. Throughput isn't here for the same reason it isn't under Bluetooth: macOS doesn't account for it per app."))
        }
    }

    // MARK: Camera

    private var cameraSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            heading(cameraHeading)
            card {
                if store.cameras.isEmpty {
                    placeholder(L("No camera is available, or the device list hasn't been read yet."))
                } else {
                    ForEach(Array(store.cameras.enumerated()), id: \.element.id) { index, camera in
                        if index > 0 { Divider().padding(.leading, 50) }
                        CameraRow(camera: camera).entrance()
                    }
                }
            }
            footnote(L("Flowlight reads only whether each camera is active somewhere on this Mac. macOS does not expose the owning app through this public device signal, so Flowlight does not guess. It never opens a capture session, requests camera access or reads frames."))
        }
    }

    private var cameraHeading: String {
        let active = store.cameras.filter { $0.state == .active }.count
        guard !store.cameras.isEmpty else { return L("Camera activity") }
        return active == 0
            ? L("Camera activity · none active")
            : L("Camera activity · %lld active", active)
    }

    // MARK: What changed

    /// The history is the part of this screen that answers a question about the past, so it sits last and reads
    /// newest first — the same shape the rule feed has.
    private var historySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            heading(L("What changed"))
            card {
                ForEach(Array(store.events.prefix(100).enumerated()), id: \.offset) { index, event in
                    if index > 0 { Divider().padding(.leading, 42) }
                    DeviceEventRow(event: event)
                }
            }
        }
        .entrance()
    }

    // MARK: Furniture

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.tertiary)
            .textCase(.uppercase)
            .padding(.leading, 2)
    }

    /// What the section can and can't tell you, under the section rather than inside it. It is worth reading once
    /// and not worth re-reading every time the list is scanned, and type that size says so.
    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 2)
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 10)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// One device: what it is, what it says about itself, and whether it is live right now.
///
/// The name leads because that is what someone is looking for; what the device calls itself and its identifier sit
/// under it in monospace, because they are quoted from the device rather than written here. Connectedness is the
/// one thing that changes while the screen is open, so it gets the right-hand edge and the only moving part.
private struct DeviceRow: View {
    let device: PeripheralDevice

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            glyph
            VStack(alignment: .leading, spacing: 3) {
                Text(device.name)
                    .font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 6) {
                    if !facts.isEmpty {
                        Text(facts).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                        Text("·").font(.caption).foregroundStyle(.quaternary)
                    }
                    Text(device.id)
                        .font(.caption.monospaced()).foregroundStyle(.tertiary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(L("How Flowlight recognises this device between sightings"))
                }
            }
            Spacer(minLength: 8)
            state
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    private var glyph: some View {
        let tint: Color = device.connected ? FL.good : .secondary
        return Image(systemName: device.kind.icon)
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .frame(width: 26, height: 26)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
            .accessibilityHidden(true)
    }

    private var state: some View {
        HStack(spacing: 5) {
            LiveDot(color: device.connected ? FL.good : .secondary, active: device.connected, size: 6)
            Text(stateWord)
                .font(.caption)
                .foregroundStyle(device.connected ? HierarchicalShapeStyle.secondary : .tertiary)
        }
        .padding(.top, 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(stateWord)
    }

    /// A paired speaker that is switched off and a drive that is plugged in are both "not doing anything", but
    /// only one of them is a state that changes — so each channel gets the word that is true for it.
    private var stateWord: String {
        switch device.kind {
        case .bluetooth: return device.connected ? L("Connected") : L("Not connected")
        case .usb: return L("Attached")
        case .volume: return L("Mounted")
        case .camera: return device.connected ? L("Active") : L("Inactive")
        }
    }

    /// What the device says it is, and how big it is when that means anything.
    private var facts: String {
        var parts: [String] = []
        if !device.subtitle.isEmpty { parts.append(device.subtitle) }
        if device.capacity > 0 { parts.append(ByteFormat.string(device.capacity)) }
        return parts.joined(separator: " · ")
    }
}

private struct CameraRow: View {
    let camera: CameraDevice

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "video")
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 26, height: 26)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(camera.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 6) {
                    if !camera.manufacturer.isEmpty {
                        Text(camera.manufacturer).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                        Text("·").font(.caption).foregroundStyle(.quaternary)
                    }
                    Text(camera.id)
                        .font(.caption.monospaced()).foregroundStyle(.tertiary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(L("How Flowlight recognises this camera between sightings"))
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 5) {
                LiveDot(color: tint, active: camera.state == .active, size: 6)
                Text(stateWord).font(.caption).foregroundStyle(.secondary)
            }
            .padding(.top, 3)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(stateWord)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    private var stateWord: String {
        switch camera.state {
        case .active: return L("Active")
        case .inactive: return L("Inactive")
        case .unknown: return L("State unavailable")
        }
    }

    private var tint: Color {
        switch camera.state {
        case .active: return FL.warning
        case .inactive, .unknown: return .secondary
        }
    }
}

/// One change in the history. The device is the subject, the change is the verb, and the clock sits where a clock
/// belongs — the same reading order as a rule decision in the feed.
private struct DeviceEventRow: View {
    let event: DeviceEvent

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: event.kind.icon)
                .font(.caption2)
                .foregroundStyle(tint)
                .frame(width: 20, height: 20)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(event.name).font(.callout).lineLimit(1)
                    Text(event.change.title)
                        .font(.caption2)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                if !event.detail.isEmpty {
                    Text(event.detail)
                        .font(.caption.monospaced()).foregroundStyle(.tertiary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            Text(when)
                .font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                .help(event.at.formatted(date: .complete, time: .standard))
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    /// Most of the history is from today, and a column of identical dates is a column of noise. The day is said
    /// only where it isn't obvious, and the whole stamp is a hover away.
    private var when: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(event.at) { return event.at.formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(event.at) {
            return L("Yesterday %@", event.at.formatted(date: .omitted, time: .shortened))
        }
        return event.at.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    private var tint: Color {
        switch event.change {
        case .connected: return FL.good
        case .disconnected: return .secondary
        case .appeared: return .blue
        case .removed: return FL.warning
        case .started: return FL.warning
        case .stopped: return .secondary
        }
    }
}
