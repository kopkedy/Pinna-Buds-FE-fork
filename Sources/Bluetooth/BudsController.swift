import Foundation
import Combine
import CoreBluetooth
import UIKit

/// Connection state shown to the user.
enum LinkState: Equatable {
    case bluetoothOff
    case unauthorized
    case searching          // looking for the buds
    case advertisingOnly    // identified from advertisements, waiting for a GATT link
    case connecting
    case ready              // control path available
    case noControlPath      // connected, but this device has no Samsung data path
    case discoveryFailed    // GATT inventory could not be completed
}

enum ControlCheck: Equatable {
    case idle, checking, unavailable
}

struct BatteryLevels: Equatable {
    var left: Int?
    var right: Int?
    var caseLevel: Int?
    var updated: Date?
    var isEmpty: Bool { left == nil && right == nil && caseLevel == nil }
}

/// A device observed by Core Bluetooth or retrieved from the system.
struct NearbyDevice: Identifiable, Equatable {
    let id: UUID
    var name: String
    var model: BudsModel
    var rssi: Int
    var lastSeen: Date
    var likelyBuds: Bool
    var connectedToPhone: Bool
    var connectable: Bool?
}

struct LogLine: Identifiable {
    let id = UUID()
    let date: Date
    let text: String
}

/// Owns Bluetooth: finds the user's buds, keeps a GATT link to Samsung's data
/// path, and exposes what the buds really report over BLE:
///
/// * **Control** — settings frames written to `A7A48311` are executed.
/// * **Battery** — Samsung advertisement (0x0075) + Battery Service (`180F`).
/// * **Volume** — LE Audio Volume Control Service (`1844`), live in both directions.
/// * **Model / firmware** — Device Information (`180A`).
///
/// The buds never answer on the data path (`A7A48322`): measured on SM-R630
/// with CCCD = 1 and every known query; Samsung routes replies to RFCOMM only
/// (docs/PROTOCOL.md). Settings shown in the app are therefore the last
/// values sent, kept by `SettingsStore`.
final class BudsController: NSObject, ObservableObject {
    /// One controller for the app and its App Intents (Shortcuts, Siri,
    /// Control Center, Action button), so they share the same link.
    static let shared = BudsController()

    static let dataPathService = CBUUID(string: "A7A473E9-19C6-491B-AEA6-7EA92B8F043A")
    static let dataPathRX = CBUUID(string: "A7A48311-19C6-491B-AEA6-7EA92B8F043A")   // phone → buds
    static let dataPathTX = CBUUID(string: "A7A48322-19C6-491B-AEA6-7EA92B8F043A")   // buds → phone
    private static let fastPairService = CBUUID(string: "FE2C")
    private static let fastPairPSM = CBUUID(string: "FE2C1239-8366-4814-8EB0-01DE32100BEA")
    static let batteryService = CBUUID(string: "180F")
    static let batteryLevel = CBUUID(string: "2A19")
    static let deviceInfo = CBUUID(string: "180A")
    static let modelNumber = CBUUID(string: "2A24")
    static let firmware = CBUUID(string: "2A26")
    static let presentation = CBUUID(string: "2904")
    static let volumeService = CBUUID(string: "1844")
    static let volumeState = CBUUID(string: "2B7D")        // [volume 0…255, mute, change counter]
    static let volumeControlPoint = CBUUID(string: "2B7E") // [opcode, change counter, (volume)]
    private static let audioStreamControl = CBUUID(string: "184E")
    private static let knownServices = [dataPathService, batteryService, deviceInfo, volumeService, audioStreamControl]

    @Published private(set) var state: LinkState = .searching {
        didSet {
            guard state != oldValue else { return }
            WidgetSync.shared.update { $0.connected = state == .ready }
            syncLiveActivity()
        }
    }
    @Published private(set) var deviceName: String? {
        didSet { if deviceName != oldValue { WidgetSync.shared.update { $0.deviceName = deviceName } } }
    }
    @Published private(set) var model: BudsModel = .unknown
    @Published private(set) var modelNumber: String?
    @Published private(set) var firmware: String?
    @Published private(set) var battery = BatteryLevels() {
        didSet {
            WidgetSync.shared.update {
                $0.left = battery.left; $0.right = battery.right; $0.caseLevel = battery.caseLevel
            }
        }
    }
    @Published private(set) var volume: Int?
    @Published private(set) var muted = false
    @Published private(set) var nearby: [NearbyDevice] = []
    @Published private(set) var log: [LogLine] = []
    @Published private(set) var lastSendOK: Date?
    @Published private(set) var lastError: String?
    @Published private(set) var controlCheck: ControlCheck = .idle
    @Published private(set) var canProbeFE = false
    @Published private(set) var feProbeResult: String?
    @Published private(set) var feReportedEqualizer: Int?

    var canControl: Bool { state == .ready }
    var showsBatteryOnly: Bool {
        guard model.id == "budsfe" else { return false }
        return state == .advertisingOnly || state == .noControlPath || state == .discoveryFailed ||
            (state == .connecting && controlCheck == .checking)
    }
    let diagnostics = BluetoothDiagnosticsStore()
    var currentDeviceID: UUID? { peripheral?.identifier ?? knownID }
    var hasKnownDevice: Bool { knownID != nil }

