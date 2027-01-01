import XCTest
import CoreBluetooth
import Clibdivecomputer
import LibDCBridge
@testable import LibDCSwift

/// A polled peripheral, accessed through libdivecomputer's stream API.
/// All identity values, dates and samples are synthetic.
final class DaVinciComputer {
    var shortWrite = false
    var writeError: dc_status_t?
    var bridge: UnsafeMutablePointer<ble_object_t>?
    var dives = 2
    var samples = 7
    var pageLimit = 5
    var cancelAfter: Int?
    var maxCallbacks = Int.max
    var headerDayOffset = 0
    var changeReply: (([UInt8], inout [UInt8]) -> dc_status_t)?
    private var pending: [UInt8]?
    private(set) var writes = [[UInt8]]()
    private(set) var reads = 0
    var profiles = [[UInt8]]()
    var fingerprints = [[UInt8]]()
    var info: dc_event_devinfo_t?
    var progress: [UInt32] = []
    var cancelled: Bool { cancelAfter.map { writes.count >= $0 } ?? false }

    static func be32(_ value: Int) -> [UInt8] {
        (0..<4).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    static func frame(_ content: [UInt8]) -> [UInt8] {
        var crc: UInt16 = 0xffff
        for byte in content {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 { crc = crc & 0x8000 == 0 ? crc << 1 : (crc << 1) ^ 0x1021 }
        }
        return content + [UInt8(crc >> 8), UInt8(truncatingIfNeeded: crc)]
    }

    private func answer(_ command: [UInt8]) -> [UInt8]? {
        let address = Int(command[0]) * 256 + Int(command[1])
        let fields = Array(command.dropFirst(4).dropLast(2))
        func word(_ offset: Int) -> Int { fields[offset..<(offset + 4)].reduce(0) { 256 * $0 + Int($1) } }
        func padded(_ s: String, _ count: Int) -> [UInt8] {
            Array(s.utf8) + [UInt8](repeating: 0, count: count - s.utf8.count)
        }
        switch (address, fields.count) {
        case (0x12, 0): return padded("12345", 32)
        case (0x14, 0): return padded("1.2.2", 16)
        case (0x16, 0): return padded("DAV12345", 32)
        case (0x600, 0): return Self.be32(dives)
        case (0x601, 4):
            guard word(0) > 0, word(0) <= dives else { return nil }
            var header = [UInt8](repeating: 0, count: 192)
            header[0..<4] = ArraySlice(fields.reversed())
            header[12..<20] = [30, 37, 10, 5, UInt8(word(0) + headerDayOffset), 2, 0xe8, 7]
            return header
        case (0x610, 4): return Self.be32(samples)
        case (0x612, 8):
            let cursor = word(4)
            guard word(0) > 0, word(0) <= dives, cursor < samples else { return nil }
            var page = [UInt8]()
            for i in cursor..<min(samples, cursor + pageLimit) {
                var sample = [UInt8](repeating: 0, count: 32)
                sample[0] = UInt8(truncatingIfNeeded: word(0))
                sample[1] = UInt8(truncatingIfNeeded: word(0) >> 8)
                sample[4] = UInt8(truncatingIfNeeded: i * 10)
                sample[5] = UInt8(truncatingIfNeeded: i * 10 >> 8)
                sample[8] = [0, 22, 65, 92, 71, 30, 0][i % 7]
                sample[10] = 225
                page.append(contentsOf: sample)
            }
            // 1.2.2 always returns all five slots, including an incomplete last page.
            if pageLimit == 5 { page += [UInt8](repeating: 0, count: 160 - page.count) }
            return page
        default: return nil
        }
    }

    func write(_ command: [UInt8]) -> dc_status_t {
        if let writeError { return writeError }
        guard pending == nil, command.count >= 6, command.count <= 14,
              command[2] == 0, command[3] == command.count,
              Self.frame(Array(command.dropLast(2))) == command else { return DC_STATUS_PROTOCOL }
        pending = command
        writes.append(command)
        return DC_STATUS_SUCCESS
    }

    func read(_ result: inout [UInt8]) -> dc_status_t {
        guard let command = pending, let body = answer(command) else { return DC_STATUS_PROTOCOL }
        pending = nil
        reads += 1
        let length = body.count + 7
        result = Self.frame([command[0], command[1], 0, UInt8(length), 6] + body)
        return changeReply?(command, &result) ?? DC_STATUS_SUCCESS
    }

    static func instance(_ userdata: UnsafeMutableRawPointer?) -> DaVinciComputer {
        Unmanaged<DaVinciComputer>.fromOpaque(userdata!).takeUnretainedValue()
    }

    func run(stored: [UInt8]? = nil, transport: dc_transport_t = DC_TRANSPORT_BLE) throws -> dc_status_t {
        var context, stream, descriptor, device: OpaquePointer?
        let user = Unmanaged.passUnretained(self).toOpaque()
        defer {
            if let device { dc_device_close(device) }
            if let stream { dc_iostream_close(stream) }
            if let descriptor { dc_descriptor_free(descriptor) }
            if let context { dc_context_free(context) }
        }
        XCTAssertEqual(dc_context_new(&context), DC_STATUS_SUCCESS)
        var callbacks = dc_custom_cbs_t()
        callbacks.ioctl = { _, _, _, _ in XCTFail("Unexpected characteristic ioctl"); return DC_STATUS_UNSUPPORTED }
        callbacks.set_timeout = { user, value in
            if let bridge = DaVinciComputer.instance(user).bridge { return ble_set_timeout(bridge, value) }
            return value == 5000 ? DC_STATUS_SUCCESS : DC_STATUS_INVALIDARGS
        }
        callbacks.purge = { _, _ in DC_STATUS_SUCCESS }
        callbacks.write = { user, data, size, actual in
            let unit = DaVinciComputer.instance(user)
            if let bridge = unit.bridge { return ble_write(bridge, data, size, actual) }
            let rc = unit.write(Array(UnsafeRawBufferPointer(start: data, count: size)))
            actual?.pointee = rc == DC_STATUS_SUCCESS ? size - (unit.shortWrite ? 1 : 0) : 0
            return rc
        }
        callbacks.read = { user, data, size, actual in
            let unit = DaVinciComputer.instance(user)
            if let bridge = unit.bridge { return ble_read(bridge, data, size, actual) }
            actual?.pointee = 0
            var reply = [UInt8]()
            let rc = unit.read(&reply)
            guard rc == DC_STATUS_SUCCESS else { return rc }
            guard reply.count <= size else { return DC_STATUS_PROTOCOL }
            reply.withUnsafeBytes { bytes in
                if let start = bytes.baseAddress { data?.copyMemory(from: start, byteCount: bytes.count) }
            }
            actual?.pointee = reply.count
            return DC_STATUS_SUCCESS
        }
        XCTAssertEqual(dc_custom_open(&stream, context, transport, &callbacks, user), DC_STATUS_SUCCESS)
        XCTAssertEqual(find_descriptor_by_name(&descriptor, "DAV12345"), DC_STATUS_SUCCESS)
        XCTAssertEqual(dc_descriptor_get_type(descriptor), DC_FAMILY_CRESSI_DAVINCI)
        let opened = dc_device_open(&device, context, descriptor, stream)
        guard opened == DC_STATUS_SUCCESS else { return opened }
        if let stored {
            let status = dc_device_set_fingerprint(device, stored, UInt32(stored.count))
            if status != DC_STATUS_SUCCESS { return status }
        }
        XCTAssertEqual(dc_device_set_cancel(device, { user in DaVinciComputer.instance(user).cancelled ? 1 : 0 }, user),
                       DC_STATUS_SUCCESS)
        XCTAssertEqual(dc_device_set_events(device, DC_EVENT_DEVINFO.rawValue | DC_EVENT_PROGRESS.rawValue,
            { _, event, data, user in
                let computer = DaVinciComputer.instance(user)
                if event == DC_EVENT_DEVINFO { computer.info = data?.load(as: dc_event_devinfo_t.self) }
                if event == DC_EVENT_PROGRESS, let progress = data?.load(as: dc_event_progress_t.self) {
                    XCTAssertLessThanOrEqual(progress.current, progress.maximum)
                    computer.progress.append(progress.current)
                }
            }, user), DC_STATUS_SUCCESS)
        return dc_device_foreach(device, { data, size, fp, n, user in
            let computer = DaVinciComputer.instance(user)
            computer.profiles.append(Array(UnsafeBufferPointer(start: data, count: Int(size))))
            computer.fingerprints.append(Array(UnsafeBufferPointer(start: fp, count: Int(n))))
            return computer.profiles.count < computer.maxCallbacks ? 1 : 0
        }, user)
    }
}

final class DaVinciTests: XCTestCase {
    func testCatalogRecognitionIsNarrowAndBLEOnly() throws {
        let device = try XCTUnwrap(DeviceConfiguration.fromName("DAV12345"))
        XCTAssertEqual(device.family, .cressiDaVinci)
        XCTAssertEqual(device.model, 0)
        XCTAssertTrue(DeviceConfiguration.getKnownServiceUUIDs().contains(DaVinciChannels.service))
        XCTAssertTrue(DeviceCatalog.models(for: .ble).contains { $0.name == "Cressi Da Vinci" && $0.family == .cressiDaVinci })
        for unrelated in ["DAV", "DAVID", "DAV1234", "DAV123456", "DAV1234x", "X-DAV12345", "DAV１２３４５"] {
            XCTAssertNotEqual(DeviceConfiguration.fromName(unrelated)?.family, .cressiDaVinci)
        }
        XCTAssertEqual(try DaVinciComputer().run(transport: DC_TRANSPORT_SERIAL), DC_STATUS_UNSUPPORTED)
    }

