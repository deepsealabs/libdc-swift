import XCTest
import CoreBluetooth
import Clibdivecomputer
import LibDCBridge
@testable import LibDCSwift

/// Stand in for just the Objective-C messages CoreBluetooth receives.
/// No central, pairing, radio, private API, or changes to the singleton.
final class DaVinciLink: NSObject {
    fileprivate final class Service: CBMutableService {
        weak var owner: CBPeripheral?
        override var peripheral: CBPeripheral? { owner }
    }

    let manager = CoreBluetoothManager(withoutCentral: ())
    let computer = DaVinciComputer()
    fileprivate var service = Service(type: DaVinciChannels.service, primary: true)
    let command = CBMutableCharacteristic(type: DaVinciChannels.command, properties: .writeWithoutResponse,
                                          value: nil, permissions: .writeable)
    let reply = CBMutableCharacteristic(type: DaVinciChannels.reply, properties: .read, value: nil, permissions: .readable)
    let other = CBMutableCharacteristic(type: CBUUID(string: "FFF1"), properties: .writeWithoutResponse,
                                        value: nil, permissions: .writeable)
    @objc var state: CBPeripheralState = .connected
    @objc var services: [CBService]? { [service] }
    @objc var canSendWriteWithoutResponse: Bool { true }
    var capacity = 20
    var onRead: (() -> Void)?
    var auxiliaryRead: ((CBCharacteristic) -> Void)?
    var readCount = 0
    var writeCount = 0

    // CBPeripheral has no public initializer. Keep the test double confined to these
    // Objective-C delegate calls. All service and characteristic objects are real.
    var device: CBPeripheral { unsafeBitCast(self, to: CBPeripheral.self) }

    func withBridge<T>(_ run: (UnsafeMutablePointer<ble_object_t>) throws -> T) rethrows -> T {
        service.owner = device
        service.characteristics = [other, reply, command]
        manager.linkState.start()
        manager.peripheral = device
        manager.isPeripheralReady = true
        defer {
            manager.peripheral = nil
            computer.bridge = nil
        }
        manager.peripheral(device, didDiscoverServices: nil)
        XCTAssertTrue(manager.enableNotifications())
        XCTAssertNil(manager.notifyCharacteristic)
        var io = ble_object_t(manager: Unmanaged.passUnretained(manager).toOpaque())
        return try withUnsafeMutablePointer(to: &io) { bridge in
            computer.bridge = bridge
            return try run(bridge)
        }
    }

    @objc(discoverCharacteristics:forService:)
    func discover(_ ids: [CBUUID]?, for service: CBService) {
        XCTAssertTrue(service === self.service)
        manager.peripheral(device, didDiscoverCharacteristicsFor: service, error: nil)
    }

    @objc(maximumWriteValueLengthForType:)
    func maximum(_ type: CBCharacteristicWriteType) -> Int {
        XCTAssertEqual(type, .withoutResponse)
        return capacity
    }

    @objc(writeValue:forCharacteristic:type:)
    func write(_ value: Data, to target: CBCharacteristic, type: CBCharacteristicWriteType) {
        XCTAssertTrue(target === command)
        XCTAssertEqual(type, .withoutResponse)
        writeCount += 1
        XCTAssertEqual(computer.write(Array(value)), DC_STATUS_SUCCESS)
    }

    @objc(readValueForCharacteristic:)
    func read(_ target: CBCharacteristic) {
        if let auxiliaryRead { return auxiliaryRead(target) }
        XCTAssertTrue(target === reply)
        readCount += 1
        if let onRead { return onRead() }
        var data = [UInt8]()
        XCTAssertEqual(computer.read(&data), DC_STATUS_SUCCESS)
        deliver(data)
    }

    func deliver(_ bytes: [UInt8]) {
        reply.value = Data(bytes)
        manager.peripheral(device, didUpdateValueFor: reply, error: nil)
    }
}

final class DaVinciBluetoothTests: XCTestCase {
    func testDriverThroughBridgeAndCoreBluetoothManager() async throws {
        let link = DaVinciLink()
        try link.withBridge { io in
            XCTAssertTrue(ble_matches_family(io, DC_FAMILY_CRESSI_DAVINCI))
            XCTAssertFalse(ble_matches_family(io, DC_FAMILY_CRESSI_GOA))
            XCTAssertEqual(try link.computer.run(), DC_STATUS_SUCCESS)
            XCTAssertEqual(link.readCount, 12)
            XCTAssertEqual(link.writeCount, 12)
            XCTAssertEqual(link.computer.profiles.count, 2)
        }
    }

    func testOnlyTheSelectedCharacteristicOnThisLinkCanAnswer() async {
        let link = DaVinciLink()
        link.withBridge { io in
            let decoy = CBMutableCharacteristic(type: DaVinciChannels.reply, properties: .read,
                                                value: Data([9]), permissions: .readable)
            let old = DaVinciLink()
            link.onRead = {
                link.manager.peripheral(link.device, didUpdateValueFor: decoy, error: nil)
                link.reply.value = Data([8])
                link.manager.peripheral(old.device, didUpdateValueFor: link.reply, error: nil)
                link.deliver([1, 2])
            }
            defer { link.onRead = nil }
            var bytes = [UInt8](repeating: 99, count: 6)
            var count = -1
            XCTAssertEqual(ble_read(io, &bytes, 5, &count), DC_STATUS_SUCCESS)
            XCTAssertEqual(count, 2)
            XCTAssertEqual(bytes, [1, 2, 99, 99, 99, 99])
            link.onRead = { link.deliver([1, 2, 3, 4, 5, 6]) }
            XCTAssertEqual(ble_read(io, &bytes, 5, &count), DC_STATUS_PROTOCOL)
            XCTAssertEqual(count, 0)
            XCTAssertEqual(bytes, [1, 2, 99, 99, 99, 99])
            link.onRead = { link.manager.peripheral(link.device, didUpdateValueFor: link.reply,
                                                     error: NSError(domain: "Test", code: 1)) }
            XCTAssertEqual(ble_read(io, &bytes, 5, &count), DC_STATUS_IO)
            XCTAssertEqual(count, 0)
        }
    }