    private enum ScanMode { case foreground, background }
    private var scanMode: ScanMode?
    private var pickerOpen = false
    private var nearbyRecords: [UUID: NearbyDevice] = [:]
    private var observedPeripherals: [UUID: CBPeripheral] = [:]
    private var advertisedVendorPeers: [UUID: (peer: CBPeripheral, seen: Date)] = [:]
    private var nearbyManufacturerData: [UUID: Data] = [:]
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var rx: CBCharacteristic?
    private var feReplies = BudsFEReplyStream()
    private var feNotifying = false
    private var feProbeTimer: Timer?
    private var volumeControl: CBCharacteristic?
    private var volumeCounter: UInt8 = 0
    private var batteryRoles: [ObjectIdentifier: Int] = [:]  // 0x010D left, 0x010E right, 0x0110 case
    private var merge = BatteryMerge()
    private var advUpdated: Date?
    private var lowBattery = LowBatteryWatch()
    private var retryTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var token: Data? = UserDefaults.standard.data(forKey: "pinna.adv.token")
    private var knownID: UUID? = UserDefaults.standard.string(forKey: "pinna.peripheral").flatMap(UUID.init)
    /// Every identity that has shown the Samsung data path (the left and right
    /// earbud may each have their own); all of them are waited for at once.
    private var knownIDs: Set<UUID> = Set((UserDefaults.standard.stringArray(forKey: "pinna.peripherals") ?? []).compactMap(UUID.init))
    /// Pending connects to the other known identities.
    private var alternates: [CBPeripheral] = []
    /// When the current connect attempt was (re)issued.
    private var connectIssued: Date?
    private var gattDiscoveryIssued: Date?
    private var restartAfterCancellation: UUID?
    private var controlCheckTimer: Timer?
    private var expiredControlCheck: UUID?
    private var checkedControlPeers: Set<UUID> = []
    private var selectedAdvertisementOnly = UserDefaults.standard.bool(forKey: "pinna.advertisingOnly")
    /// Experimental: request Classic profile transport bridging when
    /// an eligible BLE GATT connection to the same device exists.
    /// This does not expose a raw RFCOMM socket.
    private let connectOptions: [String: Any] = [
        CBConnectPeripheralOptionEnableTransportBridgingKey: true
    ]
    /// After a failed attempt, wait a moment instead of retrying in a tight loop.
    private var retryNotBefore = Date.distantPast