    func testChannelSelectionRejectsWrongServiceAndAmbiguity() throws {
        let service = DaVinciChannels.service
        let write = (DaVinciChannels.command, CBCharacteristicProperties.writeWithoutResponse)
        let read = (DaVinciChannels.reply, CBCharacteristicProperties.read)
        let decoy = (CBUUID(string: "0000fe11-8e22-4541-9d4c-21edae82ed19"), CBCharacteristicProperties.writeWithoutResponse)
        let pair = try XCTUnwrap(DaVinciChannels.select(in: service, from: [decoy, read, write]))
        XCTAssertEqual(pair.command, 2)
        XCTAssertEqual(pair.reply, 1)
        XCTAssertNil(DaVinciChannels.select(in: CBUUID(string: "180A"), from: [write, read]))
        XCTAssertNil(DaVinciChannels.select(in: service, from: [decoy, read]))
        XCTAssertNil(DaVinciChannels.select(in: service, from: [write, write, read]))
        XCTAssertNil(DaVinciChannels.select(in: service, from: [write, read, read]))
        XCTAssertNil(DaVinciChannels.select(in: service, from: [(write.0, .write), read]))
        XCTAssertNil(DaVinciChannels.select(in: service, from: [write, (read.0, .notify)]))
    }

    func testDownloadAndSwiftProfile() throws {
        let unit = DaVinciComputer()
        XCTAssertEqual(try unit.run(), DC_STATUS_SUCCESS)
        XCTAssertEqual(unit.reads, 12)
        XCTAssertEqual(unit.reads, unit.writes.count)
        XCTAssertEqual(unit.info?.model, 0)
        XCTAssertEqual(unit.info?.serial, 12345)
        XCTAssertEqual(unit.info?.firmware, 0x010202)
        XCTAssertEqual(unit.progress, unit.progress.sorted())
        XCTAssertEqual(unit.progress.last, 3000)
        XCTAssertEqual(unit.profiles.map { $0[0] }, [2, 1])
        XCTAssertEqual(unit.writes.filter { $0[0] == 6 && $0[1] == 0x12 }.map { $0[11] }, [0, 5, 0, 5])
        XCTAssertNotEqual(unit.fingerprints.first, unit.fingerprints.last)
        let profile = try XCTUnwrap(unit.profiles.first)
        let dive = try GenericParser.parseDiveData(family: .cressiDaVinci, model: 0, diveNumber: 2,
                                                   diveData: profile, dataSize: profile.count)
        XCTAssertEqual(dive.divetime, 60)
        XCTAssertEqual(dive.maxDepth, 9.2, accuracy: 0.001)
        XCTAssertEqual(dive.profile.map(\.time), [0, 10, 20, 30, 40, 50, 60])
        XCTAssertEqual(dive.profile.map(\.depth), [0, 2.2, 6.5, 9.2, 7.1, 3, 0])
        XCTAssertTrue(dive.profile.allSatisfy { $0.temperature == nil })
        XCTAssertNil(dive.minTemperature)
        XCTAssertNil(dive.maxTemperature)
        XCTAssertNil(dive.surfaceTemperature)
        XCTAssertNil(dive.diveMode)
    }