    func testTimeoutRetiresThePairAndLateDataCannotEnterTheQueue() async {
        let link = DaVinciLink()
        link.withBridge { io in
            link.onRead = {}
            XCTAssertEqual(ble_set_timeout(io, 10), DC_STATUS_SUCCESS)
            var byte: UInt8 = 0, count = -1
            XCTAssertEqual(ble_read(io, &byte, 1, &count), DC_STATUS_TIMEOUT)
            XCTAssertEqual(count, 0)
            XCTAssertFalse(link.manager.usesDaVinciChannels())
            link.deliver([9])
            XCTAssertNil(link.manager.readDataPartial(1))
            XCTAssertEqual(ble_write(io, &byte, 1, &count), DC_STATUS_IO)
            XCTAssertEqual(count, 0)
            XCTAssertEqual(link.writeCount, 0)
        }
    }

    func testOversizeCommandAndLinkLossDoNotCompleteTheTransfer() async throws {
        let link = DaVinciLink()
        try link.withBridge { io in
            link.capacity = 5
            XCTAssertEqual(try link.computer.run(), DC_STATUS_IO)
            XCTAssertEqual(link.writeCount, 0)
            link.capacity = 20
            link.onRead = {
                link.manager.markLinkLost(UUID(), name: nil, state: .disconnected, error: nil)
            }
            defer { link.onRead = nil }
            XCTAssertEqual(try link.computer.run(), DC_STATUS_NODEVICE)
            XCTAssertEqual(link.writeCount, 1)
            XCTAssertTrue(link.computer.profiles.isEmpty)
            XCTAssertFalse(ble_matches_family(io, DC_FAMILY_CRESSI_DAVINCI))
        }
    }

    func testCloseDuringAPolledReadCancelsTheDriver() async throws {
        let link = DaVinciLink()
        try link.withBridge { io in
            let close = link.manager.retrievalClose
            let device = UnsafeMutableRawPointer(io)
            close.begin(device)
            defer { close.end(device)?() }
            link.onRead = {
                XCTAssertEqual(close.requestClose(device) {}, .deferred)
            }
            XCTAssertEqual(try link.computer.run(), DC_STATUS_CANCELLED)
            XCTAssertEqual(link.readCount, 1)
            XCTAssertTrue(link.computer.profiles.isEmpty)
        }
    }

    func testGoaAuxiliaryReadRemainsFixedLength() async {
        let link = DaVinciLink()
        link.withBridge { io in
            let uuid = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DC10B8")
            let service = DaVinciLink.Service(type: CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DC10B8"), primary: true)
            service.owner = link.device
            let identity = CBMutableCharacteristic(type: uuid, properties: .read, value: nil, permissions: .readable)
            service.characteristics = [identity]
            link.service = service
            link.manager.peripheral(link.device, didDiscoverServices: nil)
            XCTAssertTrue(ble_matches_family(io, DC_FAMILY_CRESSI_GOA))
            link.auxiliaryRead = { target in
                XCTAssertTrue(target === identity)
                identity.value = Data([1, 2, 3, 4, 5])
                link.manager.peripheral(link.device, didUpdateValueFor: target, error: nil)
            }
            defer { link.auxiliaryRead = nil }
            let id = Array(uuid.data)
            var bytes = id + [UInt8](repeating: 99, count: 6)
            XCTAssertEqual(ble_ioctl(io, 0x40006203, &bytes, 22), DC_STATUS_IO)
            XCTAssertEqual(Array(bytes.suffix(6)), [99, 99, 99, 99, 99, 99])
            XCTAssertEqual(ble_ioctl(io, 0x40006203, &bytes, 21), DC_STATUS_SUCCESS)
            XCTAssertEqual(Array(bytes.suffix(6)), [1, 2, 3, 4, 5, 99])
            XCTAssertEqual(ble_ioctl(io, 0x80006203, &bytes, 21), DC_STATUS_UNSUPPORTED)
        }
    }

    func testNotificationsStillPreserveIndividualPackets() async {
        let manager = CoreBluetoothManager(withoutCentral: ())
        let link = DaVinciLink()
        manager.peripheral = link.device
        let channel = CBMutableCharacteristic(type: CBUUID(string: "FFF2"), properties: .notify,
                                              value: nil, permissions: .readable)
        var io = ble_object_t(manager: Unmanaged.passUnretained(manager).toOpaque())
        XCTAssertTrue(ble_matches_family(&io, DC_FAMILY_CRESSI_GOA))
        XCTAssertFalse(ble_matches_family(&io, DC_FAMILY_CRESSI_DAVINCI))
        for data: [UInt8] in [[1, 2, 3], [4, 5]] {
            channel.value = Data(data)
            manager.peripheral(link.device, didUpdateValueFor: channel, error: nil)
        }
        XCTAssertEqual(manager.readDataPartial(2), Data([1, 2]))
        XCTAssertEqual(manager.readDataPartial(4), Data([3]))
        XCTAssertEqual(manager.readDataPartial(4), Data([4, 5]))
    }
}