    override init() {
        super.init()
        if let name = UserDefaults.standard.string(forKey: "pinna.name") { deviceName = name }
        if let number = UserDefaults.standard.string(forKey: "pinna.model") {
            modelNumber = number
            model = BudsModel.detect(modelNumber: number, name: deviceName)
        }
        if model == .unknown, let hint = UserDefaults.standard.string(forKey: "pinna.modelHint") {
            model = BudsModel.all.first { $0.id == hint } ?? .unknown
        }
        detectModelByName()
        // Restore identifier: iOS keeps our link alive in the background and
        // relaunches the app with it if the system had to terminate the app.
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionRestoreIdentifierKey: "pinna.central"])
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.resume()
        })
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.backgroundScan()
        })
    }

    deinit {
        retryTimer?.invalidate()
        controlCheckTimer?.invalidate()
        feProbeTimer?.invalidate()
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    // MARK: - Control

    /// Writes one settings frame to the data path. Returns false if not ready.
    @discardableResult
    func send(_ command: BudsCommand) -> Bool {
        guard let p = peripheral, p.state == .connected, let rx, state == .ready else {
            lastError = L("Earbuds are not connected")
            return false
        }
        return writeControl(command, on: p, to: rx)
    }

    /// VERSION_INFO is a read-only Samsung protocol request on a verified endpoint.
    func probeFEReply() {
        guard canProbeFE, feProbeTimer == nil, let p = peripheral, p.state == .connected, let rx else { return }
        if writeControl(.init(0x63, [], "VERSION_INFO"), on: p, to: rx) {
            feProbeResult = "Waiting for Samsung reply…"
            note("FE probe: waiting for VERSION_INFO (0x63) on Samsung TX")
            feProbeTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
                self?.finishFEProbe("Samsung reply timed out")
            }
        } else {
            feProbeResult = "Samsung probe write failed"
        }
    }

    private func finishFEProbe(_ result: String) {
        feProbeTimer?.invalidate()
        feProbeTimer = nil
        feProbeResult = result
        note("FE probe: \(result)")
    }

    private func updateFEProbeAvailability() {
        canProbeFE = model.id == "budsfe" && state == .ready && rx != nil && feNotifying
    }

    private func writeControl(_ command: BudsCommand, on p: CBPeripheral, to rx: CBCharacteristic) -> Bool {
        let frame = FrameCodec.encode(id: command.id, payload: command.payload, legacy: model.legacyFrame)
        let type: CBCharacteristicWriteType = rx.properties.contains(.write) ? .withResponse : .withoutResponse
        guard frame.count <= p.maximumWriteValueLength(for: type),
              type == .withResponse || p.canSendWriteWithoutResponse else {
            lastError = L("Bluetooth write unavailable")
            note("✕ \(command.name): \(lastError ?? "")")
            return false
        }
        p.writeValue(frame, for: rx, type: type)
        note("→ \(command.name) \(BudsFrame.hex(frame)) [ATT \(type == .withResponse ? "write request" : "write command")]")
        if type == .withoutResponse { lastSendOK = Date(); lastError = nil }
        return true
    }

    /// Volume Control Point opcodes (Bluetooth VCS): 0 down, 1 up, 4 set absolute, 5 unmute, 6 mute.
    func stepVolume(up: Bool) { writeVolume([up ? 0x01 : 0x00, volumeCounter]) }
    func setVolume(_ value: Int) { writeVolume([0x04, volumeCounter, UInt8(max(0, min(255, value)))]) }
    func setMuted(_ on: Bool) { writeVolume([on ? 0x06 : 0x05, volumeCounter]) }

    private func writeVolume(_ bytes: [UInt8]) {
        guard let p = peripheral, p.state == .connected, let c = volumeControl else { return }
        p.writeValue(Data(bytes), for: c, type: .withResponse)
        note("→ volume \(BudsFrame.hex(Data(bytes)))")
    }

    // MARK: - Connection

    func reconnect() {
        guard central.state == .poweredOn else { return }
        retryNotBefore = .distantPast
        if peripheral != nil { reissueConnect(reason: "requested") }
        else { resume() }
    }

    /// Prefer an endpoint for the selected buds that iOS already knows has
    /// Samsung GATT. A passive LE event may still have a usable Classic peer.
    func findControlChannel() {
        guard central.state == .poweredOn, let id = knownID, controlCheck != .checking,
              expiredControlCheck == nil, restartAfterCancellation == nil,
              peripheral?.state != .disconnecting, !canControl else { return }
        controlCheck = .checking
        retryNotBefore = .distantPast
        updateScan()
        watchConnectionEvents()
        var candidate = controlCandidate(for: id)
        if candidate == nil && !checkedControlPeers.isEmpty {
            checkedControlPeers.removeAll()
            candidate = controlCandidate(for: id)
        }
        guard let candidate else {
            note("No Core Bluetooth handle for the selected earbuds")
            finishControlCheck(available: false)
            return
        }
        if candidate === peripheral, candidate.state == .connected {
            state = .connecting
            beginGattDiscovery(candidate)
            startControlCheckTimer(for: candidate)
        } else if candidate === peripheral, candidate.state == .connecting {
            startControlCheckTimer(for: candidate)
        } else {
            if candidate === peripheral { peripheral = nil }
            connect(candidate)
        }
    }

    private func controlCandidate(for id: UUID) -> CBPeripheral? {
        let vendorPeers = central.retrieveConnectedPeripherals(withServices: [Self.dataPathService])
        note("GATT service lookup: \(vendorPeers.count) system-connected Samsung vendor peer(s)")
        if let peer = unambiguousControlPeer(vendorPeers) { return peer }
        let cutoff = Date().addingTimeInterval(-30)
        let recent = advertisedVendorPeers.values.filter { $0.seen > cutoff }.map { $0.peer }
        note("GATT advertisement lookup: \(recent.count) Samsung vendor candidate(s)")
        if let peer = unambiguousControlPeer(recent) { return peer }
        let selected = observedPeripherals[id] ?? central.retrievePeripherals(withIdentifiers: [id]).first
        if let peer = [peripheral, selected].compactMap({ $0 }).first(where: {
            !checkedControlPeers.contains($0.identifier) && $0.state != .disconnecting
        }) { return peer }
        return unambiguousControlPeer(central.retrieveConnectedPeripherals(withServices: Self.knownServices))
    }

    /// Forget the remembered buds (e.g. when switching to another pair).
    func forget() {
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        cancelAlternates()
        peripheral = nil; restartAfterCancellation = nil; knownID = nil; knownIDs = []
        advertisedVendorPeers.removeAll()
        clearControlCheck()
        selectedAdvertisementOnly = false
        resetGatt()
        token = nil
        UserDefaults.standard.removeObject(forKey: "pinna.peripherals")
        for key in ["pinna.adv.token", "pinna.peripheral", "pinna.name", "pinna.model", "pinna.modelHint", "pinna.advertisingOnly"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        deviceName = nil; modelNumber = nil; model = .unknown; firmware = nil; volume = nil
        battery = BatteryLevels(); merge = BatteryMerge(); advUpdated = nil
        BatteryHistoryStore.shared.clear()  // the history belongs to the forgotten pair
        state = .searching
        resume()
    }

    /// Selects a connectable GATT device or a Buds advertisement for passive telemetry.
    @discardableResult
    func selectNearbyDevice(_ id: UUID) -> Bool {
        guard central.state == .poweredOn,
              let nearby = nearbyRecords[id],
              let p = observedPeripherals[id] ?? central.retrievePeripherals(withIdentifiers: [id]).first else {
            note("Could not retrieve the selected Bluetooth device")
            return false
        }
        let advertisingOnly = nearby.connectable == false && !nearby.connectedToPhone && p.state != .connected
        guard !advertisingOnly || nearby.likelyBuds else { return false }
        if id != knownID && !knownIDs.contains(id) {
            if let old = peripheral { central.cancelPeripheralConnection(old) }
            cancelAlternates()
            peripheral = nil
            restartAfterCancellation = nil
            clearControlCheck()
            knownIDs.removeAll()
            token = nil; advUpdated = nil; merge = BatteryMerge()
            battery = BatteryLevels(); lowBattery = LowBatteryWatch()
            UserDefaults.standard.removeObject(forKey: "pinna.peripherals")
            UserDefaults.standard.removeObject(forKey: "pinna.adv.token")
            UserDefaults.standard.removeObject(forKey: "pinna.model")
            UserDefaults.standard.removeObject(forKey: "pinna.modelHint")
            modelNumber = nil
            model = .unknown
            resetGatt()
            BatteryHistoryStore.shared.clear()
        }
        knownID = id
        UserDefaults.standard.set(id.uuidString, forKey: "pinna.peripheral")
        if deviceName != nearby.name {
            deviceName = nearby.name
            UserDefaults.standard.set(nearby.name, forKey: "pinna.name")
        }
        if modelNumber == nil { rememberModelHint(nearby.model) }
        if let data = nearbyManufacturerData[id] {
            updateAdvertisementBattery(data, from: id)
        }
        if advertisingOnly && peripheral == nil {
            setAdvertisementOnly(true)
            state = .advertisingOnly
            note("Selected \(tag(p)) for advertisement telemetry")
            findConnectedBuds()
        } else {
            setAdvertisementOnly(false)
            retryNotBefore = .distantPast
            connect(p)
        }
        watchConnectionEvents()
        return true
    }

    func trackPicker(_ enabled: Bool) {
        pickerOpen = enabled
        if enabled { refreshNearby() }
    }

    func captureDiagnostics(_ enabled: Bool) {
        diagnostics.capturing = enabled
        if enabled {
            refreshNearby()
            if let p = peripheral, p.state == .connected {
                for s in p.services ?? [] where s.uuid == Self.fastPairService {
                    readFastPairPSM(on: p, in: s)
                }
            }
        }
    }

    /// Refresh the picker list with devices already connected to the iPhone.
    func refreshNearby() {
        updateCentralDiagnostics()
        if diagnostics.capturing { diagnostics.refreshAudioOutput() }
        guard central.state == .poweredOn, UIApplication.shared.applicationState != .background else { return }
        updateScan()
        let connected = central.retrieveConnectedPeripherals(withServices: Self.knownServices)
        let connectedIDs = Set(connected.map(\.identifier))
        for id in Array(nearbyRecords.keys) where !connectedIDs.contains(id) {
            nearbyRecords[id]?.connectedToPhone = id == peripheral?.identifier && peripheral?.state == .connected
        }
        for p in connected {
            recordNearby(p, localName: nil, manufacturer: nil, rssi: nil, connectable: nil, connected: true)
        }
        for device in nearbyRecords.values { diagnostics.record(device) }
        let oldest = Date().addingTimeInterval(-30)
        for (id, device) in nearbyRecords where device.lastSeen < oldest && !device.connectedToPhone {
            nearbyRecords[id] = nil
            observedPeripherals[id] = nil
            nearbyManufacturerData[id] = nil
        }
        publishNearby()
        diagnostics.publishDevices()
    }

    var logText: String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
        let header = "\(AppInfo.name) \(AppInfo.version) • \(model.name) \(modelNumber ?? "-") fw \(firmware ?? "-") • \(state)"
        return ([header] + log.map { "[\(f.string(from: $0.date))] \($0.text)" }).joined(separator: "\n")
    }

    // MARK: - Internals

    private func note(_ text: String) {
        log.append(LogLine(date: Date(), text: text))
        if log.count > 500 { log.removeFirst(log.count - 500) }
    }

    private func resume() {
        guard central.state == .poweredOn else { return }
        updateScan()
        if peripheral == nil { findConnectedBuds() }
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in
            guard let self = self, self.central.state == .poweredOn,
                  UIApplication.shared.applicationState == .active else { return }
            if self.peripheral == nil {
                self.findConnectedBuds()
            } else if self.state == .connecting, self.peripheral?.state != .connected,
                      let issued = self.connectIssued, Date().timeIntervalSince(issued) > 150 {
                // After Bluetooth is toggled or the case is reopened a pending
                // connect can go stale; issue a fresh one.
                // Only a rare safety net: a single earbud answers seldom, and
                // cancelling every 30 s kept missing it (log 1.6.0, right bud only).
                self.reissueConnect(reason: "still connecting after 150 s")
            } else if self.state == .connecting, let issued = self.gattDiscoveryIssued,
                      Date().timeIntervalSince(issued) > 25 {
                self.state = .discoveryFailed
                self.reportBluetoothError("GATT discovery timed out", nil)
            }
            self.updateScan()
            self.refreshBattery()
        }
        refreshBattery()
        syncLiveActivity()   // a Live Activity can only be started while the app is open
        watchConnectionEvents()
    }

    /// The buds don't reliably notify battery changes (stuck at 59 % while
    /// really 52 %, 1.8.1), so re-read it on open and while the app is active.
    private func refreshBattery() {
        guard let p = peripheral, p.state == .connected else { return }
        for s in p.services ?? [] where s.uuid == Self.batteryService {
            for c in s.characteristics ?? [] where c.uuid == Self.batteryLevel && c.properties.contains(.read) {
                p.readValue(for: c)
            }
        }
    }

    /// iOS reports when the buds connect to the phone (e.g. audio after the
    /// case is opened); that is the moment to bring up our LE link too.
    private func watchConnectionEvents() {
        guard central.state == .poweredOn else { return }
        if model.id == "budsfe" && selectedAdvertisementOnly {
            // The system's GATT/BR-EDR identity can differ from the LE broadcaster.
            central.registerForConnectionEvents(options: [.serviceUUIDs: [Self.dataPathService]])
            return
        }
        let ids = Array(knownIDs.union(knownID.map { [$0] } ?? []))
        guard !ids.isEmpty else { return }
        central.registerForConnectionEvents(options: [.peripheralUUIDs: ids])
    }

    /// Short identity tag for the log, e.g. "Sluchovody [9FD1]".
    private func tag(_ p: CBPeripheral) -> String {
        "\(p.name ?? "?") [\(p.identifier.uuidString.prefix(4))]"
    }

    /// Also wait for every other known identity; whichever answers first wins.
    private func startAlternates(except id: UUID) {
        cancelAlternates()
        for other in knownIDs where other != id {
            guard let p = central.retrievePeripherals(withIdentifiers: [other]).first else { continue }
            p.delegate = self
            alternates.append(p)
            central.connect(p, options: connectOptions)
            note("Also waiting for \(tag(p))")
        }
    }

    private func cancelAlternates() {
        for p in alternates { central.cancelPeripheralConnection(p) }
        alternates.removeAll()
    }

    private func rememberIdentity(_ id: UUID) {
        guard !knownIDs.contains(id) else { return }
        knownIDs.insert(id)
        UserDefaults.standard.set(knownIDs.map(\.uuidString), forKey: "pinna.peripherals")
        note("Known earbud identities: \(knownIDs.count)")
        watchConnectionEvents()
    }

    /// Wait for cancellation before reusing the peripheral. Otherwise its
    /// old disconnect callback can interfere with the new connection attempt.
    private func reissueConnect(reason: String) {
        guard central.state == .poweredOn, let p = peripheral, restartAfterCancellation == nil else { return }
        note("Reconnecting (\(reason))")
        cancelAlternates()
        resetGatt()
        state = .connecting
        if p.state == .disconnected {
            peripheral = nil
            connect(p)
        } else {
            restartAfterCancellation = p.identifier
            central.cancelPeripheralConnection(p)
        }
    }

    private func backgroundScan() { updateScan(inBackground: true) }

    private func updateScan(inBackground: Bool? = nil) {
        guard central.state == .poweredOn else { return }
        let background = inBackground ?? (UIApplication.shared.applicationState == .background)
        let requested: ScanMode? = background ? (state == .ready ? nil : .background) : .foreground
        if scanMode == requested && central.isScanning == (requested != nil) { return }
        if central.isScanning { central.stopScan() }
        scanMode = requested
        switch requested {
        case .foreground:
            // The vendor UUID need not appear in the advertisement. This
            // unfiltered scan also covers advertising-only peripherals.
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        case .background:
            central.scanForPeripherals(withServices: [Self.audioStreamControl, Self.dataPathService], options: nil)
        case nil:
            break
        }
        updateCentralDiagnostics()
    }

    private func updateCentralDiagnostics() {
        diagnostics.updateCentral(state: central.state, authorization: CBCentralManager.authorization,
                                  scan: central.isScanning ? (scanMode == .background ? "Filtered background" : "Unfiltered foreground") : "Stopped")
    }

    /// Only Samsung buds expose the data path service, so any match is a pair
    /// of buds even when the user renamed them.
    private func findConnectedBuds() {
        let connected = central.retrieveConnectedPeripherals(withServices: Self.knownServices)
        if let id = knownID {
            let alreadyConnected = connected.first { $0.identifier == id && !checkedControlPeers.contains(id) } ??
                connected.first { knownIDs.contains($0.identifier) }
            if let p = alreadyConnected ??
                (selectedAdvertisementOnly ? nil : central.retrievePeripherals(withIdentifiers: [id]).first) {
                connect(p)
            } else if selectedAdvertisementOnly {
                state = .advertisingOnly
                // The system can expose GATT through a different UUID from the
                // passive battery advertisement when the headset is already paired.
                if let p = unambiguousControlPeer(central.retrieveConnectedPeripherals(withServices: [Self.dataPathService])) {
                    connect(p)
                }
            }
        } else if let p = central.retrieveConnectedPeripherals(withServices: [Self.dataPathService]).first ??
            connected.first(where: { BudsModel.looksLikeBuds($0.name) }) {
            connect(p)
        }
    }

    private func unambiguousControlPeer(_ peers: [CBPeripheral]) -> CBPeripheral? {
        let candidates = peers.filter { !checkedControlPeers.contains($0.identifier) && $0.state != .disconnecting }
        if let exact = candidates.first(where: { $0.identifier == knownID }) { return exact }
        guard let index = model.controlPeerIndex(names: candidates.map(\.name), selectedName: deviceName) else { return nil }
        return candidates[index]
    }

    private func connect(_ p: CBPeripheral) {
        guard Date() >= retryNotBefore, p.identifier != expiredControlCheck else { return }
        // A second connect to the same buds would cancel the pending one.
        if let current = peripheral, current.identifier == p.identifier, state == .connecting || state == .ready { return }
        if let old = peripheral, old.identifier != p.identifier { central.cancelPeripheralConnection(old) }
        if peripheral !== p { resetGatt() }
        restartAfterCancellation = nil
        peripheral = p
        p.delegate = self
        state = .connecting
        connectIssued = Date()
        note("Connecting to \(tag(p))")
        if controlCheck == .checking || (selectedAdvertisementOnly && model.id == "budsfe") {
            startControlCheckTimer(for: p)
        }
        central.connect(p, options: connectOptions)
        startAlternates(except: p.identifier)
    }

    private func recordNearby(_ p: CBPeripheral, localName: String?, manufacturer: Data?,
                             rssi: Int?, connectable: Bool?, connected: Bool) {
        let id = p.identifier
        let old = nearbyRecords[id]
        let identity = AdvertisementDecoder.identity(localName: localName, peripheralName: p.name, manufacturer: manufacturer)
        let hintedModel = identity.model == .unknown ? old?.model ?? .unknown : identity.model
        let previousName = old?.name == L("Unnamed") ? nil : old?.name
        let peripheralName = p.name.flatMap { $0.isEmpty ? nil : $0 }
        let name = localName ?? previousName ?? peripheralName ?? (hintedModel == .unknown ? L("Unnamed") : hintedModel.name)
        nearbyRecords[id] = NearbyDevice(id: id, name: name, model: hintedModel, rssi: rssi ?? old?.rssi ?? 0,
                                         lastSeen: Date(), likelyBuds: identity.likelyBuds || old?.likelyBuds == true ||
                                            id == knownID || knownIDs.contains(id),
                                         connectedToPhone: connected || old?.connectedToPhone == true,
                                         connectable: connectable ?? old?.connectable)
        observedPeripherals[id] = p
        if let manufacturer { nearbyManufacturerData[id] = manufacturer }
    }

    private func publishNearby() {
        guard pickerOpen else { return }
        nearby = nearbyRecords.values.sorted {
            ($0.likelyBuds ? 1 : 0, $0.rssi, $0.id.uuidString) >
            ($1.likelyBuds ? 1 : 0, $1.rssi, $1.id.uuidString)
        }
    }

    private func setAdvertisementOnly(_ value: Bool) {
        selectedAdvertisementOnly = value
        UserDefaults.standard.set(value, forKey: "pinna.advertisingOnly")
    }

    private func startControlCheckTimer(for p: CBPeripheral) {
        controlCheckTimer?.invalidate()
        controlCheck = .checking
        let id = p.identifier
        controlCheckTimer = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in
            guard let self, let current = self.peripheral, current.identifier == id, self.controlCheck == .checking else { return }
            self.note("Control check timed out for \(self.tag(current))")
            self.cancelAlternates()
            self.finishControlCheck(available: false)
            if current.state == .connected {
                self.state = .discoveryFailed
            } else {
                self.state = self.selectedAdvertisementOnly ? .advertisingOnly : .searching
                if current.state == .disconnected {
                    self.peripheral = nil
                } else {
                    self.expiredControlCheck = id
                    self.central.cancelPeripheralConnection(current)
                }
            }
        }
    }

    private func finishControlCheck(available: Bool) {
        guard controlCheck == .checking else { return }
        if !available, let p = peripheral { checkedControlPeers.insert(p.identifier) }
        controlCheckTimer?.invalidate()
        controlCheckTimer = nil
        controlCheck = available ? .idle : .unavailable
    }

    private func clearControlCheck() {
        controlCheckTimer?.invalidate()
        controlCheckTimer = nil
        controlCheck = .idle
        expiredControlCheck = nil
        checkedControlPeers.removeAll()
    }

    private func resetGatt() {
        rx = nil; volumeControl = nil; volume = nil; muted = false; volumeCounter = 0
        if feProbeTimer != nil { finishFEProbe("Samsung probe interrupted") }
        feReplies = BudsFEReplyStream()
        feNotifying = false
        updateFEProbeAvailability()
        feReportedEqualizer = nil
        batteryRoles.removeAll()
        merge.clear(.gatt)
        firmware = nil
        gattDiscoveryIssued = nil
        diagnostics.clearGatt()
    }

    private func beginGattDiscovery(_ p: CBPeripheral) {
        resetGatt()
        gattDiscoveryIssued = Date()
        diagnostics.beginGatt(for: p.identifier)
        // Discover every exposed service. The diagnostic inventory remains
        // useful on firmware without the Samsung vendor service.
        p.discoverServices(nil)
    }

    @discardableResult
    private func updateAdvertisementBattery(_ data: Data, from id: UUID) -> Bool {
        let belongsToSelection = id == knownID || id == peripheral?.identifier || knownIDs.contains(id)
        guard belongsToSelection || token != nil,
              let decoded = AdvertisementDecoder.decode(data, tokens: token.map { [$0] } ?? []),
              let advertisedToken = decoded.token else { return false }
        if token == nil, belongsToSelection, decoded.hasBatteryValues {
            token = advertisedToken
            UserDefaults.standard.set(advertisedToken, forKey: "pinna.adv.token")
        }
        guard advertisedToken == token else { return false }
        if decoded.hasBatteryValues {
            merge.set(.adv, BatteryMerge.left, decoded.a)
            merge.set(.adv, BatteryMerge.right, decoded.b)
            merge.set(.adv, BatteryMerge.caseRole, decoded.caseLevel)
            advUpdated = Date()
            publishBattery()
        }
        return true
    }

    private func rememberModelHint(_ hint: BudsModel) {
        guard hint != .unknown else { return }
        model = hint
        UserDefaults.standard.set(hint.id, forKey: "pinna.modelHint")
    }

    /// Some earbuds never report a model number (Buds Core, issue #3); the name still tells.
    private func detectModelByName() {
        if model == .unknown { model = BudsModel.detect(modelNumber: nil, name: deviceName) }
    }

    private func publishBattery() {
        let merged = BatteryLevels(left: merge.value(BatteryMerge.left), right: merge.value(BatteryMerge.right),
                                   caseLevel: merge.value(BatteryMerge.caseRole),
                                   updated: merge.hasGATT ? Date() : advUpdated)
        let changed = (merged.left, merged.right, merged.caseLevel) != (battery.left, battery.right, battery.caseLevel)
        // Same values: refresh the "updated" time at most every 30 s, not on every packet.
        if !changed, let last = battery.updated, let now = merged.updated, now.timeIntervalSince(last) < 30 { return }
        guard merged != battery else { return }
        battery = merged
        BatteryHistoryStore.shared.record(merged)
        guard changed else { return }
        let t = { (v: Int?) in v.map { "\($0)" } ?? "–" }
        note("Battery L \(t(merged.left)) R \(t(merged.right)) case \(t(merged.caseLevel))")
        if UserDefaults.standard.bool(forKey: BatteryAlerts.enabledKey) {
            for (role, side) in [(BatteryMerge.left, L("Left")), (BatteryMerge.right, L("Right"))]
            where lowBattery.shouldAlert(role, merge.value(role)) {
                BatteryAlerts.post(side: side, level: merge.value(role) ?? 0)
                note("Low battery alert: \(side)")
            }
        }
        syncLiveActivity()
    }

    /// Starts, updates or ends the battery Live Activity to match the current state.
    func syncLiveActivity() {
        LiveBattery.sync(name: deviceName, battery: battery, connected: state == .ready,
                         appActive: UIApplication.shared.applicationState == .active)
    }
}