    func testRetainedDaVinciRecordReplaysWithTheOriginalClockAndFingerprint() throws {
        let unit = DaVinciComputer()
        XCTAssertEqual(try unit.run(), DC_STATUS_SUCCESS)
        let profile = try XCTUnwrap(unit.profiles.first)
        let fingerprint = Data(try XCTUnwrap(unit.fingerprints.first))
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 5 * 3600 + 1800))
        let first = try GenericParser.parseDiveData(
            dcFamily: DC_FAMILY_CRESSI_DAVINCI, model: 0, diveNumber: 2,
            diveData: profile, dataSize: profile.count, fingerprint: fingerprint,
            clock: nil, timeZone: zone, retainParserInput: true
        )
        let saved = try XCTUnwrap(first.parserInput)
        let encoded = try JSONEncoder().encode(saved)
        let restored = try JSONDecoder().decode(DiveParserInput.self, from: encoded)
        XCTAssertEqual(restored.family, .cressiDaVinci)
        XCTAssertEqual(restored.model, 0)
        XCTAssertEqual(restored.fingerprint, fingerprint)

        let replay = try restored.parse()
        XCTAssertEqual(replay.number, 2)
        XCTAssertEqual(replay.datetime, first.datetime)
        XCTAssertEqual(replay.startUTCOffsetSeconds, zone.secondsFromGMT())
        XCTAssertEqual(replay.fingerprint, fingerprint)
        XCTAssertEqual(replay.profile.map(\.depth), first.profile.map(\.depth))
        XCTAssertEqual(replay.profile.map(\.time), first.profile.map(\.time))
        XCTAssertNil(replay.minTemperature)
        XCTAssertNil(replay.diveMode)
        XCTAssertNil(replay.parserInput)
    }

    // A synthetic device summary between sample times. Populate the wire
    // header instead of the parser's internal representation.
    private func summaryDive(duration: UInt32, fields: [Float]) throws -> DiveData {
        let unit = DaVinciComputer()
        unit.dives = 1
        unit.changeReply = { command, reply in
            guard command[0] == 6, command[1] == 1 else { return DC_STATUS_SUCCESS }
            func store(_ bits: UInt32, at offset: Int) {
                for i in 0..<4 { reply[5 + offset + i] = UInt8(truncatingIfNeeded: bits >> (8 * i)) }
            }
            store(duration, at: 28)
            for (i, field) in fields.enumerated() { store(field.bitPattern, at: 40 + 4 * i) }
            reply = DaVinciComputer.frame(Array(reply.dropLast(2)))
            return DC_STATUS_SUCCESS
        }
        XCTAssertEqual(try unit.run(), DC_STATUS_SUCCESS)
        let bytes = try XCTUnwrap(unit.profiles.first)
        return try GenericParser.parseDiveData(family: .cressiDaVinci, model: 0, diveNumber: 1,
                                                diveData: bytes, dataSize: bytes.count)
    }

    func testDeviceSummaryIsIndependentOfTheLastSampleAndSamplingInterval() throws {
        // Header fields use the watch display units. Samples stay metric.
        for numbers: [Float] in [[32, 16, 72.5, 72.68], [9.7536, 4.8768, 22.5, 22.6]] {
            let dive = try summaryDive(duration: 73, fields: numbers)
            let parts = Calendar(identifier: .gregorian).dateComponents([.hour, .minute, .second], from: dive.datetime)
            XCTAssertEqual(parts.hour, 10)
            XCTAssertEqual(parts.minute, 37, "the minutes are at byte 13, not byte 15")
            XCTAssertEqual(parts.second, 30)
            XCTAssertEqual(dive.divetime, 73)
            XCTAssertEqual(dive.profile.last?.time, 60)
            XCTAssertEqual(dive.maxDepth, 9.7536, accuracy: 0.001)
            XCTAssertEqual(dive.profile.map(\.depth).max(), 9.2)
            XCTAssertEqual(dive.avgDepth, 4.8768, accuracy: 0.001)
            XCTAssertEqual(try XCTUnwrap(dive.minTemperature), 22.5, accuracy: 0.001)
            XCTAssertEqual(try XCTUnwrap(dive.maxTemperature), 22.6, accuracy: 0.001)
            XCTAssertTrue(dive.profile.allSatisfy { $0.temperature == 22.5 })
            XCTAssertNil(dive.surfaceTemperature)
            XCTAssertNil(dive.diveMode)
        }
    }

    func testUncorroboratedSummaryFallsBackToProfileAndOmitsUnknownTemperature() throws {
        for numbers: [Float] in [[.nan, .infinity, -.infinity, .nan], [3, 8, 0, 0],
                                 [2000, 1500, 23, 21], [0, 0, 48, 49]] {
            let dive = try summaryDive(duration: UInt32.max, fields: numbers)
            XCTAssertEqual(dive.divetime, 60)
            XCTAssertEqual(dive.maxDepth, 9.2, accuracy: 0.001)
            XCTAssertTrue(dive.avgDepth.isFinite && dive.avgDepth > 0 && dive.avgDepth <= 9.2)
            XCTAssertNil(dive.minTemperature)
            XCTAssertNil(dive.maxTemperature)
            XCTAssertNil(dive.surfaceTemperature)
            XCTAssertTrue(dive.profile.allSatisfy { $0.temperature == nil })
        }
    }

    func testZeroDivesAndSinglePageWithNoTemperature() throws {
        let empty = DaVinciComputer()
        empty.dives = 0
        XCTAssertEqual(try empty.run(), DC_STATUS_SUCCESS)
        XCTAssertEqual(empty.writes.count, 4)
        XCTAssertEqual(empty.profiles.count, 0)
        let one = DaVinciComputer()
        one.samples = 1
        one.dives = 1
        XCTAssertEqual(try one.run(), DC_STATUS_SUCCESS)
        XCTAssertEqual(one.profiles.first?.count, 196 + 32)
    }

    func testOldFingerprintStopsAtSameDiveAndNewOneArrivesOnce() throws {
        let initial = DaVinciComputer()
        XCTAssertEqual(try initial.run(), DC_STATUS_SUCCESS)
        let last = try XCTUnwrap(initial.fingerprints.first)
        let same = DaVinciComputer()
        XCTAssertEqual(try same.run(stored: last), DC_STATUS_SUCCESS)
        XCTAssertTrue(same.profiles.isEmpty)
        let new = DaVinciComputer()
        new.dives += 1
        XCTAssertEqual(try new.run(stored: last), DC_STATUS_SUCCESS)
        XCTAssertEqual(new.profiles.map { $0[0] }, [3])
        let again = DaVinciComputer()
        again.dives = new.dives
        XCTAssertEqual(try again.run(stored: try XCTUnwrap(new.fingerprints.first)), DC_STATUS_SUCCESS)
        XCTAssertTrue(again.profiles.isEmpty)
        let moved = DaVinciComputer()
        moved.dives = 1
        moved.headerDayOffset = 1
        XCTAssertEqual(try moved.run(stored: last), DC_STATUS_SUCCESS)
        XCTAssertTrue(moved.profiles.isEmpty, "a change of log slot alone is not a new dive")
        XCTAssertEqual(try DaVinciComputer().run(stored: [1, 2]), DC_STATUS_INVALIDARGS)
    }

    func testProfileContentDistinguishesTwoDivesWithIdenticalDatesAndLengths() throws {
        let first = DaVinciComputer()
        XCTAssertEqual(try first.run(), DC_STATUS_SUCCESS)
        let changed = DaVinciComputer()
        changed.maxCallbacks = 1
        changed.changeReply = { command, reply in
            if command[1] == 0x12, command[0] == 6, command[11] == 0 {
                reply[5 + 2 * 32 + 8] += 1
                reply = DaVinciComputer.frame(Array(reply.dropLast(2)))
            }
            return DC_STATUS_SUCCESS
        }
        let fp = try XCTUnwrap(first.fingerprints.first)
        XCTAssertEqual(try changed.run(stored: fp), DC_STATUS_SUCCESS)
        XCTAssertEqual(changed.profiles.count, 1)
        XCTAssertNotEqual(changed.fingerprints.first, fp)
    }

    func testFiveSlotPageDropsOnlyZeroPaddingAfterTheExpectedRecordCount() throws {
        for tail in 1...4 {
            for valid in [true, false] {
                let unit = DaVinciComputer()
                unit.samples = 5 + tail
                unit.changeReply = { command, reply in
                    if command[0] == 6, command[1] == 0x12, command[11] == 5 {
                        var body = Array(reply.dropLast(2))
                        XCTAssertEqual(body[3], 167)
                        if !valid { body[body.count - 1] = 1 }
                        reply = DaVinciComputer.frame(body)
                    }
                    return DC_STATUS_SUCCESS
                }
                XCTAssertEqual(try unit.run(), valid ? DC_STATUS_SUCCESS : DC_STATUS_PROTOCOL)
                XCTAssertEqual(unit.profiles.count, valid ? 2 : 0)
                if valid { XCTAssertTrue(unit.profiles.allSatisfy { $0.count == 196 + unit.samples * 32 }) }
            }
        }
    }

    func testMalformedOrStaleReplyNeverDeliversADive() throws {
        enum Fault: CaseIterable { case crc, wrongRegister, nack, length, cut, wrongIdentity, wrongHeader, emptyPage, misaligned }
        for fault in Fault.allCases {
            let unit = DaVinciComputer()
            unit.changeReply = { command, reply in
                let register = Int(command[0]) * 256 + Int(command[1])
                switch (register, fault) {
                case (0x16, .wrongIdentity): reply[8] = 0
                case (0x601, .wrongHeader): reply[5] = 1
                case (0x612, .crc): reply[5] ^= 1; return DC_STATUS_SUCCESS
                case (0x612, .wrongRegister): reply[1] = 0x10
                case (0x612, .nack): reply[4] = 0x15
                case (0x612, .length): reply[3] -= 1
                case (0x612, .cut): reply.removeLast(); return DC_STATUS_SUCCESS
                case (0x612, .emptyPage): reply = [6, 0x12, 0, 7, 6, 0, 0]
                case (0x612, .misaligned): reply.removeLast(); reply[3] -= 1
                default: return DC_STATUS_SUCCESS
                }
                reply = DaVinciComputer.frame(Array(reply.dropLast(2)))
                return DC_STATUS_SUCCESS
            }
            XCTAssertEqual(try unit.run(), DC_STATUS_PROTOCOL, "\(fault)")
            XCTAssertTrue(unit.profiles.isEmpty)
        }
        let result = DiveLogRetriever.outcome(status: DC_STATUS_PROTOCOL, family: DC_FAMILY_CRESSI_DAVINCI,
            fingerprintMatched: false, hasNewDives: false, hadStoredFingerprint: true, emptyReadCount: 0)
        XCTAssertFalse(result.succeeded)
        XCTAssertFalse(result.saveFingerprint)
    }

    func testInvalidSamplesAndCalendarDatesAreRejectedByStandaloneParser() throws {
        let unit = DaVinciComputer()
        XCTAssertEqual(try unit.run(), DC_STATUS_SUCCESS)
        let good = try XCTUnwrap(unit.profiles.first)
        func parse(_ bytes: [UInt8]) throws -> DiveData {
            try GenericParser.parseDiveData(family: .cressiDaVinci, model: 0, diveNumber: 1, diveData: bytes, dataSize: bytes.count)
        }
        var leap = good
        leap[16] = 29
        XCTAssertNoThrow(try parse(leap))
        for (offset, invalid) in [(0, 3), (17, 0), (17, 13), (16, 30), (14, 24), (13, 60),
                                  (12, 60), (195, 6), (196, 1), (196 + 32 + 4, 0), (196 + 9, 1)] {
            var bad = good
            bad[offset] = UInt8(invalid)
            XCTAssertThrowsError(try parse(bad), "offset \(offset)")
        }
        leap[18] -= 1
        XCTAssertThrowsError(try parse(leap))
        XCTAssertThrowsError(try parse(Array(good.dropLast())))
        XCTAssertThrowsError(try parse(Array(good.prefix(14))))
    }

    func testBoundedCountsAndShortPages() throws {
        let excessive = DaVinciComputer()
        excessive.dives = Int(UInt32.max)
        XCTAssertEqual(try excessive.run(), DC_STATUS_PROTOCOL)
        for count in [0, 65537, Int(UInt32.max)] {
            let unit = DaVinciComputer()
            unit.samples = count
            XCTAssertEqual(try unit.run(), DC_STATUS_DATAFORMAT)
            XCTAssertTrue(unit.profiles.isEmpty)
        }
        let short = DaVinciComputer()
        short.pageLimit = 2
        XCTAssertEqual(try short.run(), DC_STATUS_PROTOCOL)
        XCTAssertTrue(short.profiles.isEmpty)
    }

    func testShortAndFailedWritesDoNotStartARead() throws {
        let unit = DaVinciComputer()
        unit.shortWrite = true
        XCTAssertEqual(try unit.run(), DC_STATUS_PROTOCOL)
        XCTAssertEqual(unit.reads, 0)
        XCTAssertTrue(unit.profiles.isEmpty)
        for error in [DC_STATUS_IO, DC_STATUS_TIMEOUT, DC_STATUS_NODEVICE, DC_STATUS_CANCELLED] {
            let broken = DaVinciComputer()
            broken.writeError = error
            XCTAssertEqual(try broken.run(), error)
            XCTAssertEqual(broken.reads, 0)
            XCTAssertTrue(broken.profiles.isEmpty)
        }
    }

    func testRawDiveKeepsTheEntireDeviceHeaderAndBigEndianSampleCount() throws {
        let unit = DaVinciComputer()
        unit.changeReply = { command, reply in
            if command[0] == 6, command[1] == 1 {
                reply[5 + 191] = 123
                reply = DaVinciComputer.frame(Array(reply.dropLast(2)))
            }
            return DC_STATUS_SUCCESS
        }
        XCTAssertEqual(try unit.run(), DC_STATUS_SUCCESS)
        let raw = try XCTUnwrap(unit.profiles.first)
        XCTAssertEqual(Array(raw[191...195]), [123, 0, 0, 0, 7])
        XCTAssertEqual(raw.count, 196 + 7 * 32)
        XCTAssertEqual(unit.fingerprints.first?.count, 13)
    }

    func testCancellationAndInterruptedDownloadCannotAdvanceTheFingerprint() throws {
        for when in [0, 1, 7, 8] {
            let unit = DaVinciComputer()
            unit.cancelAfter = when
            XCTAssertEqual(try unit.run(), DC_STATUS_CANCELLED)
            XCTAssertEqual(unit.reads, max(0, when - 1))
            XCTAssertTrue(unit.profiles.isEmpty)
        }
        for status in [DC_STATUS_NODEVICE, DC_STATUS_TIMEOUT, DC_STATUS_IO, DC_STATUS_CANCELLED] {
            let unit = DaVinciComputer()
            unit.changeReply = { command, _ in
                command[0] == 6 && command[1] == 0x12 && command[7] == 1 ? status : DC_STATUS_SUCCESS
            }
            XCTAssertEqual(try unit.run(), status)
            XCTAssertEqual(unit.profiles.count, 1)
            let result = DiveLogRetriever.outcome(status: status, family: DC_FAMILY_CRESSI_DAVINCI,
                fingerprintMatched: false, hasNewDives: true, hadStoredFingerprint: true, emptyReadCount: 0)
            XCTAssertFalse(result.succeeded)
            XCTAssertFalse(result.saveFingerprint)
            XCTAssertTrue(result.interrupted)
        }
    }
}
