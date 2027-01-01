import Foundation
#if canImport(UIKit)
import UIKit
#endif
import CoreBluetooth
import Clibdivecomputer
import LibDCBridge
import LibDCBridge.CoreBluetoothManagerProtocol
import Combine

/// Represents a BLE serial service with its identifying information
@objc(SerialService)
class SerialService: NSObject {
    @objc let uuid: String
    @objc let vendor: String
    @objc let product: String
    
    @objc init(uuid: String, vendor: String, product: String) {
        self.uuid = uuid
        self.vendor = vendor
        self.product = product
        super.init()
    }
}

/// Extension to check if a CBUUID is a standard Bluetooth service UUID
extension CBUUID {
    var isStandardBluetooth: Bool {
        return self.data.count == 2
    }
}

/// The Da Vinci exposes an unrelated second writable characteristic. Bind
/// only a unique, complete pair in one service, regardless of discovery order.
enum DaVinciChannels {
    static let service = CBUUID(string: LIBDC_DAVINCI_SERVICE)
    static let command = CBUUID(string: LIBDC_DAVINCI_COMMAND)
    static let reply = CBUUID(string: LIBDC_DAVINCI_REPLY)

    static func select(in serviceID: CBUUID, from attributes: [(CBUUID, CBCharacteristicProperties)])
        -> (command: Int, reply: Int)? {
        guard serviceID == service else { return nil }
        let writes = attributes.indices.filter { attributes[$0].0 == command }
        let reads = attributes.indices.filter { attributes[$0].0 == reply }
        guard writes.count == 1, reads.count == 1,
              attributes[writes[0]].1.contains(.writeWithoutResponse),
              attributes[reads[0]].1.contains(.read) else { return nil }
        return (writes[0], reads[0])
    }
}