// MARK: - CBCentralManagerDelegate

extension BudsController: CBCentralManagerDelegate {
    /// Called before `centralManagerDidUpdateState` when iOS relaunches the
    /// app in the background or hands back a link kept while it was closed.
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let list = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
              let p = list.first(where: { $0.identifier == knownID }) ?? list.first else { return }
        peripheral = p
        p.delegate = self
        connectIssued = p.state == .connected ? nil : Date()
        state = .connecting
        note("Restored link to \(tag(p)) (\(p.state == .connected ? "connected" : "pending"))")
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        updateCentralDiagnostics()
        note("Bluetooth: \(diagnostics.managerState) / \(diagnostics.authorization)")
        switch central.state {
        case .poweredOn:
            if state == .bluetoothOff || state == .unauthorized { state = .searching }
            if let p = peripheral, rx == nil {
                // A restored link: services must be discovered again; a restored
                // pending connect is re-issued so it keeps running.
                if p.state == .connected {
                    beginGattDiscovery(p)
                } else if p.state == .disconnected {
                    connectIssued = Date()
                    central.connect(p, options: connectOptions)
                }
                if selectedAdvertisementOnly && model.id == "budsfe" {
                    startControlCheckTimer(for: p)
                }
            }
            resume()
        default:
            state = central.state == .unauthorized ? .unauthorized : .bluetoothOff
            peripheral = nil
            alternates.removeAll()
            restartAfterCancellation = nil
            clearControlCheck()
            scanMode = nil
            nearbyRecords.removeAll()
            nearbyManufacturerData.removeAll()
            observedPeripherals.removeAll()
            advertisedVendorPeers.removeAll()
            nearby = []
            resetGatt()
            publishBattery()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData a: [String: Any], rssi: NSNumber) {
        guard central.state == .poweredOn else { return }
        let manufacturer = a[CBAdvertisementDataManufacturerDataKey] as? Data
        let connectable = (a[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue
        let localName = (a[CBAdvertisementDataLocalNameKey] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let matchesSet = manufacturer.map { updateAdvertisementBattery($0, from: p.identifier) } == true
        let isRemembered = p.identifier == knownID || knownIDs.contains(p.identifier)
        if model == .unknown, isRemembered || p === peripheral || matchesSet,
           let color = manufacturer.flatMap(AdvertisementDecoder.modelColorID) {
            rememberModelHint(BudsModel.detect(colorID: color))
        }
        if pickerOpen || diagnostics.capturing {
            recordNearby(p, localName: localName, manufacturer: manufacturer, rssi: rssi.intValue,
                         connectable: connectable, connected: p.state == .connected)
            if let device = nearbyRecords[p.identifier] { diagnostics.record(device, advertisement: a) }
        }
        if connectable != false || p.state == .connected {
            // In LE Audio each earbud is its own LE device with its own identity
            // but the same name; the other earbud advertises the Samsung data
            // path in its service data (measured: [8E49] next to [9FD1]).
            let serviceData = (a[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data]) ?? [:]
            let advertisedServices = (a[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
            let offersVendorService = serviceData[Self.dataPathService] != nil || advertisedServices.contains(Self.dataPathService)
            if offersVendorService, model.id == "budsfe" {
                let now = Date()
                advertisedVendorPeers = advertisedVendorPeers.filter { now.timeIntervalSince($0.value.seen) < 30 }
                advertisedVendorPeers[p.identifier] = (p, now)
            }
            if model.id != "budsfe", serviceData[Self.dataPathService] != nil, !knownIDs.contains(p.identifier),
               let ours = deviceName, localName == ours || p.name == ours {
                note("Found the other earbud \(tag(p))")
                rememberIdentity(p.identifier)
            }
            if !checkedControlPeers.contains(p.identifier),
               isRemembered || (selectedAdvertisementOnly && matchesSet && connectable == true) {
                if peripheral == nil {
                    connect(p)
                } else if state == .connecting, restartAfterCancellation == nil, p.identifier != peripheral?.identifier,
                          !alternates.contains(where: { $0.identifier == p.identifier }) {
                    // It is advertising right now: wait for it next to the main attempt.
                    p.delegate = self
                    alternates.append(p)
                    central.connect(p, options: connectOptions)
                    note("Also waiting for \(tag(p))")
                }
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        let isAlternate = alternates.contains { $0 === p }
        guard p === peripheral || isAlternate else { return }
        if p.identifier == restartAfterCancellation || p.identifier == expiredControlCheck {
            central.cancelPeripheralConnection(p)
            return
        }
        if isAlternate {
            // The other earbud answered first: use it and drop the main attempt.
            if let old = peripheral, old !== p { central.cancelPeripheralConnection(old) }
            alternates.removeAll { $0 === p }
        }
        cancelAlternates()
        peripheral = p
        p.delegate = self
        connectIssued = nil
        if controlCheck != .checking {
            rememberConnectedPeer(p)
        } else if isAlternate {
            startControlCheckTimer(for: p)
        }
        note("Connected to \(tag(p))")
        lastError = nil
        if let data = nearbyManufacturerData[p.identifier] { updateAdvertisementBattery(data, from: p.identifier) }
        beginGattDiscovery(p)
    }

    func centralManager(_ central: CBCentralManager, connectionEventDidOccur event: CBConnectionEvent, for p: CBPeripheral) {
        // iOS also reports our own LE link here, so this must never cancel
        // anything; it only starts a connect when none is pending.
        guard event == .peerConnected else { return }
        if model.id == "budsfe" && selectedAdvertisementOnly {
            note("System connection event for Samsung GATT: \(tag(p))")
            let connected = central.retrieveConnectedPeripherals(withServices: [Self.dataPathService])
            let wasSelected = p.identifier == knownID || knownIDs.contains(p.identifier)
            guard wasSelected || unambiguousControlPeer(connected)?.identifier == p.identifier else { return }
            checkedControlPeers.remove(p.identifier)
            if peripheral == nil {
                connect(p)
            } else if (peripheral?.state == .connecting || state == .noControlPath || state == .discoveryFailed),
                      peripheral?.identifier != p.identifier,
                      restartAfterCancellation == nil, expiredControlCheck == nil {
                connect(p)
            }
        } else if peripheral == nil, p.identifier == knownID || knownIDs.contains(p.identifier) {
            checkedControlPeers.remove(p.identifier)
            note("Earbuds connected to the phone")
            connect(p)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        alternates.removeAll { $0 === p }
        if finishExpiredControlCheck(p) { return }
        guard p === peripheral else { return }
        if finishCancellation(p) { return }
        reportBluetoothError("Connection failed for \(tag(p))", error)
        finishControlCheck(available: false)
        cancelAlternates()
        retryNotBefore = Date().addingTimeInterval(3)
        peripheral = nil
        resetGatt()
        state = selectedAdvertisementOnly ? .advertisingOnly : .searching
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        alternates.removeAll { $0 === p }
        if finishExpiredControlCheck(p) { return }
        guard p === peripheral else { return }
        if finishCancellation(p) { return }
        if let error { reportBluetoothError("Disconnected \(tag(p))", error) }
        else { note("Disconnected \(tag(p))") }
        resetGatt()
        publishBattery()
        if controlCheck == .checking || selectedAdvertisementOnly {
            finishControlCheck(available: false)
            peripheral = nil
            state = selectedAdvertisementOnly ? .advertisingOnly : .searching
            return
        }
        if central.state == .poweredOn {
            // Reconnect right away; iOS completes it when the buds are back.
            state = .connecting
            connectIssued = Date()
            central.connect(p, options: connectOptions)
            startAlternates(except: p.identifier)
            if UIApplication.shared.applicationState == .background { backgroundScan() }
        } else {
            peripheral = nil
        }
    }

    private func finishCancellation(_ p: CBPeripheral) -> Bool {
        guard restartAfterCancellation == p.identifier else { return false }
        restartAfterCancellation = nil
        peripheral = nil
        if central.state == .poweredOn { connect(p) }
        return true
    }

    private func finishExpiredControlCheck(_ p: CBPeripheral) -> Bool {
        guard expiredControlCheck == p.identifier else { return false }
        expiredControlCheck = nil
        if peripheral === p { peripheral = nil }
        return true
    }

    private func rememberConnectedPeer(_ p: CBPeripheral) {
        knownID = p.identifier
        setAdvertisementOnly(false)
        UserDefaults.standard.set(p.identifier.uuidString, forKey: "pinna.peripheral")
        if let name = p.name {
            deviceName = name
            UserDefaults.standard.set(name, forKey: "pinna.name")
        }
        detectModelByName()
        watchConnectionEvents()
    }

    private func reportBluetoothError(_ operation: String, _ error: Error?) {
        let ns = error.map { $0 as NSError }
        let detail = ns.map { "\($0.localizedDescription) (\($0.domain) \($0.code))" }
        let text = detail.map { "\(operation): \($0)" } ?? operation
        lastError = text
        note("✕ \(text)")
    }

    /// This characteristic describes Google's Message Stream. Reading it is
    /// diagnostic evidence about the device on the current GATT link.
    private func readFastPairPSM(on p: CBPeripheral, in s: CBService) {
        guard diagnostics.capturing, model.id == "budsfe",
              let c = s.characteristics?.first(where: { $0.uuid == Self.fastPairPSM && $0.properties.contains(.read) })
        else { return }
        note("Fast Pair L2CAP PSM characteristic found; reading its published value")
        p.readValue(for: c)
    }
}

// MARK: - CBPeripheralDelegate

extension BudsController: CBPeripheralDelegate {
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard p === peripheral, p.state == .connected, restartAfterCancellation == nil else { return }
        if let error {
            reportBluetoothError("Service discovery failed for \(tag(p))", error)
            state = .discoveryFailed
            finishControlCheck(available: false)
            return
        }
        let services = p.services ?? []
        diagnostics.recordGatt(p)
        if !services.contains(where: { $0.uuid == Self.dataPathService }) {
            state = .noControlPath
            finishControlCheck(available: false)
            note("GATT connected; Samsung data service unavailable")
        }
        for s in services { p.discoverCharacteristics(nil, for: s) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard p === peripheral, p.state == .connected, restartAfterCancellation == nil else { return }
        if let error {
            reportBluetoothError("Characteristic discovery failed for \(s.uuid.uuidString)", error)
            if s.uuid == Self.dataPathService, rx == nil {
                state = .discoveryFailed
                finishControlCheck(available: false)
            }
            return
        }
        diagnostics.recordGatt(p)
        if s.uuid == Self.fastPairService { readFastPairPSM(on: p, in: s) }
        for c in s.characteristics ?? [] {
            switch (s.uuid, c.uuid) {
            case (Self.dataPathService, Self.dataPathRX) where
                c.properties.contains(.write) || c.properties.contains(.writeWithoutResponse):
                rx = c
                if selectedAdvertisementOnly || controlCheck == .checking || controlCheck == .unavailable {
                    rememberConnectedPeer(p)
                    finishControlCheck(available: true)
                    controlCheck = .idle
                }
                rememberIdentity(p.identifier)
                state = .ready
                updateFEProbeAvailability()
                note("Samsung GATT write characteristic found; firmware reply not yet verified")
                updateScan()
            case (Self.dataPathService, Self.dataPathTX):
                subscribe(to: c, on: p)
            case (Self.batteryService, Self.batteryLevel):
                p.discoverDescriptors(for: c)
                if c.properties.contains(.read) { p.readValue(for: c) }
                subscribe(to: c, on: p)
            case (Self.deviceInfo, Self.modelNumber), (Self.deviceInfo, Self.firmware):
                if c.properties.contains(.read) { p.readValue(for: c) }
            case (Self.volumeService, Self.volumeState):
                if c.properties.contains(.read) { p.readValue(for: c) }
                subscribe(to: c, on: p)
            case (Self.volumeService, Self.volumeControlPoint) where c.properties.contains(.write):
                volumeControl = c
            default:
                break
            }
        }
        if s.uuid == Self.dataPathService, rx == nil {
            state = .noControlPath
            finishControlCheck(available: false)
            note("Samsung GATT service has no supported write characteristic")
        }
    }

    private func subscribe(to characteristic: CBCharacteristic, on peripheral: CBPeripheral) {
        if characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) {
            peripheral.setNotifyValue(true, for: characteristic)
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard p === peripheral, p.state == .connected, restartAfterCancellation == nil else { return }
        if let error { reportBluetoothError("Subscription failed for \(c.uuid.uuidString)", error) }
        if c.uuid == Self.dataPathTX && c.service?.uuid == Self.dataPathService {
            feNotifying = error == nil && c.isNotifying
            updateFEProbeAvailability()
            if feNotifying { note("Samsung GATT notifications subscribed") }
        }
    }

    func peripheral(_ p: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard p === peripheral, p.state == .connected, restartAfterCancellation == nil else { return }
        state = .connecting
        note("Services changed for \(tag(p))")
        beginGattDiscovery(p)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverDescriptorsFor c: CBCharacteristic, error: Error?) {
        guard p === peripheral, p.state == .connected, restartAfterCancellation == nil else { return }
        if let error { reportBluetoothError("Descriptor discovery failed for \(c.uuid.uuidString)", error); return }
        for d in c.descriptors ?? [] where d.uuid == Self.presentation { p.readValue(for: d) }
    }

    /// Battery Service instances are labelled by their 2904 description:
    /// 0x010D left, 0x010E right, 0x0110 case.
    func peripheral(_ p: CBPeripheral, didUpdateValueFor d: CBDescriptor, error: Error?) {
        guard p === peripheral, p.state == .connected, restartAfterCancellation == nil else { return }
        if let error { reportBluetoothError("Descriptor read failed for \(d.uuid.uuidString)", error); return }
        guard d.uuid == Self.presentation, let c = d.characteristic, let data = d.value as? Data, data.count >= 7 else { return }
        let b = [UInt8](data)
        let role = Int(b[5]) | (Int(b[6]) << 8)
        batteryRoles[ObjectIdentifier(c)] = role
        if let v = c.value?.first { merge.set(.gatt, role, Int(v)) }
        publishBattery()
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard p === peripheral, p.state == .connected, restartAfterCancellation == nil else { return }
        if let error { reportBluetoothError("Value read failed for \(c.uuid.uuidString)", error); return }
        guard let data = c.value else { return }
        if c.uuid == Self.dataPathTX || diagnostics.capturing {
            note("← \(c.uuid.uuidString) \(BudsFrame.hex(data))")
        }
        switch c.uuid {
        case Self.fastPairPSM where c.service?.uuid == Self.fastPairService:
            note("Fast Pair Message Stream PSM data: \(BudsFrame.hex(data))")
        case Self.dataPathTX where c.service?.uuid == Self.dataPathService && model.id == "budsfe":
            for reply in feReplies.receive(data) {
                switch reply {
                case .version:
                    if feProbeTimer != nil { finishFEProbe("Samsung version reply received") }
                case .equalizerAcknowledged(let preset):
                    note("Samsung EQ acknowledgement: \(preset)")
                case .equalizerStatus(let preset):
                    feReportedEqualizer = preset
                    note("Buds FE reported EQ preset: \(preset)")
                }
            }
        case Self.batteryLevel:
            if let role = batteryRoles[ObjectIdentifier(c)], let v = data.first {
                merge.set(.gatt, role, Int(v))
                publishBattery()
            }
        case Self.modelNumber:
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .controlCharacters.union(.whitespaces))
            modelNumber = text
            UserDefaults.standard.set(text, forKey: "pinna.model")
            let detected = BudsModel.detect(modelNumber: text, name: deviceName)
            if detected != .unknown { model = detected }
            updateFEProbeAvailability()
            note("Model \(text) → \(model.name)")
        case Self.firmware:
            firmware = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .controlCharacters.union(.whitespaces))
        case Self.volumeState:
            let b = [UInt8](data)
            if b.count >= 3 { volume = Int(b[0]); muted = b[1] != 0; volumeCounter = b[2] }
        default:
            break
        }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        guard p === peripheral, p.state == .connected, restartAfterCancellation == nil else { return }
        if c.uuid == Self.volumeControlPoint {
            if let e = error {
                // Usually a stale change counter: re-read the state and let the user retry.
                note("✕ volume: \(e.localizedDescription)")
                if let state = c.service?.characteristics?.first(where: { $0.uuid == Self.volumeState }) { p.readValue(for: state) }
            }
            return
        }
        guard c === rx else { return }
        if let e = error {
            let att = e as NSError
            let securityCodes = [CBATTError.Code.insufficientAuthentication.rawValue,
                                 CBATTError.Code.insufficientAuthorization.rawValue,
                                 CBATTError.Code.insufficientEncryption.rawValue,
                                 CBATTError.Code.insufficientEncryptionKeySize.rawValue]
            let securityRejected = att.domain == CBATTErrorDomain && securityCodes.contains(att.code)
            reportBluetoothError(securityRejected ? "Samsung ATT security rejected the write" : "Samsung ATT write rejected", e)
        } else {
            lastSendOK = Date()
            lastError = nil
            if model.id == "budsfe" { note("Samsung ATT write accepted") }
        }
    }
}