/// Central manager for handling BLE communications with dive computers.
/// Manages device discovery, connection, and data transfer with BLE dive computers.
@objc(CoreBluetoothManager)
public class CoreBluetoothManager: NSObject, CoreBluetoothManagerProtocol, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    // MARK: - Singleton
    private static let sharedInstance = CoreBluetoothManager()
    
    @objc public static func shared() -> Any! {
        return sharedInstance
    }
    
    public static var sharedManager: CoreBluetoothManager {
        return sharedInstance
    }
    
    // MARK: - Published Properties
    @Published public var centralManager: CBCentralManager! // Core Bluetooth central manager instance
    @Published public var peripheral: CBPeripheral? // Currently selected peripheral device
    @Published public var discoveredPeripherals: [CBPeripheral] = [] // List of discovered BLE peripherals
    @Published public var isPeripheralReady = false // Indicates if peripheral is ready for communication
    @Published @objc dynamic public var connectedDevice: CBPeripheral? // Currently connected peripheral device
    @Published public var isScanning = false // Indicates if currently scanning for devices
    @Published public var isRetrievingLogs = false { // Indicates if currently retrieving dive logs
        didSet {
            objectWillChange.send()
        }
    }
    @Published public var currentRetrievalDevice: CBPeripheral? { // Device currently being used for log retrieval
        didSet {
            objectWillChange.send()
        }
    }
    @Published public var isDisconnecting = false // Indicates if currently disconnecting from device
    @Published public var isBluetoothReady = false // Indicates if Bluetooth is ready for use
    @Published public var isConnecting = false // Indicates if a connection attempt is in progress (prevents auto-reconnect)
    @Published private var deviceDataPtrChanged = false
    /// The open device's link dropped. The device can't be used again: close it and connect
    /// again. Cleared when the next connect starts.
    @Published public private(set) var hasLostLink = false
    /// Why the current open's connect failed or its link dropped, from CoreBluetooth's error. Nil until then, and
    /// when CoreBluetooth reports no error (a device that never answers just runs out the connect wait).
    /// Published on main as soon as CoreBluetooth reports it, which for a failed connect is during the open's
    /// connect wait: observe it, or read it on main in your own timeout or once `openBLEDevice` returns false.
    /// Cleared when `openBLEDevice` starts. Errors from a link already closed are ignored.
    @Published public private(set) var lastConnectionFailure: BLEConnectionFailure?
    private var connectAttempt = BLEConnectAttempt() {
        didSet {
            if lastConnectionFailure != connectAttempt.failure { lastConnectionFailure = connectAttempt.failure }
        }
    }

    // MARK: - Private Properties
    @objc private var timeout: Int = -1 // default to no timeout
    var writeCharacteristic: CBCharacteristic?
    var notifyCharacteristic: CBCharacteristic?
    // Queue of raw BLE notification payloads, one entry per didUpdateValueFor
    // call. shearwater_common_slip_read (libdivecomputer) strips a fixed
    // 2-byte header from every dc_iostream_read() call on the assumption
    // that each call returns exactly one physical BLE notification. This
    // used to be a flat `Data` buffer that readDataPartial drained by byte
    // count regardless of where notification boundaries actually fell —
    // when two notifications arrived close together, both landed in the
    // buffer before being drained and got coalesced into one returned
    // chunk, so only 2 header bytes were stripped instead of 2-per-
    // notification. The stray header bytes then got counted as SLIP
    // payload, corrupting the declared-length-vs-actual-length check and
    // producing "Invalid packet header" (shearwater_common.c:428) on any
    // manifest/dive-data response that spans more than one BLE notification.
    private var receivedPackets: [Data] = []
    private let queue = DispatchQueue(label: "com.blemanager.queue")
    private let dataAvailableSemaphore = DispatchSemaphore(value: 0) // Signals when new data arrives
    private let writeReadySemaphore = DispatchSemaphore(value: 0) // Signals when peripheral can accept a no-response write
    private let writeConfirmSemaphore = DispatchSemaphore(value: 0) // Signals when a with-response write completes
    private var lastWriteError: Error? // Result of the most recent with-response write
    private var _deviceDataPtr: UnsafeMutablePointer<device_data_t>?
    let retrievalClose = RetrievalCloseCoordinator()
    let linkState = BLELinkState()
    /// Runs each device's close: the close waits on BLE callbacks, which CoreBluetooth delivers on main.
    private let linkQueue: DispatchQueue = {
        let queue = DispatchQueue(label: "com.libdcswift.link", qos: .userInitiated)
        queue.setSpecific(key: CoreBluetoothManager.linkQueueKey, value: ObjectIdentifier(queue))
        return queue
    }()
    private static let linkQueueKey = DispatchSpecificKey<ObjectIdentifier>()
    private let teardownLock = NSLock()
    /// Each teardown from its close until its link's cancel is issued on main; the group is entered once per entry.
    private var pendingTeardowns: [(id: Int, generation: Int)] = []
    private var lastTeardownID = 0
    private let teardownGroup = DispatchGroup()
    private var closeWaiters: [UnsafeMutableRawPointer: [() -> Void]] = [:]
    /// Test seams: the device's close, the peripheral's state and the link's cancel.
    var closeDevice: (OpaquePointer) -> Void = { _ = dc_device_close($0) }
    var peripheralState: (CBPeripheral) -> CBPeripheralState = { $0.state }
    lazy var cancelConnection: (CBPeripheral) -> Void = { [unowned self] peripheral in
        self.centralManager.cancelPeripheralConnection(peripheral)
    }
    private var connectionCompletion: ((Bool) -> Void)?
    private var totalBytesReceived: Int = 0
    private var lastDataReceived: Date?
    private var averageTransferRate: Double = 0
    private var preferredService: CBService?
    private var pendingOperations: [() -> Void] = []
    /// All characteristics of the preferred service, keyed by lowercased UUID string.
    /// Used by `readCharacteristic(byUUID:timeout:)` to service BLE characteristic-read ioctls
    /// (e.g. Cressi reads serial/model/firmware via DC_IOCTL_BLE_CHARACTERISTIC_READ).
    private var characteristicsByUUID: [String: CBCharacteristic] = [:]
    /// A read-only reply channel needs one explicit read per stream read.
    /// Bind both endpoints together so a second writer cannot take over.
    private var pollingPair: (command: CBCharacteristic, reply: CBCharacteristic)?
    private final class CharacteristicRead {
        let target: CBCharacteristic
        let ready = DispatchSemaphore(value: 0)
        var value: Data?
        init(_ target: CBCharacteristic) { self.target = target }
    }
    private var pendingRead: CharacteristicRead?

    // Called on queue. Wake the specific waiting request, never a later read.
    private func clearCharacteristicIO() {
        characteristicsByUUID.removeAll()
        pollingPair = nil
        pendingRead?.ready.signal()
        pendingRead = nil
    }

    @objc public func usesDaVinciChannels() -> Bool { queue.sync { pollingPair != nil } }
    private var channelsReady: Bool {
        usesDaVinciChannels() || (writeCharacteristic != nil && notifyCharacteristic != nil)
    }

    /// Nordic UART serial service. Cressi advertises both this and its own vendor service,
    /// but libdivecomputer requires the vendor service, so this must never win preferred-service selection.
    private let nordicUARTServiceUUID = "6e400001-b5a3-f393-e0a9-e50e24dcca9e"

    // MARK: - Public Properties
    public var openedDeviceDataPtr: UnsafeMutablePointer<device_data_t>? { // Public access to device data pointer with change notification
        get {
            _deviceDataPtr
        }
        set {
            objectWillChange.send()
            _deviceDataPtr = newValue
        }
    }
    
    /// Checks if there is a valid device data pointer
    /// - Returns: True if device data pointer exists
    public func hasValidDeviceDataPtr() -> Bool {
        return openedDeviceDataPtr != nil
    }
    
    // MARK: - Serial Services
    /// Known BLE serial services for supported dive computers
    @objc private let knownSerialServices: [SerialService] = [
        SerialService(uuid: "0000fefb-0000-1000-8000-00805f9b34fb", vendor: "Heinrichs-Weikamp", product: "Telit/Stollmann"),
        SerialService(uuid: "2456e1b9-26e2-8f83-e744-f34f01e9d701", vendor: "Heinrichs-Weikamp", product: "U-Blox"),
        SerialService(uuid: "544e326b-5b72-c6b0-1c46-41c1bc448118", vendor: "Mares", product: "BlueLink Pro"),
        SerialService(uuid: "6e400001-b5a3-f393-e0a9-e50e24dcca9e", vendor: "Nordic Semi", product: "UART"),
        SerialService(uuid: LIBDC_DAVINCI_SERVICE, vendor: "Cressi", product: "Da Vinci"),
        SerialService(uuid: "6e400001-b5a3-f393-e0a9-e50e24dc10b8", vendor: "Cressi", product: "Goa"),
        SerialService(uuid: "98ae7120-e62e-11e3-badd-0002a5d5c51b", vendor: "Suunto", product: "EON Steel/Core"),
        SerialService(uuid: "cb3c4555-d670-4670-bc20-b61dbc851e9a", vendor: "Pelagic", product: "i770R/i200C"),
        SerialService(uuid: "ca7b0001-f785-4c38-b599-c7c5fbadb034", vendor: "Pelagic", product: "i330R/DSX"),
        SerialService(uuid: "fdcdeaaa-295d-470e-bf15-04217b7aa0a0", vendor: "ScubaPro", product: "G2/G3"),
        SerialService(uuid: "fe25c237-0ece-443c-b0aa-e02033e7029d", vendor: "Shearwater", product: "Perdix/Teric"),
        // TODO: discoverable over BLE, but device open will fail — see the matching TODO
        // in DeviceConfiguration.supportedModels (no libdivecomputer descriptor entry yet).
        SerialService(uuid: "1aa44039-1667-4b29-87cc-dfecaaf31d97", vendor: "Shearwater", product: "Perdix 3"),
        SerialService(uuid: "0000fcef-0000-1000-8000-00805f9b34fb", vendor: "Divesoft", product: "Freedom"),
        SerialService(uuid: "00000001-8c3b-4f2c-a59e-8c08224f3253", vendor: "Halcyon", product: "Symbios"),
        SerialService(uuid: "84968ffe-d26d-478a-b953-5010bcf58bca", vendor: "Seac", product: "Screen"),
        SerialService(uuid: "61353090-8231-49cc-b57a-886370740041", vendor: "Suunto", product: "Nautic/Ocean")
    ]
    
    /// Service UUIDs to exclude from discovery
    private let excludedServices: Set<String> = [
        "00001530-1212-efde-1523-785feabcd123", // Nordic Upgrade
        "9e5d1e47-5c13-43a0-8635-82ad38a1386f", // Broadcom Upgrade #1
        "a86abc2d-d44c-442e-99f7-80059a873e36"  // Broadcom Upgrade #2
    ]
    
    // MARK: - Initialization
    /// A stable restore identifier lets iOS relaunch the host app into the
    /// background to receive `centralManager(_:willRestoreState:)` after
    /// the app is suspended (or, best-effort and not guaranteed, after
    /// it's been terminated by the system — never after a user force-quit).
    /// This is a library-level identifier, not app-specific, since a
    /// process can only have one `CoreBluetoothManager` singleton either way.
    private static let restoreIdentifier = "libdc-swift.CoreBluetoothManager.central"

    private override init() {
        super.init()
        centralManager = CBCentralManager(
            delegate: self,
            queue: nil,
            options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier]
        )
    }

    /// Tests: no central, so nothing touches Bluetooth; they drive the state CoreBluetooth's callbacks change.
    init(withoutCentral: Void) {
        super.init()
    }
    
    // MARK: - Service Discovery
    @objc(getPeripheralReadyState)
    public func getPeripheralReadyState() -> Bool {
        return self.isPeripheralReady
    }
    
    @objc(discoverServices)
    public func discoverServices() -> Bool {
        guard let peripheral = self.peripheral else {
            logError("No peripheral available for service discovery")
            return false
        }
        
        // Check if peripheral is actually connected
        guard peripheral.state == .connected else {
            logError("Peripheral not in connected state: \(peripheral.state.rawValue)")
            return false
        }
        
        peripheral.discoverServices(nil)
        
        // Wait for characteristics with timeout
        let timeout = Date(timeIntervalSinceNow: 5.0)
        while !channelsReady {
            if isIOCancelled() || isLinkLost() || peripheral.state != .connected { return false }
            if Date() > timeout {
                logError("Timeout waiting for service discovery")
                return false
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        
        return channelsReady
    }
    
    /// Notify-enable timeout. Generous so the first connect outlasts the iOS
    /// pairing dialog the Nautic's CCCD write can raise (see enableNotifications()).
    private static let notifyEnableTimeoutSeconds: TimeInterval = 20.0

    @objc(enableNotifications)
    public func enableNotifications() -> Bool {
        if usesDaVinciChannels() {
            guard !isIOCancelled(), !isLinkLost(), peripheral?.state == .connected else { return false }
            // No CCCD write on this service. Each command has one explicit read.
            setOpenAttemptLinkUp(true)
            return true
        }
        guard let notifyCharacteristic = self.notifyCharacteristic,
              let peripheral = self.peripheral else {
            logError("Missing characteristic or peripheral for notifications")
            return false
        }
        
        // Check if peripheral is actually connected
        guard peripheral.state == .connected else {
            logError("Peripheral not in connected state for notifications: \(peripheral.state.rawValue)")
            return false
        }
        
        peripheral.setNotifyValue(true, for: notifyCharacteristic)

        // The CCCD write here can raise an iOS pairing dialog on the Nautic;
        // while it's up isNotifying won't flip, so the wait must outlast it.
        // Only the failure path waits this long -- a healthy peripheral flips
        // in under a second and exits immediately.
        let timeout = Date(timeIntervalSinceNow: Self.notifyEnableTimeoutSeconds)
        while !notifyCharacteristic.isNotifying {
            if Date() > timeout {
                logError("Timeout waiting for notifications to enable")
                return false
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }

        setOpenAttemptLinkUp(notifyCharacteristic.isNotifying)
        return notifyCharacteristic.isNotifying
    }
    
    /// `canSendWriteWithoutResponse` (and the `peripheralIsReady(
    /// toSendWriteWithoutResponse:)` callback it depends on) getting stuck
    /// false is common and not always a real problem -- brief connection-
    /// interval renegotiation, general BLE-stack flakiness, and (per Apple
    /// DTS, forums.developer.apple.com/forums/thread/765444) app
    /// backgrounding can all cause it, and a suspended app is never woken
    /// to deliver that callback at all. Waiting on it indefinitely means
    /// waiting on a signal that may simply never arrive -- a wide budget
    /// (this used to be 45s, up from an even more conservative 9s) just
    /// delays the same eventual failure. A short grace period still gives
    /// a healthy connection a moment to report readiness normally, but
    /// past that, write anyway: CoreBluetooth still has buffer headroom to
    /// accept it even when it's stopped reporting readiness accurately
    /// (independently confirmed by multiple developers building similar
    /// BLE dive-computer apps).
    /// Bailing out early is still driven by a genuine disconnect
    /// (`isPeripheralReady`), never by this grace period.
    private static let writeReadyGraceSeconds: TimeInterval = 0.5

    /// Pause between chunks of an oversized `.withoutResponse` write. The
    /// Nautic never negotiates an extended MTU and needs this gap to keep up.
    private static let chunkedWriteInterChunkDelay: TimeInterval = 0.008

    /// 0 = success, 1 = timed out waiting for a with-response write's
    /// confirmation (transient — the without-response path never returns
    /// this, since it writes anyway past its grace period rather than
    /// giving up), 2 = genuine failure. Not a `Bool`: the ObjC bridge
    /// (`ble_write` in BLEBridge.m) needs to tell libdivecomputer whether
    /// this was a retryable timeout (`DC_STATUS_TIMEOUT`) or a hard
    /// failure (`DC_STATUS_IO`) — collapsing both into one boolean
    /// previously meant every transient readiness timeout was reported as
    /// an unrecoverable I/O error.
    /// A cancelled write (`isIOCancelled()`) returns 2; `ble_write` reports `DC_STATUS_CANCELLED`.
    @objc public func write(_ data: Data!) -> Int {
        warnIfOnMainThread("write")
        guard !isIOCancelled(), !isLinkLost(), let peripheral, let data else { return 2 }
        if let pair = queue.sync(execute: { pollingPair }) {
            // A register command is a single ATT write. Never split it.
            guard pair.command.service?.peripheral === peripheral,
                  pair.command.service === pair.reply.service,
                  data.count <= peripheral.maximumWriteValueLength(for: .withoutResponse) else { return 2 }
            return send(data, to: pair.command, on: peripheral)
        }
        guard let characteristic = writeCharacteristic else { return 2 }
        return send(data, to: characteristic, on: peripheral)
    }

    private func send(_ data: Data!, to characteristic: CBCharacteristic, on peripheral: CBPeripheral) -> Int {
        // Never write into a link that's gone: on a watch iOS has reconnected by itself, the
        // write goes out on a link we haven't said Hello on or enabled notifications for.
        guard peripheral.state == .connected else {
            logWarning("Write on a link that isn't connected (state \(peripheral.state.rawValue)); not sending")
            return 2
        }
        // Choose the write type from the characteristic's properties rather than always using
        // .withoutResponse. A characteristic that only supports Write (with response) silently
        // drops .withoutResponse writes on CoreBluetooth. Prefer .withoutResponse when available
        // (preserves behavior for devices that work today), else fall back to .withResponse.
        let writeType: CBCharacteristicWriteType =
            characteristic.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse

        Logger.shared.logPacket(direction: .outbound, data: data, characteristicUUID: characteristic.uuid.uuidString)

        // Per-write deadline from the backend-requested timeout (falls back to 3s).
        let timeoutMs = self.timeout > 0 ? self.timeout : 3000

        if writeType == .withoutResponse {
            // CoreBluetooth silently truncates a .withoutResponse write larger
            // than maximumWriteValueLength rather than splitting it, so chunk
            // here. Matters for peripherals that never extend their MTU (Nautic).
            let maxLen = peripheral.maximumWriteValueLength(for: .withoutResponse)
            var offset = 0
            repeat {
                if isIOCancelled() { return 2 }
                let end = maxLen > 0 ? min(offset + maxLen, data.count) : data.count
                let chunk = (offset == 0 && end == data.count) ? data! : data.subdata(in: offset..<end)

                if !peripheral.canSendWriteWithoutResponse {
                    guard self.isPeripheralReady else {
                        logWarning("Write blocked and peripheral no longer ready -- treating as a real disconnect")
                        return 2
                    }
                    drainSemaphore(writeReadySemaphore)
                    // The cancel is set before close() signals, so a signal the drain ate shows up here.
                    if isIOCancelled() { return 2 }
                    let graceMs = Int(Self.writeReadyGraceSeconds * 1000)
                    if writeReadySemaphore.wait(timeout: .now() + .milliseconds(graceMs)) == .timedOut {
                        logWarning("canSendWriteWithoutResponse still false after \(Self.writeReadyGraceSeconds)s, writing anyway")
                    }
                    if isIOCancelled() { return 2 }
                }
                guard !isLinkLost(), self.peripheral === peripheral, peripheral.state == .connected else { return 2 }
                peripheral.writeValue(chunk, for: characteristic, type: .withoutResponse)

                offset = end
                if offset < data.count {
                    Thread.sleep(forTimeInterval: Self.chunkedWriteInterChunkDelay)
                }
            } while offset < data.count
            return 0
        } else {
            // With-response write: wait for the didWriteValueFor confirmation.
            // Deliberately not retried like the .withoutResponse branch above —
            // unlike waiting-to-send (which can safely retry the *wait*
            // without having sent anything yet), a confirmation timeout here
            // can't tell whether the write actually landed before the ack was
            // lost; resending would risk the peripheral seeing the same
            // packet twice, which for a stateful read/request protocol like
            // this could corrupt the exchange rather than recover it.
            drainSemaphore(writeConfirmSemaphore)
            lastWriteError = nil
            if isIOCancelled() { return 2 }
            peripheral.writeValue(data, for: characteristic, type: .withResponse)
            if writeConfirmSemaphore.wait(timeout: .now() + .milliseconds(timeoutMs)) == .timedOut {
                logWarning("Write withResponse timed out")
                return 1
            }
            // close() wakes this wait when it cancels a download; that wake is no confirmation.
            if isIOCancelled() { return 2 }
            if let error = lastWriteError {
                logError("Write withResponse failed: \(error.localizedDescription)")
                return 2
            }
            return 0
        }
    }

    /// Drains any pending signals from a semaphore so the next wait reflects only new events.
    private func drainSemaphore(_ semaphore: DispatchSemaphore) {
        while semaphore.wait(timeout: .now()) == .success { }
    }
    
    /// Sets the per-read timeout (milliseconds) requested by the libdivecomputer backend.
    /// A non-positive value means "no timeout was set"; `readDataPartial` then uses its default.
    @objc public func setReadTimeout(_ milliseconds: Int32) {
        self.timeout = Int(milliseconds)
    }

    /// The peripheral's advertised BLE name, needed by DC_IOCTL_BLE_GET_NAME
    /// during the READMEMORY command. Returning an empty string causes the
    /// dive computer to answer with NAK (0xA5) instead of ACK + data.
    @objc public func getDeviceName() -> String {
        return peripheral?.name ?? ""
    }

    @objc public func readDataPartial(_ requested: Int32) -> Data? {
        warnIfOnMainThread("readDataPartial")
        guard requested > 0 else { return nil }
        let requestedInt = Int(requested)
        let startTime = Date()
        // Honor the timeout the backend requested via dc_iostream_set_timeout; fall back to 3s
        // when unset (timeout < 0). Previously this was hardcoded to 3s, ignoring the backend.
        let timeout: TimeInterval = self.timeout > 0 ? Double(self.timeout) / 1000.0 : 3.0

        if let reply = queue.sync(execute: { pollingPair?.reply }) {
            // Keep a whole characteristic value. The bridge checks its size before copying.
            return readCharacteristic(reply, polling: true, timeout: timeout)
        }

        while Date().timeIntervalSince(startTime) < timeout {
            // close() wakes this wait when it cancels a download; don't hand it another packet.
            // A drop wakes it too: nothing more arrives on a dead link.
            if isIOCancelled() || isLinkLost() { return nil }
            var outData: Data?

            queue.sync {
                // One queued notification per call, never merged — see the
                // receivedPackets declaration for why this matters. A packet
                // larger than requested (shouldn't happen in practice; real
                // notifications are far smaller than the BLE_MTU_MAX request
                // size) is split, with the remainder pushed back to the
                // front of the queue rather than dropped.
                if !receivedPackets.isEmpty {
                    let packet = receivedPackets.removeFirst()
                    if packet.count > requestedInt {
                        outData = packet.prefix(requestedInt)
                        receivedPackets.insert(packet.suffix(from: requestedInt), at: 0)
                    } else {
                        outData = packet
                    }
                }
            }

            if let data = outData {
                return data
            }

            // Wait for data - use semaphore with short timeout, fall back to brief sleep
            let result = dataAvailableSemaphore.wait(timeout: .now() + .milliseconds(50))
            if result == .timedOut {
                // Brief sleep as fallback to avoid tight spin loop
                Thread.sleep(forTimeInterval: 0.001)
            }
        }

        return nil
    }
    
    /// True from a drop of the current link until the next connect; link I/O then answers `DC_STATUS_NODEVICE`.
    @objc public func isLinkLost() -> Bool {
        linkState.isLost
    }

    /// True once CoreBluetooth failed the current connect, until the next one; the open's connect wait then ends.
    @objc public func isConnectFailed() -> Bool {
        linkState.connectFailed
    }

    /// Main. CoreBluetooth gave up connecting to `peripheral`. If that is this open's link, its error is the
    /// open's failure, and the open stops waiting for a connect that won't come.
    func connectFailed(_ peripheral: UUID, error: Error?) {
        guard connectAttempt.link == peripheral else { return }
        if let error {
            connectAttempt.fail(error, from: peripheral)
        }
        linkState.failConnect()
    }

    /// Main. The link the open device uses dropped: forget its characteristics and queued
    /// packets, and wake a read or write waiting on it so it answers `DC_STATUS_NODEVICE` now.
    func markLinkLost(_ peripheral: UUID, name: String?, state: CBPeripheralState, error: Error?) {
        guard linkState.drop(peripheralState: state) else {
            logInfo("Disconnect from \(name ?? "device") belongs to an earlier link (now \(state.rawValue)); keeping the current one")
            return
        }
        // Our own cancel reports no error, so this is a drop.
        if let error {
            connectAttempt.fail(error, from: peripheral)
        }
        writeCharacteristic = nil
        notifyCharacteristic = nil
        queue.sync {
            receivedPackets.removeAll()
            clearCharacteristicIO()
        }
        dataAvailableSemaphore.signal()
        writeReadySemaphore.signal()
        writeConfirmSemaphore.signal()
        if openedDeviceDataPtr != nil {
            logWarning("The link to \(name ?? "device") dropped with a device open; it fails fast until the next connect")
            hasLostLink = true
        }
    }

    // MARK: - Downloads in flight

    /// True while a close waits for a download to stop; link I/O then answers `DC_STATUS_CANCELLED`.
    @objc public func isIOCancelled() -> Bool {
        retrievalClose.isCancelRequested
    }

    /// For the ObjC bridge's blocking calls.
    @objc public func warnIfOnMainThread(_ caller: String) {
        LibDCSwift.warnIfOnMainThread(caller)
    }

    /// So close() waits for this download instead of freeing the device under it.
    func beginRetrieval(_ devicePtr: UnsafeMutablePointer<device_data_t>) {
        retrievalClose.begin(UnsafeMutableRawPointer(devicePtr))
    }

    /// On main, once the download is done with the device: runs a close it held back.
    func endRetrieval(_ devicePtr: UnsafeMutablePointer<device_data_t>) {
        retrievalClose.end(UnsafeMutableRawPointer(devicePtr))?()
    }

    func isCloseDeferred(_ devicePtr: UnsafeMutablePointer<device_data_t>) -> Bool {
        retrievalClose.isCloseDeferred(UnsafeMutableRawPointer(devicePtr))
    }

    /// Runs `work` on `queue` holding the device the way a `DiveLogRetriever` download does: a close meanwhile
    /// cancels its BLE I/O and waits for it instead of freeing the device under it. For calls on the device outside
    /// the retriever, such as `SuuntoNauticExplorer`'s. Call on main. `completion` runs on main once the device is
    /// released; `closed` is true when a close was waiting for it, so the device is gone or about to be.
    public func withDeviceHeld<T>(_ devicePtr: UnsafeMutablePointer<device_data_t>,
                                  on queue: DispatchQueue = .global(qos: .userInitiated),
                                  _ work: @escaping () -> T,
                                  completion: @escaping (_ result: T, _ closed: Bool) -> Void) {
        retrievalClose.hold(UnsafeMutableRawPointer(devicePtr), on: queue, work, completion: completion)
    }

    private func cancelRetrieval(on devicePtr: UnsafeMutablePointer<device_data_t>) {
        // Drivers polling the cancel check stop too; the signals wake a read or write blocked on them.
        if let device = devicePtr.pointee.device {
            dc_device_set_cancel(device, { _ in 1 }, nil)
        }
        dataAvailableSemaphore.signal()
        writeReadySemaphore.signal()
        writeConfirmSemaphore.signal()
    }

    private static let stuckCloseWarningSeconds: TimeInterval = 10

    private func warnIfCloseStillDeferred(_ devicePtr: UnsafeMutablePointer<device_data_t>) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.stuckCloseWarningSeconds) { [weak self] in
            guard let self, self.isCloseDeferred(devicePtr) else { return }
            logWarning("A close has waited \(Int(Self.stuckCloseWarningSeconds)) s for a download to stop; BLE I/O stays cancelled until it does")
        }
    }

    private func closeAfterRetrieval(_ devicePtr: UnsafeMutablePointer<device_data_t>) {
        // A device opened since is not this close's to tear down.
        guard openedDeviceDataPtr == devicePtr else {
            logWarning("The device a download held was replaced before the download stopped; not closing it")
            runAfterPendingTeardown(takeCloseWaiters(for: devicePtr))
            return
        }
        closeLink(clearDevicePtr: true)
    }

    // MARK: - Device Management

    /// Returns at once: the device's close runs on `linkQueue`, with the link kept up for its quit command, and the
    /// link is cancelled on main once it has returned. A device `DiveLogRetriever` is still downloading from, or
    /// `withDeviceHeld` work is using, is closed once that has stopped.
    @objc public func close(clearDevicePtr: Bool = false) {
        if clearDevicePtr, let devicePtr = openedDeviceDataPtr {
            let decision = retrievalClose.requestClose(UnsafeMutableRawPointer(devicePtr)) { [weak self] in
                self?.closeAfterRetrieval(devicePtr)
            }
            if decision != .closeNow {
                if decision == .deferred {
                    logWarning("Close requested while a download is using the device; cancelling it and closing once it stops")
                    warnIfCloseStillDeferred(devicePtr)
                }
                cancelRetrieval(on: devicePtr)
                return
            }
        }
        closeLink(clearDevicePtr: clearDevicePtr)
    }

    /// `close(clearDevicePtr:)`, then `completion` on main once the device's close has returned and the link's cancel
    /// is issued; a close a download holds back finishes after the download stops.
    public func close(clearDevicePtr: Bool, completion: @escaping () -> Void) {
        // Before the close, so a download ending meanwhile can't run the held-back close without it.
        let devicePtr = clearDevicePtr ? openedDeviceDataPtr : nil
        if let devicePtr {
            addCloseWaiter(completion, for: devicePtr)
        }
        close(clearDevicePtr: clearDevicePtr)
        if devicePtr == nil {
            runAfterPendingTeardown([completion])
        }
    }

    private static let shutdownSettleSeconds: TimeInterval = 0.5
    private static let pendingTeardownWaitSeconds: TimeInterval = 30

    /// True from a close until its link's cancel is issued on main; until then the device's close may still be running.
    var isTearingDown: Bool {
        teardownLock.lock(); defer { teardownLock.unlock() }
        return !pendingTeardowns.isEmpty
    }

    private var isOnLinkQueue: Bool {
        DispatchQueue.getSpecific(key: Self.linkQueueKey) == ObjectIdentifier(linkQueue)
    }

    /// Nil when a pending teardown already covers the link and there's no device to close. A close from inside a
    /// device's close (a driver closing its iostream) never starts one: that device's teardown cancels its link.
    private func beginTeardown(in generation: Int, closingDevice: Bool) -> (id: Int, isFirst: Bool)? {
        teardownLock.lock(); defer { teardownLock.unlock() }
        let isFirst = pendingTeardowns.isEmpty
        if !isFirst && !closingDevice
            && (isOnLinkQueue || pendingTeardowns.contains { $0.generation == generation }) {
            return nil
        }
        lastTeardownID += 1
        pendingTeardowns.append((lastTeardownID, generation))
        teardownGroup.enter()
        return (lastTeardownID, isFirst)
    }

    /// Whether another pending teardown still uses the same link, and whether none is left.
    private func endTeardown(_ id: Int, generation: Int) -> (linkStillClosing: Bool, isLast: Bool) {
        teardownLock.lock(); defer { teardownLock.unlock() }
        pendingTeardowns.removeAll { $0.id == id }
        return (pendingTeardowns.contains { $0.generation == generation }, pendingTeardowns.isEmpty)
    }

    private func addCloseWaiter(_ waiter: @escaping () -> Void, for devicePtr: UnsafeMutablePointer<device_data_t>) {
        teardownLock.lock(); defer { teardownLock.unlock() }
        closeWaiters[UnsafeMutableRawPointer(devicePtr), default: []].append(waiter)
    }

    private func takeCloseWaiters(for devicePtr: UnsafeMutablePointer<device_data_t>?) -> [() -> Void] {
        guard let devicePtr else { return [] }
        teardownLock.lock(); defer { teardownLock.unlock() }
        return closeWaiters.removeValue(forKey: UnsafeMutableRawPointer(devicePtr)) ?? []
    }

    /// On main once every pending teardown has issued its link's cancel.
    private func runAfterPendingTeardown(_ waiters: [() -> Void]) {
        guard !waiters.isEmpty else { return }
        teardownGroup.notify(queue: .main) { waiters.forEach { $0() } }
    }

    /// Blocks until every earlier close's device close has returned and its link's cancel is issued, capped at
    /// `timeout`. Call off main: on main it can't wait, since the close waits on callbacks delivered there.
    func waitForPendingTeardown(timeout: TimeInterval = pendingTeardownWaitSeconds) {
        guard !Thread.isMainThread, !isOnLinkQueue else {
            if isTearingDown {
                logWarning("Not waiting for the device's close still running on the old link")
            }
            return
        }
        if teardownGroup.wait(timeout: .now() + timeout) == .timedOut {
            logWarning("A device's close was still running \(Int(timeout)) s later; going ahead")
        }
    }

    private func closeLink(clearDevicePtr: Bool) {
        // Taken at once, so the host never sees a device that is being freed.
        var devicePtr: UnsafeMutablePointer<device_data_t>?
        if clearDevicePtr, let open = openedDeviceDataPtr {
            devicePtr = open
            openedDeviceDataPtr = nil
        }
        let waiters = takeCloseWaiters(for: devicePtr)
        // The peripheral and its characteristics stay set until the device's quit command has gone out on them.
        let peripheral = self.peripheral
        let generation = linkState.generation

        guard let teardown = beginTeardown(in: generation, closingDevice: devicePtr != nil) else {
            // Cancelling now would cut off the running close's quit command; that close cancels the link.
            // A driver closing its iostream from inside its own close (Nautic, EON Steel, OSTC3) lands here too.
            logDebug("Close requested while the link is still closing; leaving the link to that close")
            runAfterPendingTeardown(waiters)
            return
        }

        isDisconnecting = true
        onMain { self.connectAttempt.close() }
        // isPeripheralReady/connectedDevice are NOT published here when there's
        // an actual peripheral to disconnect — didDisconnectPeripheral is the
        // only truthful confirmation that CoreBluetooth has actually torn the
        // link down (cancelPeripheralConnection just requests it; the callback
        // fires later, asynchronously). Publishing "disconnected" eagerly —
        // even at the same moment cancelPeripheralConnection is called — let a
        // caller observing connectedDevice start a new connection attempt
        // while CoreBluetooth still considered the old one live (confirmed on
        // device: still raced). The only case this function publishes
        // directly is "there was no peripheral to disconnect", where no
        // didDisconnectPeripheral callback will ever arrive.
        // Queued behind a running teardown, these stay: that device's close is still reading them.
        if teardown.isFirst {
            queue.sync {
                if !receivedPackets.isEmpty {
                    receivedPackets.removeAll()
                }
                clearCharacteristicIO()
            }

            // Drain and signal semaphore to unblock any waiting reads and clear stale signals
            while dataAvailableSemaphore.wait(timeout: .now()) == .success {
                // Drain any accumulated signals
            }
            dataAvailableSemaphore.signal() // Signal once to unblock any waiting read
        }

        linkQueue.async { [self] in
            let closedDevice = devicePtr.map(closeAndFree) ?? false
            // The quit command's write flushes asynchronously; an immediate cancel cuts it off (Shearwater stays
            // on "WAIT CMD"). A link that already dropped has nothing to flush.
            if closedDevice, let peripheral, linkState.needsShutdownSettle(peripheralState: peripheralState(peripheral)) {
                Thread.sleep(forTimeInterval: Self.shutdownSettleSeconds)
            }
            DispatchQueue.main.async { [self] in
                finishTeardown(teardown.id, of: peripheral, scheduledIn: generation)
            }
        }
        runAfterPendingTeardown(waiters)
    }

    /// On `linkQueue`. Returns whether a device's close ran.
    private func closeAndFree(_ devicePtr: UnsafeMutablePointer<device_data_t>) -> Bool {
        defer { devicePtr.deallocate() }
        guard let device = devicePtr.pointee.device else { return false }
        // cancelRetrieval's cancel, left set, makes the driver skip its quit (Shearwater stays on WAIT CMD).
        dc_device_set_cancel(device, nil, nil)
        closeDevice(device)
        return true
    }

    /// Main, once the device's close has returned.
    private func finishTeardown(_ id: Int, of peripheral: CBPeripheral?, scheduledIn generation: Int) {
        let (linkStillClosing, isLast) = endTeardown(id, generation: generation)
        if linkStillClosing {
            logDebug("Another device's close is still using the link; leaving its cancel to that close")
        } else if let peripheral {
            // A connect since reuses this same CBPeripheral when iOS holds the watch's link; the cancel must not end that one.
            if linkState.shouldCancel(scheduledIn: generation) {
                if self.peripheral === peripheral {
                    writeCharacteristic = nil
                    notifyCharacteristic = nil
                    self.peripheral = nil
                }
                cancelConnection(peripheral)
                // didDisconnectPeripheral publishes isPeripheralReady/connectedDevice
                // once CoreBluetooth actually confirms the teardown.
            } else {
                logInfo("A connect started since the close; not cancelling its link")
            }
        } else if linkState.shouldCancel(scheduledIn: generation) {
            // Nothing to disconnect, but observers waiting on these properties
            // still need the signal.
            isPeripheralReady = false
            connectedDevice = nil
        }
        if isLast {
            isDisconnecting = false
        }
        teardownGroup.leave()
    }

    /// Closes the open device and its link, then blocks until the peripheral
    /// has actually disconnected, so a connect that follows doesn't race the
    /// cancel close() issues once the device's close has run. A close held back
    /// by a download is waited for first, then the device's close. The download
    /// and disconnect waits are capped at `timeout`. Call off main: the waits
    /// poll main, where the CoreBluetooth callbacks land.
    /// Returns the name of what was closed, or nil if nothing was open.
    @discardableResult
    func closeAndWaitForDisconnect(timeout: TimeInterval = 3) -> String? {
        let closed: (name: String, peripheral: CBPeripheral?, held: UnsafeMutablePointer<device_data_t>?)? = DispatchQueue.main.sync {
            guard openedDeviceDataPtr != nil || peripheral != nil else { return nil }
            let open = peripheral
            close(clearDevicePtr: true)
            // Still set only when a download is holding the close back.
            return (open?.name ?? "the open device", open, openedDeviceDataPtr)
        }
        if let held = closed?.held {
            waitForDeferredClose(of: held, timeout: timeout)
        }
        if closed != nil {
            waitForPendingTeardown()
        }
        if let peripheral = closed?.peripheral {
            Self.waitForDisconnect(peripheral, timeout: timeout)
        }
        return closed?.name
    }

    private func waitForDeferredClose(of devicePtr: UnsafeMutablePointer<device_data_t>, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if DispatchQueue.main.sync(execute: { openedDeviceDataPtr != devicePtr }) { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        logWarning("A download was still using the device \(Int(timeout)) s after close")
    }

    static func waitForDisconnect(_ peripheral: CBPeripheral, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if DispatchQueue.main.sync(execute: { peripheral.state == .disconnected }) { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        logWarning("\(peripheral.name ?? "Peripheral") still connected \(Int(timeout)) s after close")
    }

    public func startScanning(omitUnsupportedPeripherals: Bool = true) {
        // Never issue a CoreBluetooth command before .poweredOn: it's an
        // API-misuse no-op, and some peripherals react badly to BLE traffic
        // during that window. Defer until ready.
        guard isBluetoothReady else {
            logInfo("Bluetooth not powered on yet; deferring scan until it is")
            pendingOperations.append { [weak self] in
                self?.startScanning(omitUnsupportedPeripherals: omitUnsupportedPeripherals)
            }
            return
        }
        let knownServiceUUIDs = knownSerialServices.map { CBUUID(string: $0.uuid) }
        centralManager.scanForPeripherals(
            withServices: omitUnsupportedPeripherals ? knownServiceUUIDs : nil,
            options: nil)
        isScanning = true

        // Also surface already-connected peripherals an active scan can miss.
        // iOS can rotate the Nautic's CBPeripheral UUID across sessions, so a
        // device stored under an old UUID stops appearing;
        // retrieveConnectedPeripherals returns it under its current identifier.
        for peripheral in centralManager.retrieveConnectedPeripherals(withServices: knownServiceUUIDs) {
            guard let name = peripheral.name else { continue }
            if DeviceConfiguration.fromName(name) != nil ||
               DeviceStorage.shared.getStoredDevice(uuid: peripheral.identifier.uuidString) != nil {
                DeviceStorage.shared.reconcileUUID(name: name, newUUID: peripheral.identifier.uuidString)
                addDiscoveredPeripheral(peripheral)
            }
        }
    }
    
    public func stopScanning() {
        centralManager.stopScan()
        isScanning = false
    }
    
    /// Starts an open: the last open's failure no longer applies, even if this one fails before it connects.
    func beginOpenAttempt() {
        setOpenAttemptLinkUp(false)
        syncOnMain { self.connectAttempt.start() }
    }

    private let openAttemptLinkLock = NSLock()
    private var openAttemptLinkUp = false

    /// Whether the current open's link is up, notifications on: the driver is opening the device on it. Any thread.
    public var isOpenAttemptLinkUp: Bool {
        openAttemptLinkLock.lock(); defer { openAttemptLinkLock.unlock() }
        return openAttemptLinkUp
    }

    private func setOpenAttemptLinkUp(_ value: Bool) {
        openAttemptLinkLock.lock(); openAttemptLinkUp = value; openAttemptLinkLock.unlock()
    }

    @objc public func connect(toDevice address: String!) -> Bool {
        // A close may still be sending the old device's quit command on the link it's about to replace.
        waitForPendingTeardown()
        // Must not touch CoreBluetooth before .poweredOn (see startScanning);
        // this call is blocking, so it fails rather than defers.
        guard isBluetoothReady else {
            logError("connect(toDevice:) failed -- Bluetooth is not powered on yet")
            return false
        }
        guard let uuid = UUID(uuidString: address) else {
            logError("connect(toDevice:) failed -- \"\(address ?? "nil")\" is not a valid UUID string")
            return false
        }
        // After a drop iOS usually reconnects a bonded watch by itself within seconds, and the
        // watch stops advertising. Take that connection when there is one, matched by identifier
        // or, if iOS rotated it, by the stored name.
        let knownServiceUUIDs = knownSerialServices.map { CBUUID(string: $0.uuid) }
        let systemConnected = centralManager.retrieveConnectedPeripherals(withServices: knownServiceUUIDs)
        let storedName = DeviceStorage.shared.getStoredDevice(uuid: uuid.uuidString)?.name
        let resolved = systemConnected.first { $0.identifier == uuid }
            ?? centralManager.retrievePeripherals(withIdentifiers: [uuid]).first
            ?? systemConnected.first { storedName != nil && $0.name == storedName }
        guard let peripheral = resolved else {
            logError("connect(toDevice:) failed -- no connected or known peripheral for \(uuid)")
            return false
        }
        if systemConnected.contains(where: { $0.identifier == peripheral.identifier }) {
            logInfo("[BLE CONNECT] \(peripheral.name ?? uuid.uuidString) is already connected to iOS; taking that link")
        }

        // Wait out a transitional state before issuing a new connect:
        // reconnecting while the peripheral is still tearing down
        // (.disconnecting) or mid-connect (.connecting) triggers "cannot add
        // handler" state-machine errors (critical for devices needing a
        // connect-fail-reconnect cycle, e.g. Aqualung i300C's slow wake-up).
        // A peripheral that's already .connected (e.g. a system-bonded Suunto
        // Nautic) needs no wait -- it never reaches .disconnected on its own,
        // and waiting 5s just widens the window for other work to race the
        // connect.
        if peripheral.state == .connecting || peripheral.state == .disconnecting {
            logWarning("[BLE CONNECT] Peripheral state is \(peripheral.state.rawValue), waiting for it to settle")
            let deadline = Date(timeIntervalSinceNow: 5.0)
            while (peripheral.state == .connecting || peripheral.state == .disconnecting) && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.1)
            }
            if peripheral.state == .connecting || peripheral.state == .disconnecting {
                logWarning("[BLE CONNECT] Peripheral still in state \(peripheral.state.rawValue) after 5s -- proceeding anyway")
            }
        }

        // The open waits on isPeripheralReady and the write/notify
        // characteristics. Left over from another link, they let the open run
        // its handshake on that link instead of this one, so reset them before
        // connecting. Synchronously, so the open's wait can't see the old
        // values; on main, where the published properties and the delegate
        // callbacks (queue: nil) live. openBLEDevice runs off main.
        // A new generation: a cancel still scheduled for the closed link no longer applies,
        // and a lost link's fail-fast ends. Packets queued on the old link are not this one's.
        let startLink = {
            self.peripheral = peripheral
            self.beginLink(to: peripheral.identifier)
            self.writeCharacteristic = nil
            self.notifyCharacteristic = nil
            self.queue.sync { self.receivedPackets.removeAll() }
        }
        syncOnMain(startLink)
        peripheral.delegate = self
        centralManager.connect(peripheral, options: nil)
        return true  // Return immediately, connection status will be handled by delegate
    }
    
    /// Main. The open connects to `peripheral`: a new link, whose errors are this open's.
    func beginLink(to peripheral: UUID) {
        linkState.start()
        preferredService = nil
        queue.sync { clearCharacteristicIO() }
        hasLostLink = false
        connectAttempt.connecting(to: peripheral)
        isPeripheralReady = false
    }

    private func syncOnMain(_ work: () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync(execute: work)
        }
    }

    // close() runs on any thread; it must not block on main, and a later open's main.sync still runs after it.
    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    public func connectToStoredDevice(_ uuid: String) -> Bool {
        guard let storedDevice = DeviceStorage.shared.getStoredDevice(uuid: uuid) else {
            return false
        }
        
        return DeviceConfiguration.openBLEDevice(
            name: storedDevice.name,
            deviceAddress: storedDevice.uuid
        )
    }
    
    // MARK: - State Management
    public func clearRetrievalState() {
        DispatchQueue.main.async { [weak self] in
            self?.isRetrievingLogs = false
            self?.currentRetrievalDevice = nil
        }
    }
    
    // Background execution time is the host app's concern, not this
    // library's — this method used to request it directly via a bare
    // `beginBackgroundTask` call with no renewal and no expiration
    // handling, duplicating (worse) what a host app's own background-task
    // manager should own. Removed rather than left as an unused dead path.

    public func systemDisconnect(_ peripheral: CBPeripheral) {
        logInfo("Performing system-level disconnect for \(peripheral.name ?? "Unknown Device")")
        DispatchQueue.main.async {
            self.isPeripheralReady = false
            self.connectedDevice = nil
            self.writeCharacteristic = nil
            self.notifyCharacteristic = nil
            self.queue.sync { self.clearCharacteristicIO() }
            self.peripheral = nil
            self.connectAttempt.close()
        }
        centralManager.cancelPeripheralConnection(peripheral)
    }
    
    public func clearDiscoveredPeripherals() {
        DispatchQueue.main.async {
            self.discoveredPeripherals.removeAll()
        }
    }
    
    public func addDiscoveredPeripheral(_ peripheral: CBPeripheral) {
        DispatchQueue.main.async {
            if !self.discoveredPeripherals.contains(where: { $0.identifier == peripheral.identifier }) {
                self.discoveredPeripherals.append(peripheral)
            }
        }
    }

    public func queueOperation(_ operation: @escaping () -> Void) {
        if isBluetoothReady {
            operation()
        } else {
            pendingOperations.append(operation)
        }
    }
    
    // MARK: - CBCentralManagerDelegate Methods

    /// Called by CoreBluetooth when the system relaunches the app to
    /// restore a central manager that had a connection or pending
    /// operation in flight when the app was suspended (or, best-effort,
    /// terminated by the system — not after a user force-quit; iOS
    /// disables restoration in that case). Re-adopts whatever peripheral
    /// is still associated with this identifier so a state check right
    /// after restoration sees the same connection rather than nil,
    /// instead of forcing every restoration through a full teardown and
    /// rescan. This does not, by itself, resume an in-progress dive-log
    /// download — see `SyncFlowView`'s pending-session handling for what
    /// happens with a restored connection.
    public func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let restoredPeripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
              let restored = restoredPeripherals.first else {
            logInfo("CBCentralManager restored with no associated peripheral")
            return
        }
        logInfo("CBCentralManager restoring state for \(restored.name ?? restored.identifier.uuidString)")
        peripheral = restored
        restored.delegate = self
        if restored.state == .connected {
            connectedDevice = restored
        }
    }

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            logInfo("Bluetooth is powered on")
            isBluetoothReady = true
            pendingOperations.forEach { $0() }
            pendingOperations.removeAll()
        case .poweredOff:
            logWarning("Bluetooth is powered off")
            isBluetoothReady = false
        case .resetting:
            logWarning("Bluetooth is resetting")
            isBluetoothReady = false
        case .unauthorized:
            logError("Bluetooth is unauthorized")
            isBluetoothReady = false
        case .unsupported:
            logError("Bluetooth is unsupported")
            isBluetoothReady = false
        case .unknown:
            logWarning("Bluetooth state is unknown")
            isBluetoothReady = false
        @unknown default:
            logWarning("Unknown Bluetooth state")
            isBluetoothReady = false
        }
    }
    
    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        logInfo("Successfully connected to \(peripheral.name ?? "Unknown Device")")
        peripheral.delegate = self
        DispatchQueue.main.async {
            self.isPeripheralReady = true
            self.connectedDevice = peripheral
        }
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        logError("Failed to connect to \(peripheral.name ?? "Unknown Device"): \(error?.localizedDescription ?? "No error description")")
        connectFailed(peripheral.identifier, error: error)
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        logInfo("Disconnected from \(peripheral.name ?? "unknown device")")
        if let error = error {
            logError("Disconnect error: \(error.localizedDescription)")
        }
        
        DispatchQueue.main.async {
            // A late disconnect from a closed link must not reset a newer connection to another peripheral.
            if let current = self.connectedDevice, current.identifier != peripheral.identifier { return }
            self.isPeripheralReady = false
            self.connectedDevice = nil
            if self.peripheral?.identifier == peripheral.identifier {
                self.markLinkLost(peripheral.identifier, name: peripheral.name, state: peripheral.state, error: error)
            }

            // No auto-reconnect: a mid-session disconnect just surfaces as a
            // failure (via DiveLogRetriever's IO/protocol error path, or the
            // host app's own connect timeout) and drives the UI to a clean
            // retry state. This used to silently reopen the device here, but
            // that raced against the host app's own connection flow — two
            // independent callers (the host app's connect path, and this
            // handler) could both call openBLEDevice for the same peripheral
            // within milliseconds of each other, each allocating/writing to
            // the shared device_data_t. No amount of flag-gating closed that
            // window cleanly. Fail cleanly on disconnect instead, and let the
            // user (or the host app's own retry UI) initiate the next
            // attempt — Shearwater's BLE stack in particular won't reliably
            // accept a second connection attempt within one "session" anyway.
            if !self.isDisconnecting && !self.isRetrievingLogs && !self.isConnecting {
                logInfo("Unexpected disconnect from \(peripheral.name ?? "device") — not auto-reconnecting")
            }
        }
    }
    
    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        if let name = peripheral.name {
            // Add the peripheral if:
            // 1. It's a stored device
            // 2. It's a supported device
            // 3. We haven't already added it
            if DeviceStorage.shared.getStoredDevice(uuid: peripheral.identifier.uuidString) != nil ||
               DeviceConfiguration.fromName(name) != nil {
                // Keep the stored record current if iOS rotated this device's
                // UUID, so auto-reconnect by stored UUID still resolves it.
                DeviceStorage.shared.reconcileUUID(name: name, newUUID: peripheral.identifier.uuidString)
                addDiscoveredPeripheral(peripheral)
            }
        }
    }

    // MARK: - CBPeripheral Methods
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === self.peripheral, !isLinkLost() else { return }
        if let error = error {
            logError("Error discovering services: \(error.localizedDescription)")
            return
        }
        
        guard let services = peripheral.services else {
            logWarning("No services found")
            return
        }
        
        // Reset stale state unconditionally, before scanning services. If a reconnect's
        // service discovery finds no recognized service (e.g. a failed retry before the
        // device is advertising), leaving the previous connection's characteristics in
        // place would let a later write/subscribe use a characteristic object that
        // belongs to a dead peripheral.
        preferredService = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        queue.sync { clearCharacteristicIO() }

        let polling = services.filter { $0.uuid == DaVinciChannels.service }
        if let first = polling.first {
            guard polling.count == 1 else {
                logError("More than one Da Vinci service. Cannot choose a safe command channel.")
                return
            }
            preferredService = first
            peripheral.discoverCharacteristics(nil, for: first)
            return
        }

        // Choose the preferred service across all matches before binding characteristics.
        // A vendor-specific service always wins over the generic Nordic UART service:
        // Cressi advertises both Nordic UART (…CA9E) and its own service (…10B8), and
        // libdivecomputer requires the vendor service.
        var chosen: CBService?
        var chosenIsNordic = false
        for service in services {
            if isExcludedService(service.uuid) {
                continue
            }

            if let knownService = isKnownSerialService(service.uuid) {
                let isNordic = knownService.uuid.lowercased() == nordicUARTServiceUUID
                if chosen == nil || (chosenIsNordic && !isNordic) {
                    chosen = service
                    chosenIsNordic = isNordic
                }
            }
            peripheral.discoverCharacteristics(nil, for: service)
        }

        if let chosen = chosen {
            preferredService = chosen
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === self.peripheral, !isLinkLost() else { return }
        if let error = error {
            logError("Error discovering characteristics: \(error.localizedDescription)")
            return
        }
        
        guard let characteristics = service.characteristics else {
            logWarning("No characteristics found for service: \(service.uuid)")
            return
        }
        
        // When a known serial service was identified, only bind streaming characteristics
        // from that preferred service (avoids grabbing Nordic UART characteristics on Cressi,
        // which exposes both services). If no known service matched, fall back to scanning all.
        if let preferred = preferredService, service !== preferred { return }
        if service.uuid == DaVinciChannels.service {
            guard preferredService === service,
                  let pair = DaVinciChannels.select(in: service.uuid, from: characteristics.map { ($0.uuid, $0.properties) }) else {
                logError("Missing or ambiguous Da Vinci command and reply channels")
                return
            }
            queue.sync {
                pollingPair = (characteristics[pair.command], characteristics[pair.reply])
            }
            return
        }

        queue.sync {
            for characteristic in characteristics {
                characteristicsByUUID[characteristic.uuid.uuidString.lowercased()] = characteristic
            }
        }

        // Two-pass selection. Some dive computers (Aqualung i300C and other
        // Pelagic OEMs) expose more than one characteristic with matching
        // property bits in the same service -- e.g. a data channel plus an
        // auth-nonce channel that also carries .notify. A single pass that
        // overwrites on every match can end up bound to the wrong one
        // depending on characteristic enumeration order, which the
        // peripheral then rejects writes to with "Unknown ATT error", or
        // silently drops replies to.
        //
        // Pass 1 prefers .writeWithoutResponse / .notify (the common case).
        // Pass 2 only fills in .write / .indicate if pass 1 found nothing,
        // and never overwrites an already-selected characteristic.
        for characteristic in characteristics {
            if writeCharacteristic == nil && characteristic.properties.contains(.writeWithoutResponse) {
                writeCharacteristic = characteristic
            }
            if notifyCharacteristic == nil && characteristic.properties.contains(.notify) {
                notifyCharacteristic = characteristic
                // setNotifyValue is deliberately not called here -- enableNotifications()
                // is called separately after service discovery completes, and
                // subscribing twice can confuse some BLE stacks.
            }
        }
        for characteristic in characteristics {
            if writeCharacteristic == nil && characteristic.properties.contains(.write) {
                writeCharacteristic = characteristic
            }
            if notifyCharacteristic == nil && characteristic.properties.contains(.indicate) {
                notifyCharacteristic = characteristic
            }
        }

    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        // A stream driver can still receive its final acknowledgement during
        // teardown. Polled replies always need the exact pending read below.
        if let active = self.peripheral, peripheral !== active { return }
        guard !isLinkLost() else { return }
        if let error { logError("Error receiving data: \(error.localizedDescription)") }
        let data = error == nil ? characteristic.value : nil
        if let data {
            Logger.shared.logPacket(direction: .inbound, data: data, characteristicUUID: characteristic.uuid.uuidString)
        }
        let queued = queue.sync { () -> Bool in
            if let request = pendingRead, request.target === characteristic, peripheral === self.peripheral {
                request.value = data
                pendingRead = nil
                request.ready.signal()
                return false
            }
            // Never feed a late polled response into another driver's stream.
            guard let data, characteristic.uuid != DaVinciChannels.reply, pollingPair == nil else { return false }
            receivedPackets.append(data)
            return true
        }
        if queued, let data {
            dataAvailableSemaphore.signal()
            updateTransferStats(data.count)
        }
    }

    /// A characteristic read must complete on this link and this exact
    /// characteristic. A notification or an old peripheral cannot satisfy it.
    @objc(readCharacteristicByUUID:timeout:)
    public func readCharacteristic(byUUID uuidString: String, timeout seconds: Double) -> Data? {
        guard let target = queue.sync(execute: { characteristicsByUUID[uuidString.lowercased()] }) else { return nil }
        return readCharacteristic(target, polling: false, timeout: seconds)
    }

    private func readCharacteristic(_ target: CBCharacteristic, polling: Bool, timeout seconds: Double) -> Data? {
        guard let peripheral, peripheral.state == .connected, !isIOCancelled(), !isLinkLost() else { return nil }
        let uuidString = target.uuid.uuidString
        let request = queue.sync { () -> CharacteristicRead? in
            let active = polling ? pollingPair?.reply : characteristicsByUUID[uuidString.lowercased()]
            guard pendingRead == nil, active === target, target.service?.peripheral === peripheral else { return nil }
            let request = CharacteristicRead(target)
            pendingRead = request
            return request
        }
        guard let request else {
            logError("Characteristic \(uuidString) unavailable on the selected service")
            return nil
        }
        defer {
            queue.sync {
                if pendingRead === request {
                    pendingRead = nil
                    // The next response might belong to this timed-out request.
                    if polling { pollingPair = nil }
                }
            }
        }
        peripheral.readValue(for: request.target)
        let deadline = DispatchTime.now() + seconds
        while !isIOCancelled(), !isLinkLost(), self.peripheral === peripheral, peripheral.state == .connected {
            if request.ready.wait(timeout: min(deadline, .now() + .milliseconds(50))) == .success {
                guard !isIOCancelled(), !isLinkLost(), self.peripheral === peripheral else { return nil }
                // A callback without a value is an I/O failure. Reserve nil for the wait expiring.
                return request.value ?? (polling ? Data() : nil)
            }
            if DispatchTime.now() >= deadline {
                logError("Timeout reading characteristic \(uuidString)")
                return nil
            }
        }
        return nil
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        lastWriteError = error
        if let error = error {
            logError("Error writing to characteristic: \(error.localizedDescription)")
        }
        writeConfirmSemaphore.signal()
    }

    public func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        writeReadySemaphore.signal()
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            logError("Error changing notification state: \(error.localizedDescription)")
        }
    }

    // MARK: - Private Helpers
    private func updateTransferStats(_ newBytes: Int) {
        totalBytesReceived += newBytes
        
        if let last = lastDataReceived {
            let interval = Date().timeIntervalSince(last)
            if interval > 0 {
                let currentRate = Double(newBytes) / interval
                averageTransferRate = (averageTransferRate * 0.7) + (currentRate * 0.3)
            }
        }
        
        lastDataReceived = Date()
    }
    
    private func isKnownSerialService(_ uuid: CBUUID) -> SerialService? {
        return knownSerialServices.first { service in
            uuid.uuidString.lowercased() == service.uuid.lowercased()
        }
    }
    
    private func isExcludedService(_ uuid: CBUUID) -> Bool {
        return excludedServices.contains(uuid.uuidString.lowercased())
    }
    

    @objc public func close() {
        close(clearDevicePtr: false)
    }
}

/// Link I/O waits on CoreBluetooth callbacks, which are delivered on main, so on main it stalls the app.
func warnIfOnMainThread(_ caller: String) {
    guard Thread.isMainThread else { return }
    logWarning("\(caller) ran on the main thread, where the BLE callbacks it waits for are delivered")
    assertionFailure("\(caller) must not run on the main thread")
}

// MARK: - Extensions
extension Data {
    func hexEncodedString() -> String {
        return map { String(format: "%02hhx", $0) }.joined()
    }
}
